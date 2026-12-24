import AppKit
import EditorCore
import EditorWindow
import BuildKit
import PluginCore

// MARK: - Inline prediction

/// Wiring for the ghost-text suggestions.
///
/// One source only: the local model. An earlier design also learned line shapes
/// from the user's own files, but that corpus collected the mistakes of whatever
/// was open at the time — including test files — and contributed nothing the
/// model does not do better.
extension AppState {
/// Connects the grey inlay labels for one document.
///
/// Refreshed after edits rather than per keystroke: clangd computes hints for a
/// range and each request costs a round trip, so they are debounced the way the
/// completion suggestions are.
func wireInlayHints(_ document: DocumentModel, provider: SemanticCompletionProvider) {
    let textView = document.engine.textView
    textView.onInlayHintQuery = { [weak self, weak document] in
        guard let self, let document, self.selectedDocument === document else { return }
        self.scheduleInlayHintRefresh(document, provider: provider)
    }
}

/// Debounces the label refresh while typing.
///
/// Rebuilding the labels on every keystroke rewrote the display text under the
/// caret dozens of times a second; the caret survived, but any refresh landing
/// between a keypress and its handling moved it. Waiting for the typing to settle
/// also matches how the labels are useful: nobody reads `name:` mid-syllable.
func scheduleInlayHintRefresh(_ document: DocumentModel, provider: SemanticCompletionProvider) {
    AppState.pendingInlayRefresh?.cancel()
    let work = DispatchWorkItem { [weak self, weak document] in
        guard let self, let document, self.selectedDocument === document else { return }
        self.requestInlayHints(document, provider: provider)
    }
    AppState.pendingInlayRefresh = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
}

/// Asks for hints covering the visible lines, and shows them.
func requestInlayHints(_ document: DocumentModel, provider: SemanticCompletionProvider) {
    guard settings.inlayHintsEnabled else {
        document.engine.textView.clearInlayHints()
        return
    }
    let textView = document.engine.textView
    let text = document.text
    let ns = text as NSString
    // The visible lines, with a margin so scrolling does not reveal a band that
    // has no labels yet.
    guard let layoutManager = textView.layoutManager,
          let container = textView.textContainer else { return }
    let visible = textView.visibleRect
    let glyphs = layoutManager.glyphRange(forBoundingRect: visible.insetBy(dx: 0, dy: -visible.height),
                                          in: container)
    let chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    let firstChar = max(0, chars.location)
    let lastChar = min(ns.length, NSMaxRange(chars))
    let first = ns.substring(to: firstChar).components(separatedBy: "\n").count - 1
    let last = ns.substring(to: lastChar).components(separatedBy: "\n").count
    provider.inlayHints(in: text, fileURL: document.semanticURL,
                        firstLine: first, lastLine: last) { [weak self, weak document] hints in
        guard let self, let document, self.selectedDocument === document,
              document.text == text else { return }
        guard !hints.isEmpty else {
            // clangd answers nothing until it has parsed the file, which for a
            // `bits/stdc++.h` translation unit takes a moment. Retrying a few
            // times is what makes a freshly opened file show its labels without
            // the user having to type first.
            self.scheduleInlayHintRetry(document, provider: provider, attempt: 1)
            return
        }
        document.engine.textView.setInlayHints(hints)
    }
}

/// Retries the label request a few times while clangd finishes parsing.
func scheduleInlayHintRetry(_ document: DocumentModel, provider: SemanticCompletionProvider,
                            attempt: Int) {
    guard attempt <= 4 else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak document] in
        guard let self, let document, self.selectedDocument === document else { return }
        let text = document.text
        guard !text.isEmpty else { return }
        let ns = text as NSString
        let lineCount = max(1, ns.substring(from: 0).components(separatedBy: "\n").count)
        provider.inlayHints(in: text, fileURL: document.semanticURL,
                            firstLine: 0, lastLine: min(lineCount, 200)) { [weak self] hints in
            guard let self, self.selectedDocument === document,
                  document.text == text else { return }
            if hints.isEmpty {
                self.scheduleInlayHintRetry(document, provider: provider, attempt: attempt + 1)
            } else {
                document.engine.textView.setInlayHints(hints)
            }
        }
    }
}

/// Connects the parameter hint for one document.
///
/// Driven by caret movement rather than by typing: moving into an argument is
/// just as much a reason to show the signature as typing a comma is.
func wireSignatureHint(_ document: DocumentModel, provider: SemanticCompletionProvider) {
    let textView = document.engine.textView
    textView.onSignatureQuery = { [weak self, weak document] in
        guard let self, let document else { return }
        self.requestSignatureHint(document, provider: provider)
    }
}

/// Asks for the signature of the enclosing call, or hides the hint.
func requestSignatureHint(_ document: DocumentModel, provider: SemanticCompletionProvider) {
    let textView = document.engine.textView
    // Only while actually editing one document; a background tab must not open
    // a floating hint over the one in front.
    guard selectedDocument === document,
          textView.selectedRange().length == 0 else {
        textView.hideSignatureHint()
        return
    }
    let caret = textView.selectedRange().location
    guard CallContext.info(at: caret, in: document.text) != nil else {
        textView.hideSignatureHint()
        return
    }
    provider.signatureHelp(atOffset: caret, in: document.text,
                           fileURL: document.semanticURL) { [weak self, weak document] signature, index in
        guard let self, let document, self.selectedDocument === document,
              document.engine.textView.selectedRange().location == caret else { return }
        document.engine.textView.showSignatureHint(signature, activeParameter: index)
    }
}

/// Connects the predicted-continuation hook for one document.
///
/// The model answers asynchronously, so nothing is shown until it replies; a
/// reply that arrives after the caret moved is discarded.
func wireInlineSuggestion(_ document: DocumentModel) {
    document.engine.textView.onDocumentRevisionChanged = { [weak self] in
        guard let self else { return }
        self.inlineSuggestionGeneration &+= 1
    }
    document.engine.textView.onRequestSuggestion = { [weak self, weak document] prefix, suffix in
        guard let self, let document else { return nil }
        self.requestModelSuggestion(prefix: prefix, suffix: suffix, document: document)
        return nil
    }
}

/// Resolves which model to use and records the Ollama situation.
///
/// Called at launch and whenever settings change, so the settings screen can
/// tell the user exactly what is missing — not installed, not running, or a
/// model that still needs pulling.
public func refreshOllamaAvailability() {
    refreshModelAssets()
    ollama.checkAvailability(preferred: settings.inlineModel) { [weak self] availability in
        DispatchQueue.main.async {
            guard let self, !AppState.isTerminating else { return }
            self.ollamaAvailability = availability
            switch availability {
            case .ready(let model):
                self.inlineModelName = model
                self.availableInlineModels = sortedForInlineUse(self.ollama.availableModels)
            case .modelMissing:
                // A running server may have RiverGPT but none of the default Qwen models.
                let models = sortedForInlineUse(self.ollama.availableModels)
                self.availableInlineModels = models
                let known = [ModelAssets.Variant.light.importName, ModelAssets.Variant.standard.importName]
                self.inlineModelName = known.first(where: models.contains)
                if let active = self.inlineModelName { self.ollamaAvailability = .ready(active) }
            case .notInstalled, .notRunning:
                self.inlineModelName = nil
                self.availableInlineModels = []
            }
        }
    }
}

private func refreshModelAssets() {
    guard !checkingAssets, !Self.isSelfTestRun, riverGPTInstaller == nil else { return }
    checkingAssets = true
    let variants: [(ModelAssets.Variant, Int)] = [(.standard, settings.riverGPTVersion),
                                                  (.light, settings.riverGPTLightVersion)]
    DispatchQueue.global(qos: .utility).async { [weak self] in
        for (variant, number) in variants {
            let result = Result { try ModelAssets().recover(variant, installed: number) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !Self.isTerminating else { return }
                self.assetErrors[variant.importName] = nil
                self.localAssets[variant.importName] = nil
                switch result {
                case .success(let version):
                    self.localAssets[variant.importName] = version
                case .failure(let error):
                    self.assetErrors[variant.importName] = error.localizedDescription
                }
            }
        }
        DispatchQueue.main.async { [weak self] in self?.checkingAssets = false }
    }
}

/// Pulls the recommended model through the running server.
public func pullInlineModel(progress: @escaping (Double?, String) -> Void,
                            completion: @escaping (Result<Void, Error>) -> Void) {
    let model = ollama.config.preferredModels.first ?? "qwen2.5-coder:0.5b"
    pendingPull = ollama.pull(model: model, progress: { update in
        progress(update.fraction, update.status)
    }, completion: { [weak self] result in
        if case .success = result { self?.refreshOllamaAvailability() }
        completion(result)
    })
}

/// Downloads RiverGPT-Coder from ModelScope, falling back to Hugging Face, and
/// imports the GGUF into Ollama.
public func installRiverGPTModel(variant: RiverGPTModelInstaller.Variant = .standard,
                                 version: RiverGPTModelVersion? = nil,
                                 progress: @escaping (Double, String) -> Void,
                                 completion: @escaping (Result<Void, Error>) -> Void) {
    if version == nil, let local = localAssets[variant.importName] {
        startRiverGPTInstall(variant: variant, version: local, offline: true,
                             progress: progress, completion: completion)
        return
    }
    // Without an explicit version, ask the repository first so a fresh install gets
    // the newest build; a failed check falls back to the one shipped in the app.
    guard let version else {
        progress(0, L10n.t("settings.prediction.rivergpt.checkingVersion"))
        RiverGPTModelInstaller.fetchVersion(variant: variant) { [weak self] remote in
            DispatchQueue.main.async {
                self?.startRiverGPTInstall(variant: variant, version: remote,
                                           progress: progress, completion: completion)
            }
        }
        return
    }
    startRiverGPTInstall(variant: variant, version: version,
                         progress: progress, completion: completion)
}

/// Returns the repository version when it is newer than the one on disk.
public func checkRiverGPTUpdate(variant: RiverGPTModelInstaller.Variant = .standard,
                                completion: @escaping (RiverGPTModelVersion?) -> Void) {
    RiverGPTModelInstaller.fetchVersion(variant: variant) { [weak self] remote in
        DispatchQueue.main.async {
            guard let self else { completion(nil); return }
            let installed = self.localAssets[variant.importName]?.version ?? (variant == .standard
                ? self.settings.riverGPTVersion : self.settings.riverGPTLightVersion)
            completion(remote.flatMap { $0.version > installed ? $0 : nil })
        }
    }
}

private func startRiverGPTInstall(variant: RiverGPTModelInstaller.Variant,
                                  version: RiverGPTModelVersion?,
                                  offline: Bool = false,
                                  progress: @escaping (Double, String) -> Void,
                                  completion: @escaping (Result<Void, Error>) -> Void) {
    guard riverGPTInstaller == nil, !checkingAssets else {
        completion(.failure(CocoaError(.fileLocking)))
        return
    }
    let installer = RiverGPTModelInstaller(variant: variant, sources: offline ? [] : nil, version: version)
    riverGPTInstaller = installer
    installer.onProgress = { fraction, source in
        let status: String
        if let source {
            status = L10n.t("settings.prediction.rivergpt.downloading", source)
        } else {
            status = L10n.t("settings.prediction.rivergpt.checking")
        }
        DispatchQueue.main.async { progress(fraction, status) }
    }
    installer.onCompletion = { [weak self] result in
        guard let self else { return }
        switch result {
        case .success(let url):
            DispatchQueue.main.async {
                progress(1, L10n.t("settings.prediction.rivergpt.importing"))
            }
            OllamaCLI.createModel(
                name: variant.importName,
                from: url
            ) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.riverGPTInstaller = nil
                    if case .success = result {
                        let identity = version ?? variant.builtIn
                        do {
                            try ModelAssets().commit(identity, for: variant)
                        } catch {
                            completion(.failure(error))
                            return
                        }
                        self.localAssets[variant.importName] = identity
                        self.settings.inlineModel = variant.importName
                        self.recordInstalledVersion(variant: variant, version: version)
                        self.refreshOllamaAvailability()
                    }
                    completion(result)
                }
            }
        case .failure(let error):
            DispatchQueue.main.async {
                self.riverGPTInstaller = nil
                completion(.failure(error))
            }
        }
    }
    installer.start()
}

private func recordInstalledVersion(variant: RiverGPTModelInstaller.Variant,
                                    version: RiverGPTModelVersion?) {
    let number = version?.version ?? variant.builtInVersion
    let label = version?.label ?? variant.builtInLabel
    switch variant {
    case .standard:
        settings.riverGPTVersion = number
        settings.riverGPTVersionLabel = label
    case .light:
        settings.riverGPTLightVersion = number
        settings.riverGPTLightVersionLabel = label
    }
}

/// Whether Ollama already has the RiverGPT-Coder model.
public var isRiverGPTInstalled: Bool {
    availableInlineModels.contains(RiverGPTModelInstaller.Variant.standard.importName)
}

public var isRiverGPTLightInstalled: Bool {
    availableInlineModels.contains(RiverGPTModelInstaller.Variant.light.importName)
}

/// Asks the local model for a continuation, replacing the offline guess when a
/// better one arrives.
    func requestModelSuggestion(prefix: String, suffix: String, document: DocumentModel) {
    guard settings.inlineModelEnabled else { return }
    let configured = settings.inlineModel.trimmingCharacters(in: .whitespaces)
    guard let model = configured.isEmpty ? inlineModelName : configured else { return }
    // A model round trip is only worth it for the text the user paused on.
    // The generation identifies the text this answer is for, so it advances only
    // when the document changes — not on every request. Bumping it per request
    // made each in-flight query cancel the one before it, and since the model
    // takes ~0.15 s while typing re-triggers faster than that, every answer was
    // discarded and no suggestion ever appeared.
    let caret = document.engine.textView.selectedRange()
    guard caret.length == 0 else { return }
    let generation = inlineSuggestionGeneration
    ollama.complete(model: model, prefix: prefix, suffix: suffix) { [weak self, weak document] text in
        guard !text.isEmpty else { return }
        // The URLSession callback arrives on a background queue; touching the
        // text view or invalidating its layout there crashes AppKit.
        DispatchQueue.main.async { [weak self, weak document] in
            guard let self, let document,
                  self.inlineSuggestionGeneration == generation,
                  self.selectedDocument === document else { return }
            // Never overwrite something the user already accepted or typed past.
            //
            // Note the absence of a `hasSuggestion` check here: that required an
            // offline suggestion to already exist, so turning the model on produced
            // nothing whenever the predictor had no guess — which is most of the
            // time. The model's answer is itself the suggestion in that case.
            let tv = document.engine.textView
            guard self.settings.inlineModelEnabled else { return }
            tv.showSuggestion(text, requestedAt: caret)
        }
    }
}

/// Saves every modified document that has a real path.
func saveDirtyDocuments() {
    for document in documents where document.isDirty && document.fileURL != nil {
        _ = save(document: document)
    }
}

public func showFind(replacing: Bool) {
    guard let document = selectedDocument else { return }
    find.documentProvider = { [weak self] in self?.selectedDocument }
    _ = document
    find.show(replacing: replacing)
}

    /// Renames the symbol under the caret across the document.
    ///
    /// The identifier is taken from the word around the caret, so the dialog opens
    /// with the current name rather than an empty field.
    public func renameSymbolAtCaret() {
        guard let document = selectedDocument, let provider = semanticProvider else { return }
        let textView = document.engine.textView
        let ns = document.text as NSString
        let caret = min(textView.selectedRange().location, ns.length)
        guard let word = Self.identifier(around: caret, in: ns) else {
            statusText = L10n.t("status.noSymbolHere")
            return
        }
        let offset = word.location
        textView.promptForRename(current: ns.substring(with: word),
                                 texts: .init(title: L10n.t("rename.title"),
                                              message: L10n.t("rename.message"),
                                              placeholder: L10n.t("rename.placeholder"),
                                              confirm: L10n.t("rename.ok"),
                                              cancel: L10n.t("rename.cancel"))) { [weak self] newName in
            guard let self else { return }
            provider.rename(atOffset: offset, in: document.text, to: newName,
                            fileURL: document.semanticURL) { result in
                switch result {
                case .success(let edits):
                    let applied = textView.applyRenameEdits(edits)
                    self.statusText = applied
                        ? L10n.t("status.renamed", edits.count)
                        : L10n.t("status.noSymbolHere")
                case .failure(let error):
                    self.statusText = error.localizedDescription
                }
            }
        }
    }

    /// The identifier characters around `offset`, including one the caret is just
    /// after (which is where it sits after a double-click or ⌘D style selection).
    static func identifier(around offset: Int, in text: NSString) -> NSRange? {
        func isWord(_ index: Int) -> Bool {
            guard index >= 0, index < text.length else { return false }
            guard let scalar = UnicodeScalar(text.character(at: index)) else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
        }
        var start = offset
        if !isWord(start), isWord(start - 1) { start -= 1 }
        guard isWord(start) else { return nil }
        var end = start
        while isWord(end) { end += 1 }
        var begin = start
        while isWord(begin - 1) { begin -= 1 }
        return NSRange(location: begin, length: end - begin)
    }

    /// Centres by state object.
    ///
    /// A stored property cannot live in an extension, and the handle to each loaded
    /// library has to outlive this call or the plugin would be unloaded while the
    /// settings page is showing it.
    nonisolated(unsafe) static var pluginCenters: [ObjectIdentifier: PluginCenter] = [:]

    /// The plugin UI host for this run.
    ///
    /// Kept beside the centre because both must live as long as the app: the host owns
    /// the backdrops plugins draw into.
    var pluginUIHost: PluginUIHost {
        if let existing = Self.pluginUIHosts[ObjectIdentifier(self)] { return existing }
        let host = PluginUIHost()
        Self.pluginUIHosts[ObjectIdentifier(self)] = host
        return host
    }

    nonisolated(unsafe) static var pluginUIHosts: [ObjectIdentifier: PluginUIHost] = [:]

    /// The plugin centre for this run, created on first use.
    ///
    /// Held on `AppState` so the handle to each loaded library lives as long as the
    /// app does; releasing it would unload a plugin that is still in use.
    var pluginCenter: PluginCenter {
        if let existing = Self.pluginCenters[ObjectIdentifier(self)] { return existing }
        let center = PluginCenter()
        Self.pluginCenters[ObjectIdentifier(self)] = center
        return center
    }

    /// Loads enabled plugins and switches off the ones that will not load.
    func checkPluginsAtLaunch() {
        // The acceptance run loads and unloads its own fixtures and drives the whole
        // app at the same time; loading the user's plugins on a background turn
        // during that produced a crash with no relation to the plugin code. The run
        // checks the runtime directly instead.
        guard ProcessInfo.processInfo.environment["RIDECPP_SELFTEST"] == nil else { return }
        wirePluginUIRefresh()
        pluginCenter.checkHealth(settings: settings)
        // Plugins are loaded on a later turn than the window opens, so a document may
        // already be on screen. Without this the plugin runs attached to nothing until
        // the file is reopened.
        attachPluginUIToOpenDocuments()
    }

    /// Every command the loaded plugins contribute.
    ///
    /// Read from the live handles rather than from the saved manifest, so the menu
    /// shows exactly what is loaded and nothing that failed.
    var pluginCommands: [PluginCommandItem] {
        pluginCenter.loadedCommands()
    }

    /// Runs a plugin command against the focused document.
    ///
    /// The plugin gets a copy of the text and answers with what to do; applying the
    /// answer here, in one step, keeps undo sane and means a plugin cannot touch the
    /// document outside a command the user picked.
    func runPluginCommand(pluginID: String, commandID: String) {
        guard let document = selectedDocument else {
            statusText = L10n.t("status.noDocument")
            return
        }
        guard let plugin = pluginCenter.loadedPlugin(id: pluginID) else {
            statusText = L10n.t("pluginRuntime.error.notLoaded")
            return
        }
        let textView = document.engine.textView
        let selection = textView.selectedRange()
        let invocation = PluginABI.Invocation(
            commandID: commandID,
            text: document.text,
            caret: selection.location,
            selectionLength: selection.length,
            fileName: document.fileURL?.lastPathComponent ?? "")
        switch plugin.run(commandID: commandID, invocation: invocation) {
        case .success(.noChange):
            break
        case .success(.message(let text)):
            statusText = text
        case .success(.replaceDocument(let updated)):
            applyPluginResult(updated, to: document)
            statusText = L10n.t("status.pluginCommandRan", pluginID)
        case .failure(let failure):
            statusText = failure.message
        }
    }

    /// Replaces a whole document with what a plugin produced, as one undo step.
    private func applyPluginResult(_ text: String, to document: DocumentModel) {
        let textView = document.engine.textView
        let whole = NSRange(location: 0, length: (textView.string as NSString).length)
        guard textView.shouldChangeText(in: whole, replacementString: text) else { return }
        textView.replaceCharacters(in: whole, with: text)
        textView.didChangeText()
    }

    /// Whether the find bar is on screen.
    ///
    /// Mirrors `find.isVisible` so the menu bar can ask `AppState` instead of
    /// reaching into a nested observable object; see the note on the Find menu.
    var isFindBarVisible: Bool { find.isVisible }

    /// Menu entry points for find navigation.
    ///
    /// Forwarded through `AppState` for the same reason as `isFindBarVisible`: the
    /// menu must not name a nested observable object at all.
    func findNextMatch() { find.findNext() }

    func findPreviousMatch() { find.findPrevious() }
}
