import SwiftUI
import AppKit
import EditorCore
import PluginCore
import PluginUI
import EditorWindow

/// Holds the scanned plugin list for the settings page.
///
/// Scanning is pulled rather than watched: the folder changes only when the user
/// installs something, and a file-system watcher on a folder the app creates itself
/// would be a lot of machinery for a list that a button can refresh.
@MainActor
final class PluginCenter: ObservableObject {

    @Published private(set) var entries: [PluginEntry] = []
    @Published private(set) var missing: [PluginInventory.Record] = []
    @Published private(set) var inventoryError: String?
    var inventory: PluginInventory { PluginInventory(directory: directory) }
    /// Where plugins are read from; shown in the page so the folder is findable.
    let directory: URL
    /// The published catalogue, empty until fetched or when the fetch failed.
    @Published private(set) var catalogue: [PluginIndexEntry] = []
    @Published private(set) var isLoadingIndex = false
    @Published private(set) var indexError: String?
    /// Ids currently being downloaded.
    @Published private(set) var installing: Set<String> = []
    /// What went wrong with the last install attempt, per plugin id.
    @Published private(set) var installErrors: [String: String] = [:]
    /// Why a plugin was switched off at startup, per id.
    @Published private(set) var loadFailures: [String: String] = [:]
    /// Commands each loaded plugin contributes, per id.
    @Published private(set) var pluginCommands: [String: [PluginABI.Command]] = [:]
    /// Display names of the loaded plugins, for the panel's tabs.
    private var pluginNames: [String: String] = [:]
    /// Theme each loaded plugin declares, by plugin id.
    @Published private(set) var pluginThemes: [String: PluginTheme] = [:]
    /// Plugin whose theme is currently applied, if any.
    @Published private(set) var activeThemePluginID: String?
    /// Loaded plugins, kept alive so their libraries stay resident.
    private var activePlugins: [PluginLoader.LoadedPlugin] = []
    /// The UI host, kept so disabling a plugin can detach what it drew.
    private var pluginUI: PluginUIHost?

    /// Called after plugins load, so already-open documents get the new UI.
    ///
    /// A plugin only draws once it is handed a view, and that happens when a document
    /// opens. Installing while a document is open therefore left the plugin loaded with
    /// nothing on screen until the file was reopened.
    var onPluginsLoaded: (() -> Void)?

    private let installer = PluginInstaller()
    /// Index location; nil when the locator should find it on GitHub.
    ///
    /// Tests pass a URL so they never reach the network; the app leaves it nil and
    /// goes through `PluginIndexLocator`.
    private let indexURL: URL?
    /// Where the current catalogue came from, for the status line.
    @Published private(set) var indexSource: String?

    init(directory: URL = PluginScanner.defaultDirectory(),
         indexURL: URL? = nil) {
        self.directory = directory
        self.indexURL = indexURL
        refresh()
    }

    /// Attaches the UI of every loaded plugin that declares the interface.
    ///
    /// Called after a health check and after a reload, so a plugin's views appear
    /// without the user having to do anything.
    func attachPluginUIs(host: PluginUIHost, window: NSWindow?, engine: EditorEngine) {
        // Remembered so disabling a plugin can detach what it attached.
        pluginUI = host
        for plugin in activePlugins where plugin.descriptor.providesUI {
            guard let entry = plugin.uiEntry else { continue }
            let entryFunction = unsafeBitCast(entry, to: PluginUIABI.EntryFunction.self)
            let teardown = plugin.uiTeardown.map {
                unsafeBitCast($0, to: PluginUIABI.TeardownFunction.self)
            }
            host.attach(plugin: plugin,
                        title: pluginNames[plugin.id] ?? plugin.id,
                        entry: entryFunction, teardown: teardown,
                        window: window, engine: engine)
        }
    }

    /// Loads every enabled plugin and switches off the ones that fail.
    ///
    /// Called from the app at launch and again after a rescan. A plugin that fails
    /// is disabled rather than retried on every launch: a plugin that crashes while
    /// loading would otherwise take the app down each time, leaving no way in to
    /// turn it off.
    func checkHealth(settings: SettingsStore) {
        let outcome = PluginHealth().check(
            entries: entries.filter { $0.isLoaded },
            isEnabled: { self.isEnabled($0, settings: settings) },
            setEnabled: { entry, enabled in self.setEnabled(enabled, for: entry, settings: settings) })
        loadFailures = Dictionary(uniqueKeysWithValues: outcome.failed.map { ($0.id, $0.failure ?? "") })
        pluginCommands = Dictionary(uniqueKeysWithValues: outcome.loaded.map { ($0.id, $0.commands) })
        pluginNames = Dictionary(uniqueKeysWithValues: outcome.loaded.map { ($0.id, $0.displayName) })
        pluginThemes = Dictionary(uniqueKeysWithValues: outcome.loaded.compactMap { report in
            report.theme.map { (report.id, $0) }
        })
        // Keep the handles: without them the plugins are described but cannot run, so
        // they appeared loaded and did nothing until a reload replaced them.
        let next = outcome.loaded.compactMap(\.handle)
        for old in activePlugins where old.uiEntry != nil {
            // A newly loaded dylib has its own observers and per-document sessions.
            if next.first(where: { $0.id == old.id })?.uiEntry != old.uiEntry {
                pluginUI?.detach(pluginID: old.id)
            }
        }
        activePlugins = next
        if !outcome.disabled.isEmpty {
            refresh()
        }
    }

    /// Repository the marketplace lives in.
    ///
    /// Separate from the app's own repository: the registry, its documentation and its
    /// CI moved there so adding a plugin and changing the editor do not share a queue.
    static let owner = "JiangWanZhengChouYv"
    static let repository = "RideCPP-Plugins"

    /// Fetches the catalogue.
    ///
    /// Failures are reported rather than swallowed: an empty list that is actually a
    /// network error would look like an empty marketplace.
    func loadIndex() {
        guard !isLoadingIndex else { return }
        isLoadingIndex = true
        indexError = nil
        // A caller-supplied URL short-circuits the lookup, which is how tests avoid
        // the network entirely.
        if let indexURL {
            let session = URLSession(configuration: SystemProxy.sessionConfiguration())
            session.dataTask(with: indexURL) { [weak self] data, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode
                DispatchQueue.main.async {
                    self?.finishLookup(data: data, status: status, error: error, source: nil)
                }
            }.resume()
            return
        }
        PluginIndexLocator().find(owner: Self.owner, repository: Self.repository) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let found):
                    self.finishLookup(data: found.data, status: 200, error: nil,
                                      source: Self.describe(found.source))
                case .failure(let failure):
                    self.finishLookup(data: nil, status: nil, error: nil, source: nil,
                                      failureMessage: failure.message)
                }
            }
        }
    }

    private static func describe(_ source: PluginIndexLocator.Source) -> String {
        switch source {
        case .releaseAsset(let tag):
            return L10n.t("plugins.source.release", tag)
        case .branchFile:
            return L10n.t("plugins.source.branch")
        }
    }

    private func finishLookup(data: Data?, status: Int?, error: Error?, source: String?,
                              failureMessage: String? = nil) {
        // Plain closures rather than `Result<_, String>`: a `String` is not an
        // `Error`, and wrapping one in a fake type just to satisfy the generic would
        // hide what this actually does.
        let apply: ([PluginIndexEntry]?, String?) -> Void = { entries, message in
            DispatchQueue.main.async {
                self.isLoadingIndex = false
                self.indexSource = source
                self.catalogue = entries ?? []
                if entries != nil { self.refresh() }
                self.indexError = message
            }
        }
        if let failureMessage { return apply(nil, failureMessage) }
        if let error { return apply(nil, error.localizedDescription) }
        if let status, status != 200 { return apply(nil, "HTTP \(status)") }
        guard let data else { return apply(nil, "empty response") }
        switch PluginIndex.parse(data) {
        case .success(let entries): apply(entries, nil)
        case .failure(let failure): apply(nil, failure.message)
        }
    }

    /// Downloads and installs one plugin, then rescans so it appears as installed.
    func install(_ entry: PluginIndexEntry, settings: SettingsStore, restoring: Bool = false) {
        guard !installing.contains(entry.id) else { return }
        installing.insert(entry.id)
        installErrors.removeValue(forKey: entry.id)
        installer.install(entry, into: directory, enabled: !settings.disabledPluginIDs.contains(entry.id),
                          restoring: restoring, progress: { _ in }, completion: { [weak self] result in
            guard let self else { return }
            self.installing.remove(entry.id)
            switch result {
            case .success:
                self.refresh()
                // Load it now. Scanning the folder only describes what is on disk;
                // without this the freshly installed plugin had no handle, so it was
                // listed as installed and reported as failed to load until something
                // else triggered a reload.
                self.checkHealth(settings: settings)
                self.onPluginsLoaded?()
                // The marketplace row kept its spinner over a plugin that was already
                // installed, and closing and reopening the window was the only thing
                // that fixed it — so an install rebuilds the window itself.
                PluginMarketWindow.rebuild()
            case .failure(let error):
                self.installErrors[entry.id] = error.message
            }
        })
    }

    /// Reloads one plugin's code without restarting the app.
    ///
    /// The library is mapped as a fresh image, so edits to the dylib take effect
    /// immediately. The previous image stays resident — a Swift dylib cannot be
    /// unmapped safely — which costs memory but cannot corrupt anything.
    /// Loads a plugin that is on disk but has no handle.
    ///
    /// Used both by Reload and by switching a plugin back on: both mean "make this
    /// plugin work now", and both were previously satisfied by a scan that only
    /// described the folder.
    @discardableResult
    func load(pluginID: String) -> Bool {
        guard let entry = entries.first(where: { $0.manifest?.id == pluginID }),
              let manifest = entry.manifest else { return false }
        let module = manifest.entryModuleName ?? entry.directory.lastPathComponent
        switch PluginLoader().load(id: pluginID, directory: entry.directory, entry: module) {
        case .success(let plugin):
            // Retire the old code only once the replacement has successfully loaded.
            if isLoaded(pluginID) { pluginUI?.detach(pluginID: pluginID) }
            activePlugins.removeAll { $0.id == pluginID }
            activePlugins.append(plugin)
            pluginCommands[pluginID] = plugin.descriptor.commands
            pluginThemes[pluginID] = plugin.descriptor.theme
            loadFailures.removeValue(forKey: pluginID)
            objectWillChange.send()
            return true
        case .failure(let failure):
            loadFailures[pluginID] = failure.message
            objectWillChange.send()
            return false
        }
    }

    /// Whether any loaded plugin draws into the panel strip.
    ///
    /// A live handle is not enough: a theme or command plugin never touches the strip, so
    /// the panel stays closed for it.
    var panelPluginsLoaded: Bool {
        activePlugins.contains { $0.descriptor.providesUI }
    }

    /// Whether a plugin currently has a live handle.
    func isLoaded(_ id: String) -> Bool {
        activePlugins.contains { $0.id == id }
    }

    /// How many plugins currently have a live handle.
    var loadedPluginCount: Int { activePlugins.count }

    /// Reloads one plugin's code without restarting the app.
    @discardableResult
    func reload(pluginID: String) -> Bool {
        guard load(pluginID: pluginID) else { return false }
        onPluginsLoaded?()
        return true
    }

    /// The live handle for a loaded plugin.
    func loadedPlugin(id: String) -> PluginLoader.LoadedPlugin? {
        activePlugins.first { $0.id == id }
    }

    /// Commands contributed by every loaded plugin.
    func loadedCommands() -> [PluginCommandItem] {
        activePlugins.flatMap { plugin in
            plugin.descriptor.commands.map {
                PluginCommandItem(pluginID: plugin.id, pluginName: plugin.id, command: $0)
            }
        }
    }

    /// Applies or clears a plugin's theme.
    ///
    /// nil clears whatever is active and restores the built-in palette. Only one
    /// plugin theme can be active at a time: they are complete palettes, so layering
    /// two would produce a mixture neither author designed.
    func setTheme(_ theme: PluginTheme?, from pluginID: String?) {
        PluginThemeApplier.apply(theme)
        activeThemePluginID = theme == nil ? nil : pluginID
    }

    /// Feeds a fixed catalogue in, for the self-test.
    ///
    /// The alternative would be the test hitting the real index, which makes the
    /// check fail whenever the network or the published file changes.
    func applyCatalogueForTesting(_ entries: [PluginIndexEntry]) {
        catalogue = entries
        indexError = nil
    }

    /// The installed entry for `id`, if the plugin is present.
    func installed(_ id: String) -> PluginEntry? {
        entries.first { $0.manifest?.id == id }
    }

    /// Catalogue entries that are not installed yet.
    var installable: [PluginIndexEntry] {
        catalogue.filter { installed($0.id) == nil }
    }

    /// Installed plugins whose catalogue version is newer.
    func updates() -> [PluginIndexEntry] {
        catalogue.filter { candidate in
            guard let current = installed(candidate.id)?.manifest else { return false }
            return PluginVersion.isNewer(candidate.version, than: current.version)
        }
    }

    /// Catalogue entries that are installed and up to date.
    ///
    /// Shown rather than hidden: a plugin that vanishes from the marketplace once
    /// installed looks like it was removed, and leaves no place to uninstall it from
    /// other than the folder.
    func installedAndCurrent() -> [PluginIndexEntry] {
        let updates = Set(self.updates().map(\.id))
        return catalogue.filter { installed($0.id) != nil && !updates.contains($0.id) }
    }

    /// Removes a plugin from disk.
    ///
    /// Refused while the plugin is loaded: its library is mapped into this process
    /// and cannot be unmapped safely, so the folder must go but only after the app
    /// stops using it. The item is disabled first and a restart is required, which
    /// is reported rather than silently pretending the plugin is gone.
    enum UninstallOutcome: Equatable {
        case removed
        case needsRestart
        case failed(String)
    }

    func uninstall(_ entry: PluginEntry) -> UninstallOutcome {
        let wasLoaded = loadedPlugin(id: entry.manifest?.id ?? "") != nil
        do {
            try inventory.uninstall(id: entry.identifier, folder: entry.directory)
        } catch {
            return .failed(error.localizedDescription)
        }
        if let id = entry.manifest?.id {
            activePlugins.removeAll { $0.id == id }
            pluginUI?.detach(pluginID: id)
            pluginThemes.removeValue(forKey: id)
            loadFailures.removeValue(forKey: id)
            pluginCommands.removeValue(forKey: id)
        }
        refresh()
        return wasLoaded ? .needsRestart : .removed
    }

    /// Re-reads the folder.
    func refresh() {
        do {
            let settings = SettingsStore.shared
            let snapshot = try inventory.reconcile(disabled: settings.disabledPluginIDs, catalogue: catalogue)
            if !snapshot.disabled.isSubset(of: settings.disabledPluginIDs) {
                settings.disabledPluginIDs.formUnion(snapshot.disabled)
            }
            entries = snapshot.entries
            missing = snapshot.missing
            inventoryError = nil
        } catch {
            inventoryError = error.localizedDescription
        }
    }

    /// Whether a plugin is switched on.
    ///
    /// A folder that failed to load has no id to key the state by, so it is never
    /// reported as enabled — the row shows its error instead of a control.
    func isEnabled(_ entry: PluginEntry, settings: SettingsStore) -> Bool {
        guard let id = entry.manifest?.id else { return false }
        return !settings.disabledPluginIDs.contains(id)
    }

    /// Turns a plugin on or off.
    func setEnabled(_ enabled: Bool, for entry: PluginEntry, settings: SettingsStore) {
        guard let id = entry.manifest?.id else { return }
        do {
            try inventory.setEnabled(enabled, id: id)
        } catch {
            inventoryError = error.localizedDescription
            if enabled { return }
        }
        if enabled {
            settings.disabledPluginIDs.remove(id)
            // Load it now. Turning a plugin back on is a request for it to work, and
            // leaving it unloaded meant the switch appeared to do nothing until the
            // user found Reload — the same complaint as installing one.
            _ = load(pluginID: id)
            // Turning it back on has to give it a view again, or the plugin is loaded with
            // nothing on screen until the file is reopened. Detaching on the way off
            // removed the only view it had.
            onPluginsLoaded?()
            objectWillChange.send()
        } else {
            settings.disabledPluginIDs.insert(id)
            // Release the handle and its UI. Persisting the flag alone left the plugin
            // loaded and working — switching one off appeared to do nothing, because
            // the library was still mapped and its commands still ran. A Swift dylib
            // cannot be unmapped, so dropping the reference is as far as this can go;
            // what matters is that nothing in the app calls into it any more.
            activePlugins.removeAll { $0.id == id }
            loadFailures.removeValue(forKey: id)
            pluginCommands.removeValue(forKey: id)
            pluginThemes.removeValue(forKey: id)
            pluginUI?.detach(pluginID: id)
            objectWillChange.send()
        }
    }

    /// The UI host, once a document has been opened and one was provided.
    func adopt(host: PluginUIHost) {
        pluginUI = host
    }

    /// Creates the folder if needed and shows it in Finder.
    func revealFolder() {
        PluginScanner.ensureDirectory(directory)
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }
}

/// One menu entry contributed by a plugin.
///
/// A named type rather than a tuple: SwiftUI's `ForEach` could not type-check a
/// tuple of several fields inside a `CommandMenu`, and the compiler gave up rather
/// than reporting a problem with the code itself.
struct PluginCommandItem: Identifiable {
    let pluginID: String
    let pluginName: String
    let command: PluginABI.Command

    var id: String { pluginID + "/" + command.id }
}

/// The plugins page of the settings window.
struct PluginsPane: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var state: AppState
    /// Result of the last uninstall, shown under the list.
    @State private var statusMessage: String?
    /// The app's single centre, so the page shows the same loaded plugins the launch
    /// check produced. Releases the library handles if that check made none.
    @ObservedObject private var center: PluginCenter

    /// `center` is injectable so the page can be rendered against a scratch folder
    /// instead of the user's real one.
    @MainActor
    init(center: PluginCenter? = nil) {
        _center = ObservedObject(wrappedValue: center ?? AppState.shared.pluginCenter)
    }

    var body: some View {
        Form {
            Section {
                if let error = center.inventoryError {
                    Text(error).foregroundStyle(.red)
                } else if !center.missing.isEmpty {
                    missingPlugins
                } else if center.entries.isEmpty {
                    emptyState
                }
                ForEach(center.entries, id: \.identifier) { entry in
                    row(for: entry)
                }
            } header: {
                Text(L10n.t("plugins.section.installed"))
            } footer: {
                Text(center.directory.path)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            // Browsing the catalogue moved to its own window: this page is about what
            // is installed, and mixing a scrolling marketplace into it made both harder
            // to read.
            Section {
                Button {
                    PluginMarketView.show(center: center, settings: settings, state: state)
                } label: {
                    Label(L10n.t("plugins.market.open"), systemImage: "square.grid.2x2")
                }
            }

            Section {
                HStack(spacing: 8) {
                    Button(L10n.t("plugins.openFolder")) { center.revealFolder() }
                    Button(L10n.t("plugins.rescan")) { center.refresh() }
                    Button(L10n.t("plugins.refreshIndex")) { center.loadIndex() }
                        .disabled(center.isLoadingIndex)
                    Spacer()
                }
                // Stated plainly rather than implied: the list works, the hooks do
                // not exist yet, and claiming otherwise would make a silent plugin
                // look broken.
                Text(L10n.t("plugins.runtimeNotice"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let statusMessage {
                    Text(statusMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            center.refresh()
            // Fetched when the page opens: the catalogue is only useful in here.
            center.loadIndex()
        }
    }

    /// Whether the installed copy of `id` is switched on.
    ///
    /// A plugin with no folder or no handle is not enabled: there is nothing loaded to
    /// reload, so the button should not look available.
    private func isEnabled(_ id: String) -> Bool {
        guard let installed = center.installed(id) else { return false }
        return center.isEnabled(installed, settings: settings)
    }

    /// Reloads a plugin so a rebuilt dylib takes effect immediately.
    /// Reloads a plugin from disk.
    ///
    /// Takes an id rather than a catalogue entry: root reloads happen from the installed
    /// list, where the plugin's identity comes from its own manifest.
    private func reload(_ id: String, displayName: String) {
        let ok = center.reload(pluginID: id)
        statusMessage = ok
            ? L10n.t("plugins.reload.done", displayName)
            : L10n.t("plugins.reload.failed")
    }

    private var missingPlugins: some View {
        let sources = center.missing.compactMap(\.source)
        return VStack(alignment: .leading, spacing: 6) {
            Label(L10n.t("assets.missing"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            ForEach(center.missing) { record in
                Text("\(record.id) · \(record.version)")
                if let source = record.source {
                    Text(center.inventory.hasBackup(source) ? L10n.t("assets.backup") : source.downloadURL.absoluteString)
                        .font(.caption).textSelection(.enabled)
                } else {
                    Text(L10n.t("assets.manual")).font(.caption)
                }
                if let error = center.installErrors[record.id] { Text(error).foregroundStyle(.red) }
            }
            if !sources.isEmpty {
                Button(L10n.t("assets.restore")) {
                    for source in sources { center.install(source, settings: settings, restoring: true) }
                }
                .disabled(!center.installing.isEmpty)
            }
        }
    }

    private func uninstallInstalled(_ entry: PluginEntry) {
        guard let manifest = entry.manifest else { return }
        let alert = NSAlert()
        alert.messageText = L10n.t("plugins.uninstall.confirm.title", manifest.name)
        alert.informativeText = L10n.t("plugins.uninstall.confirm.message")
        alert.addButton(withTitle: L10n.t("plugins.uninstall"))
        alert.addButton(withTitle: L10n.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        switch center.uninstall(entry) {
        case .removed:
            statusMessage = nil
        case .needsRestart:
            statusMessage = L10n.t("plugins.uninstall.restart")
        case .failed(let detail):
            statusMessage = L10n.t("plugins.uninstall.failed", detail)
        }
    }

    private func uninstall(_ entry: PluginIndexEntry) {
        let alert = NSAlert()
        alert.messageText = L10n.t("plugins.uninstall.confirm.title", entry.name)
        alert.informativeText = L10n.t("plugins.uninstall.confirm.message")
        alert.addButton(withTitle: L10n.t("plugins.uninstall"))
        alert.addButton(withTitle: L10n.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let installed = center.installed(entry.id) else { return }
        switch center.uninstall(installed) {
        case .removed:
            break
        case .needsRestart:
            statusMessage = L10n.t("plugins.uninstall.restart")
        case .failed(let detail):
            statusMessage = L10n.t("plugins.uninstall.failed", detail)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("plugins.empty.title"))
                .font(.headline)
            Text(L10n.t("plugins.empty.detail"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(PluginManifest.manifestFileName)
                .font(.system(size: 11, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func row(for entry: PluginEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                titleLine(entry)
                if let manifest = entry.manifest {
                    if !manifest.summary.isEmpty {
                        Text(manifest.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !manifest.capabilities.isEmpty {
                        capabilityChips(manifest.capabilities)
                    }
                    if let commands = center.pluginCommands[manifest.id], !commands.isEmpty {
                        commandButtons(commands, pluginID: manifest.id)
                    }
                    if let theme = center.pluginThemes[manifest.id], !theme.colors.isEmpty {
                        themeRow(theme, pluginID: manifest.id)
                    }
                    if let failure = center.loadFailures[manifest.id] {
                        Text(L10n.t("plugins.disabledAfterFailure", failure))
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !center.isLoaded(manifest.id) {
                        // On disk and enabled, but no handle: it will not do anything
                        // until it is reloaded. Saying so is better than showing a plugin
                        // that looks ready and does nothing.
                        Text(L10n.t("plugins.notLoaded"))
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let commands = center.pluginCommands[manifest.id], !commands.isEmpty {
                        Text(L10n.t("plugins.commandsCount", commands.count))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                } else if let failure = entry.failure {
                    Text(failure.message)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if entry.isLoaded {
                // Every action for an installed plugin lives here: its switch, reloading
                // a rebuilt library, and removing it. Keeping them together is what makes
                // this the one place where a plugin's state is managed.
                HStack(spacing: 6) {
                    Button(L10n.t("plugins.reload")) { if let m = entry.manifest { reload(m.id, displayName: m.name) } }
                        .controlSize(.small)
                        .disabled(!center.isEnabled(entry, settings: settings))
                    Button(L10n.t("plugins.uninstall")) { uninstallInstalled(entry) }
                        .controlSize(.small)
                    Toggle("", isOn: enabledBinding(for: entry))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func titleLine(_ entry: PluginEntry) -> some View {
        HStack(spacing: 6) {
            Text(entry.title)
                .font(.system(size: 13, weight: .medium))
            if let version = entry.manifest?.version, !version.isEmpty {
                Text(version)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let author = entry.manifest?.author, !author.isEmpty {
                Text(author)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// Offers to apply or clear this plugin's colours.
    ///
    /// Stated as what it does — colour only — because a plugin cannot move a panel,
    /// change a font or alter the window layout, and a user reading "theme" might
    /// expect it to.
    private func themeRow(_ theme: PluginTheme, pluginID: String) -> some View {
        let isActive = center.activeThemePluginID == pluginID
        return HStack(spacing: 6) {
            Button(isActive ? L10n.t("plugins.theme.clear") : L10n.t("plugins.theme.apply")) {
                center.setTheme(isActive ? nil : theme, from: pluginID)
            }
            .controlSize(.small)
            Text(L10n.t("plugins.theme.count", theme.colors.count))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 2)
    }

    /// Runs one of a plugin's commands against the current document.
    ///
    /// Here rather than in the menu bar: a menu whose contents follow the loaded
    /// plugins crashed AppKit while the main menu rebuilt, and this list is an
    /// ordinary view that can change without touching menu structure.
    private func commandButtons(_ commands: [PluginABI.Command], pluginID: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(commands, id: \.id) { command in
                Button(command.title) {
                    state.runPluginCommand(pluginID: pluginID, commandID: command.id)
                }
                .controlSize(.small)
                .disabled(state.selectedDocument == nil)
            }
        }
        .padding(.top, 2)
    }

    private func capabilityChips(_ capabilities: [PluginManifest.Capability]) -> some View {
        HStack(spacing: 4) {
            ForEach(capabilities, id: \.rawValue) { capability in
                Text(capability.displayName)
                    .font(.system(size: 10))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.12))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
        }
        .padding(.top, 1)
    }

    private func enabledBinding(for entry: PluginEntry) -> Binding<Bool> {
        Binding(
            get: { center.isEnabled(entry, settings: settings) },
            set: { center.setEnabled($0, for: entry, settings: settings) }
        )
    }
}
