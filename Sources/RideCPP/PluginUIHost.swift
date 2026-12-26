import AppKit
import EditorWindow
import PluginCore
import PluginUI

/// Connects a plugin's UI interface to a real editor.
///
/// Lives in the app layer because it is the only place that can see both: the editor
/// (`EditorWindow`) and the plugin interfaces (`PluginUI`). Neither module may depend
/// on the other, so the wiring has to happen here.
@MainActor
public final class PluginUIHost {

    // The C teardown entry is global. Keep it even after the last document closes.
    private var teardowns: [String: PluginUIABI.TeardownFunction] = [:]

    private struct Attachment {
        let backdrop: BackdropView
    }

    /// One attachment per plugin **per editor**: a plugin that draws a panel has to draw
    /// it in every tab. Keying only by plugin id meant attaching to a second document
    /// tore down the first document's panel, so only the tab that happened to attach
    /// last had one.
    private struct AttachmentKey: Hashable {
        let engine: ObjectIdentifier
        let plugin: String
    }

    private var attachments: [AttachmentKey: Attachment] = [:]
    /// The backdrop per editor, created on first use.
    private var backdrops: [ObjectIdentifier: BackdropView] = [:]
    /// The tabbed strip each panel plugin was added to, so detaching can remove its tab.
    private var panelTabs: [AttachmentKey: PluginPanelTabsView] = [:]

    public init() {}

    /// Gives a plugin the editor's real views and lets it attach.
    ///
    /// Returns whether the plugin said it attached anything. A plugin that declares
    /// the UI interface but exports no entry symbol is reported by the loader, not
    /// here, so this is only called for a plugin that has one.
    @discardableResult
    public func attach(plugin: PluginLoader.LoadedPlugin,
                       title: String,
                       entry: PluginUIABI.EntryFunction,
                       teardown: PluginUIABI.TeardownFunction?,
                       window: NSWindow?,
                       engine: EditorEngine) -> Bool {
        // One backdrop per editor, reused across reloads so repeated attaches do not
        // stack layers on top of each other.
        let engineKey = ObjectIdentifier(engine)
        let key = AttachmentKey(engine: engineKey, plugin: plugin.id)
        let backdrop = backdrops[engineKey] ?? makeBackdrop(for: engine)
        backdrops[engineKey] = backdrop
        // Re-attaching to this editor replaces what this plugin had here, and only here.
        // The plugin's teardown is global (it takes no arguments), so calling it here
        // would remove the panel from the other tabs too; dropping the slot is enough.
        detach(key: key)

        // The panel host is the editor container's reserved strip, not the window or the
        // scroll view: those belong to the editor, and a plugin adding to them broke the
        // text layout badly enough that the code stopped drawing.
        let container = engine.scrollView.enclosingEditorContainer
        let panelHost = container?.pluginPanelHost
        // Each plugin fills its own slot inside the tab strip; both adding straight to
        // the strip made the second panel cover the first.
        let tabs = panelHost.map { host -> PluginPanelTabsView in
            if let existing = host.subviews.compactMap({ $0 as? PluginPanelTabsView }).first {
                return existing
            }
            let view = PluginPanelTabsView(frame: host.bounds)
            view.autoresizingMask = [.width, .height]
            host.addSubview(view)
            return view
        }
        let attachment = PluginUIABI.Attachment(
            window: window,
            scrollView: engine.scrollView,
            textView: engine.textView,
            backdrop: backdrop,
            panelHost: tabs?.slot(for: plugin.id, title: title),
            documentPath: engine.textView.documentFileURL?.path)
        let attached = attachment.withContext { entry($0) } != 0
        if let tabs {
            if attached {
                panelTabs[key] = tabs
                tabs.select(id: plugin.id)
            } else {
                tabs.dropIfEmpty(id: plugin.id)
                if tabs.panelIDs.isEmpty { tabs.removeFromSuperview() }
            }
        }
        // The width is decided after the call, not before: a plugin that declines to
        // attach must not leave the editor 240 points narrower for nothing.
        if attached, let container {
            // A plugin that put something in the strip gets the space; one that did not
            // is asking for a backdrop or a colour only. The width is what the user last
            // dragged it to, so a collapsed panel stays collapsed and a wider one stays
            // wide.
            let wanted = panelHost?.subviews.isEmpty == false
            container.setPluginPanelWidth(wanted ? rememberedPanelWidth() : 0)
        }
        guard attached else { return false }
        attachments[key] = Attachment(backdrop: backdrop)
        teardowns[plugin.id] = teardown
        NotificationCenter.default.post(name: .pluginEditorDidAttach, object: engine.textView,
                                        userInfo: ["pluginID": plugin.id])
        return true
    }

    /// Width to give the panel, from the user's last drag. Zero means they collapsed it.
    private func rememberedPanelWidth() -> CGFloat {
        let stored = SettingsStore.shared.pluginPanelWidth
        guard stored > 0 else { return 0 }
        return min(max(stored, PluginPanelDivider.minimumWidth), PluginPanelDivider.maximumWidth)
    }

    /// Undoes whatever a plugin attached in every editor.
    public func detach(pluginID: String) {
        for key in attachments.keys.filter({ $0.plugin == pluginID }) {
            detach(key: key)
        }
        // Called once: the plugin's teardown has no arguments and undoes everything it
        // attached, so running it per editor would repeat the same work.
        teardowns.removeValue(forKey: pluginID)?()
    }

    private func detach(key: AttachmentKey) {
        guard let attachment = attachments.removeValue(forKey: key) else { return }
        // The plugin owns what it put in the backdrop; clearing it is the one thing
        // the host can do without guessing at the plugin's internals.
        attachment.backdrop.isHidden = true
        attachment.backdrop.image = nil
        if let tabs = panelTabs.removeValue(forKey: key) {
            tabs.remove(id: key.plugin)
            if tabs.panelIDs.isEmpty { tabs.removeFromSuperview() }
        }
    }

    /// Brings an editor's backdrop forward so a plugin can draw on it.
    public func backdrop(for engine: EditorEngine) -> BackdropView {
        let key = ObjectIdentifier(engine)
        if let existing = backdrops[key] { return existing }
        let view = makeBackdrop(for: engine)
        backdrops[key] = view
        return view
    }

    /// Places the backdrop behind the text and makes the text view see through.
    ///
    /// The text view's own background has to be non-opaque for anything behind it to
    /// show, and the scroll view likewise; both are restored by `hideBackdrop`.
    private func makeBackdrop(for engine: EditorEngine) -> BackdropView {
        let backdrop = BackdropView(frame: engine.textView.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.isHidden = true
        engine.textView.addSubview(backdrop, positioned: .below, relativeTo: nil)
        return backdrop
    }

    /// Shows or hides an editor's backdrop, adjusting the layers above it.
    public func setBackdropVisible(_ visible: Bool, for engine: EditorEngine) {
        let backdrop = backdrop(for: engine)
        backdrop.isHidden = !visible
        engine.textView.drawsBackground = !visible
        engine.scrollView.drawsBackground = !visible
        engine.textView.needsDisplay = true
        backdrop.needsDisplay = true
    }

    /// A tab switch only changes containers. Only AppState.close ends the editor lifetime.
    public func forget(engine: EditorEngine) {
        let key = ObjectIdentifier(engine)
        NotificationCenter.default.post(name: .pluginEditorWillClose, object: engine.textView)
        for attachment in attachments.keys.filter({ $0.engine == key }) {
            detach(key: attachment)
        }
        guard let backdrop = backdrops.removeValue(forKey: key) else { return }
        backdrop.removeFromSuperview()
    }
}

extension Notification.Name {
    static let pluginEditorDidAttach = Notification.Name("RideCPP.pluginEditorDidAttach")
    static let pluginEditorWillClose = Notification.Name("RideCPP.pluginEditorWillClose")
}
