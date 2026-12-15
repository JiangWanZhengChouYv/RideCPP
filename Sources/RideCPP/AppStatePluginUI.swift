import AppKit
import EditorCore
import EditorWindow
import PluginCore
import PluginUI

/// Posted by a plugin to open a document in the current window.
///
/// Documented in `PluginCore` so plugins and this observer agree on the names.
enum PluginFileOpen {
    static let notification = "RideCPP.openDocuments"
    static let urlsKey = "urls"
}

private var pluginOpenDocumentsObserver: NSObjectProtocol?

extension AppState {

    /// Attaches plugin UI to a document once its editor has a real view hierarchy.
    ///
    /// Deferred by one run loop turn rather than called here: the editor's scroll view is
    /// put inside the container that owns the plugin panel strip when SwiftUI lays the
    /// editor out, which has not happened at the point a document opens. Attaching
    /// immediately found no container, so a plugin that wanted a panel got nothing and
    /// declined to attach — the panel never appeared.
    /// Set after the one retry, so a missing container cannot loop.
    private var hasRetriedPluginAttach: Bool {
        get { Self.retriedAttach[ObjectIdentifier(self)] ?? false }
        set { Self.retriedAttach[ObjectIdentifier(self)] = newValue }
    }

    private static var retriedAttach: [ObjectIdentifier: Bool] = [:]

    /// Wires the plugin centre so loading a plugin reaches documents already open.
    ///
    /// Called once at launch. Without it a plugin installed while a document is open stays
    /// loaded with nothing on screen, because the only attach happens when a document
    /// opens.
    func wirePluginUIRefresh() {
        pluginCenter.onPluginsLoaded = { [weak self] in
            guard let self else { return }
            self.pluginPanelAvailable = self.pluginCenter.panelPluginsLoaded
            self.attachPluginUIToOpenDocuments()
        }
        // How a plugin asks for a file to be opened. Going through the app delegate's
        // `application(_:open:)` is the LaunchServices path, and SwiftUI's WindowGroup
        // answers it with a whole new window; this opens a tab in the existing one.
        if pluginOpenDocumentsObserver == nil {
            pluginOpenDocumentsObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name(PluginFileOpen.notification),
                object: nil, queue: .main) { [weak self] notification in
                    guard let urls = notification.userInfo?[PluginFileOpen.urlsKey] as? [URL],
                          !urls.isEmpty else { return }
                    self?.open(urls: urls)
                }
        }
    }

    /// Gives every open document whatever the loaded plugins want to draw.
    func attachPluginUIToOpenDocuments() {
        guard ProcessInfo.processInfo.environment["RIDECPP_SELFTEST"] == nil else { return }
        // Announced before attaching: the toolbar decides whether to offer the panel
        // toggle from this, and plugins load on a later turn than the toolbar is built.
        pluginPanelAvailable = pluginCenter.panelPluginsLoaded
        // The window may not be laid out yet; retry once on the next turn rather than
        // attaching to a container that does not exist. One retry is enough: the layout
        // happens when the window first appears.
        if let document = documents.first,
           document.engine.scrollView.enclosingEditorContainer == nil,
           !hasRetriedPluginAttach {
            hasRetriedPluginAttach = true
            DispatchQueue.main.async { [weak self] in
                self?.attachPluginUIToOpenDocuments()
            }
            return
        }
        for document in documents {
            pluginCenter.attachPluginUIs(host: pluginUIHost,
                                         window: document.engine.textView.window,
                                         engine: document.engine)
            // Remember the width the user drags to, so it survives a relaunch and can be
            // restored when the plugin attaches again.
            document.engine.scrollView.enclosingEditorContainer?.onPluginPanelWidthChanged = { width in
                self.settings.pluginPanelWidth = width
            }
        }
    }

    /// Whether any attached plugin actually draws a panel.
    ///
    /// Used to show the toggle only when it would do something: a plugin that only
    /// recolours or adds a command has no panel, and a button that does nothing is worse
    /// than no button.
    /// Whether the panel button should be usable.
    ///
    /// Reads through the centre, which publishes: the toolbar re-reads this whenever the
    /// centre changes, so a plugin loaded after the window appears still turns the button
    /// on.
    var isPluginPanelAvailable: Bool {
        pluginPanelAvailable
    }

    /// Collapses the plugin panel, or restores it to the remembered width.
    ///
    /// Collapsing sets the width to zero, which is what the settings stores: a user who
    /// hid the panel does not want it back on the next launch.
    func togglePluginPanel() {
        let container = selectedDocument?.engine.scrollView.enclosingEditorContainer
        guard let container else { return }
        if container.pluginPanelWidth > 0 {
            settings.pluginPanelWidth = 0
            container.setPluginPanelWidth(0)
        } else {
            let restored = settings.lastPluginPanelWidth
            settings.pluginPanelWidth = restored
            container.setPluginPanelWidth(restored)
        }
    }

    func attachPluginUILater(to document: DocumentModel) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.selectedDocument === document else { return }
            self.pluginCenter.attachPluginUIs(host: self.pluginUIHost,
                                              window: document.engine.textView.window,
                                              engine: document.engine)
        }
    }
}
