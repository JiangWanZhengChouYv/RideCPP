import Foundation

/// Checks plugins at startup and switches off the ones that will not load.
///
/// The policy is "disappear quietly, but say why": a plugin that fails is disabled
/// rather than repeatedly retried, because a plugin that crashes on load would
/// otherwise take the app down on every launch, and the user would have no way in
/// to disable it.
public final class PluginHealth {

    /// The result of checking one plugin.
    ///
    /// Not : it carries the live handle, which cannot be compared.
    public struct Report {
        public let id: String
        public let displayName: String
        /// nil when the plugin is fine.
        public let failure: String?
        /// Commands the plugin contributes, when it loaded.
        public let commands: [PluginABI.Command]
        /// Colours the plugin contributes, when it declares any.
        public let theme: PluginTheme?
        /// The live handle, when the plugin loaded.
        ///
        /// Carried out of here because the host needs it to *run* the plugin. The
        /// report alone only describes what loaded; discarding the handle left plugins
        /// listed as loaded but unable to do anything until a reload replaced them
        /// with fresh ones.
        public let handle: PluginLoader.LoadedPlugin?

        public init(id: String, displayName: String, failure: String?,
                    commands: [PluginABI.Command], theme: PluginTheme? = nil,
                    handle: PluginLoader.LoadedPlugin? = nil) {
            self.id = id
            self.displayName = displayName
            self.failure = failure
            self.commands = commands
            self.theme = theme
            self.handle = handle
        }

        public var isHealthy: Bool { failure == nil }
    }

    public struct Outcome {
        /// Everything that loaded.
        public let loaded: [Report]
        /// Everything that failed, with the reason.
        public let failed: [Report]
        /// Ids switched off because they failed.
        public let disabled: [String]

        public var allHealthy: Bool { failed.isEmpty }
    }

    private let loader: PluginLoader

    public init(loader: PluginLoader = PluginLoader()) {
        self.loader = loader
    }

    /// Checks every enabled plugin and disables the broken ones.
    ///
    /// `setEnabled` is called for each failure so the caller persists the change;
    /// this type does not know where the settings live.
    public func check(entries: [PluginEntry],
                      isEnabled: (PluginEntry) -> Bool,
                      setEnabled: (PluginEntry, Bool) -> Void) -> Outcome {
        var loaded: [Report] = []
        var failed: [Report] = []
        var disabled: [String] = []

        for entry in entries {
            // A folder that failed to parse was already reported by the scanner;
            // checking it again here would only repeat the message.
            guard let manifest = entry.manifest else { continue }
            // Disabled plugins are not loaded at all. Loading them to "check" would
            // defeat the point of disabling one.
            guard isEnabled(entry) else { continue }

            // The entry module name is stored in the manifest written at install
            // time; an older hand-made plugin may not have one, so fall back to the
            // folder name rather than refusing to try.
            let module = manifest.entryModuleName ?? entry.directory.lastPathComponent
            switch loader.load(id: manifest.id, directory: entry.directory, entry: module) {
            case .success(let plugin):
                loaded.append(Report(id: manifest.id, displayName: manifest.name,
                                     failure: nil, commands: plugin.descriptor.commands,
                                     theme: plugin.descriptor.theme,
                                     handle: plugin))
            case .failure(let failure):
                let report = Report(id: manifest.id, displayName: manifest.name,
                                    failure: failure.message, commands: [], theme: nil)
                failed.append(report)
                setEnabled(entry, false)
                disabled.append(manifest.id)
            }
        }
        return Outcome(loaded: loaded, failed: failed, disabled: disabled)
    }
}
