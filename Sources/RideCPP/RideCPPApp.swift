import SwiftUI
import AppKit
import EditorCore
import BuildKit
import EditorWindow

@main
struct RideCPPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Plain references, not `@StateObject`.
    ///
    /// `AppState` is already a long-lived singleton; observing it here only made the
    /// whole scene — including `.commands` — re-evaluate on every published change.
    /// SwiftUI rebuilding the main menu while AppKit tears the app down aborts inside
    /// `-[NSMenu itemArray]`, which made quitting crash intermittently. Views that
    /// need to follow state observe it themselves through the environment object.
    private let state = AppState.shared
    private let settings = SettingsStore.shared

    var body: some Scene {
        WindowGroup(L10n.appName) {
            ContentView()
                .environmentObject(state)
                .environmentObject(settings)
        }
        .defaultSize(width: 1200, height: 820)
        .windowResizability(.contentMinSize)
        .commands { AppCommands(state: state) }

        Settings {
            SettingsView()
                .environmentObject(state)
                .environmentObject(settings)
        }
    }
}

/// File / edit / build menus.
struct AppCommands: Commands {
    /// Deliberately *not* `@ObservedObject`.
    ///
    /// Observing the whole app state made SwiftUI rebuild every menu item whenever
    /// any `@Published` value changed — a caret move, a status line, a document
    /// switch. Rebuilding the main menu while AppKit is reading it aborts the app:
    ///
    ///     Combine Published.subscript.setter → ObservableObjectPublisher.send
    ///     → GraphHost.flushTransactions → AppDelegate.makeMainMenu
    ///     → -[NSMenu itemArray] assertion → abort
    ///
    /// It crashed on launch roughly one time in three. Nothing in the menus needs to
    /// follow state: an item's action looks at `state` when clicked, and the
    /// commands that were conditionally disabled now read their state inside the
    /// action instead of at build time.
    let state: AppState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L10n.t("file.newTab")) { state.newDocument() }
                .keyboardShortcut("t")
            Button(L10n.t("file.open")) { openDocument() }
                .keyboardShortcut("o")
            Divider()
            Button(L10n.t("file.save")) { saveDocument() }
                .keyboardShortcut("s")
            Button(L10n.t("file.saveAs")) { saveDocumentAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button(L10n.t("file.closeTab")) { closeTab() }
                .keyboardShortcut("w")
                .disabled(state.selectedDocument == nil)
        }

        CommandGroup(after: .appInfo) {
            Button(L10n.t("menu.checkForUpdates")) {
                // A manual check reports its outcome; a silent one would look
                // broken when there is simply nothing new.
                state.updates.check(userInitiated: true) { title, message in
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = message
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }

        CommandGroup(replacing: .undoRedo) {
            Button(L10n.t("edit.undo")) { state.undo() }
                .keyboardShortcut("z")
                .disabled(!state.canUndo)
            Button(L10n.t("edit.redo")) { state.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!state.canRedo)
        }

        // Find and replace. Placed after the undo/redo group so they sit where
        // people expect them in the Edit menu.
        CommandGroup(after: .undoRedo) {
            Button(L10n.t("find.menu.find")) { state.showFind(replacing: false) }
                .keyboardShortcut("f")
                .disabled(state.selectedDocument == nil)
            Button(L10n.t("find.menu.replace")) { state.showFind(replacing: true) }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(state.selectedDocument == nil)
            // `state.find` is a separate ObservableObject. Reading it from inside
            // the menu made SwiftUI rebuild menu items from a subscription it does
            // not own, which aborted the app inside `-[NSMenu itemArray]`. The
            // visibility is mirrored onto `AppState` so the menu reads one object.
            Button(L10n.t("find.next")) { state.findNextMatch() }
                .keyboardShortcut("g")
                .disabled(!state.isFindBarVisible)
            Button(L10n.t("find.previous")) { state.findPreviousMatch() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!state.isFindBarVisible)
        }

        // Plugin commands get their own menu so it is obvious which entries come
        // from outside the app.
        //
        // The item *list* is fixed. Adding or removing a menu, or changing how many
        // items it has, while SwiftUI rebuilds the main menu makes AppKit hit an
        // assertion inside `-[NSMenu itemArray]` and abort the process — both were
        // observed. A fixed set of slots whose titles and enabled states vary avoids
        // that entirely: the structure never changes.
        PluginCommandMenu()

        CommandMenu(L10n.codeMenuTitle) {
            Button(L10n.t("edit.toggleComment")) {
                state.selectedDocument?.engine.textView.toggleComment(nil)
            }
            .keyboardShortcut("/", modifiers: [.command])
            .disabled(state.selectedDocument == nil)

            Button(L10n.t("edit.indent")) {
                state.selectedDocument?.engine.textView.indentSelection(nil)
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(state.selectedDocument == nil)

            Button(L10n.t("edit.outdent")) {
                state.selectedDocument?.engine.textView.outdentSelection(nil)
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(state.selectedDocument == nil)

            Divider()

            Button(L10n.t("edit.formatDocument")) { state.formatDocument() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(!state.canFormat)
        }

        CommandMenu(L10n.t("menu.build")) {
            Button(L10n.t("build.build")) { state.build(andRun: false) }
                .keyboardShortcut("b")
                .disabled(state.isBuilding || state.isRunning || state.selectedDocument == nil)
            Button(L10n.t("build.run")) { state.build(andRun: true) }
            Divider()
            Button(L10n.t("edit.goToDefinition")) { state.goToDefinition() }
                .keyboardShortcut("d", modifiers: [.command])
                .disabled(!state.semanticCompletionReady)
            Button(L10n.t("edit.rename")) { state.renameSymbolAtCaret() }
                .disabled(!state.semanticCompletionReady || state.selectedDocument == nil)
            Button(L10n.t("edit.fixDiagnostic")) { state.fixDiagnosticAtCaret() }
                .keyboardShortcut(".", modifiers: [.command, .option])
                .disabled(!state.semanticCompletionReady || !state.canFixDiagnostic)
            Button(L10n.t("edit.complete")) { NSApp.sendAction(#selector(CodeTextView.showCompletions(_:)), to: nil, from: nil) }
                .keyboardShortcut(" ", modifiers: .control)
                .keyboardShortcut("r")
                .disabled(state.isBuilding || state.isRunning || state.selectedDocument == nil)
            Button(L10n.t("build.stop")) { state.stop() }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(!state.isBuilding && !state.isRunning)
            Divider()
            Button(L10n.t("build.clearOutput")) { state.clearOutput() }
            Toggle(L10n.t("output.show"), isOn: Binding(
                get: { state.isOutputVisible },
                set: { state.isOutputVisible = $0 }
            ))
            .keyboardShortcut("y", modifiers: [.command, .shift])
        }
    }

    private func openDocument() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = []
        panel.message = L10n.t("file.open")
        guard panel.runModal() == .OK else { return }
        state.open(urls: panel.urls)
    }

    private func saveDocument() {
        guard let document = state.selectedDocument else { return }
        _ = state.save(document: document)
    }

    private func saveDocumentAs() {
        guard let document = state.selectedDocument else { return }
        _ = state.saveAs(document: document)
    }

    private func closeTab() {
        guard let document = state.selectedDocument else { return }
        state.close(document: document)
    }
}

/// Handles lifecycle, file-open requests and app termination.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        SelfTestRunner.runIfRequested()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Set before anything else: once quitting starts, background callbacks must
        // stop publishing, or a network result landing now rebuilds the menu bar
        // during teardown and aborts the process.
        AppState.isTerminating = true
        // Detach the main menu before anything else can trigger a rebuild.
        //
        // The crash is SwiftUI rebuilding the menu (`makeMainMenu`) while AppKit is
        // closing the app, which asserts inside `-[NSMenu itemArray]`. Blocking every
        // possible publisher is whack-a-mole — a network callback can always land
        // during teardown — so the menu is removed from AppKit's control here, where
        // a rebuild can no longer hurt.
        // Detach every window's menu as well: AppKit validates a window's menu
        // against the main menu during teardown, and a rebuild racing that is what
        // triggers the assertion.
        for window in sender.windows {
            window.menu = nil
        }
        for window in NSApp.windows {
            window.menu = nil
        }
        if let menu = sender.mainMenu {
            sender.mainMenu = nil
            menu.removeAllItems()
        }
        // An automated self-test run must be able to exit on its own.
        if SelfTestRunner.isRunning { return .terminateNow }
        return AppState.shared.confirmQuit()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        AppState.shared.open(urls: urls)
    }
}
