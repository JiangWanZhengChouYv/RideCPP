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


    /// What one plugin attached, so teardown can undo it.
    private struct Attachment {
        let teardown: PluginUIABI.TeardownFunction?
        let backdrop: BackdropView
    }

    private var attachments: [String: Attachment] = [:]
    /// The backdrop per editor, created on first use.
    private var backdrops: [ObjectIdentifier: BackdropView] = [:]

    public init() {}

    /// Gives a plugin the editor's real views and lets it attach.
    ///
    /// Returns whether the plugin said it attached anything. A plugin that declares
    /// the UI interface but exports no entry symbol is reported by the loader, not
    /// here, so this is only called for a plugin that has one.
    @discardableResult
    public func attach(plugin: PluginLoader.LoadedPlugin,
                       entry: PluginUIABI.EntryFunction,
                       teardown: PluginUIABI.TeardownFunction?,
                       window: NSWindow?,
                       engine: EditorEngine) -> Bool {
        // One backdrop per editor, reused across reloads so repeated attaches do not
        // stack layers on top of each other.
        let key = ObjectIdentifier(engine)
        let backdrop = backdrops[key] ?? makeBackdrop(for: engine)
        backdrops[key] = backdrop

        // The panel host is the editor container's reserved strip, not the window or the
        // scroll view: those belong to the editor, and a plugin adding to them broke the
        // text layout badly enough that the code stopped drawing.
        let container = engine.scrollView.enclosingEditorContainer
        let panelHost = container?.pluginPanelHost
        let attachment = PluginUIABI.Attachment(
            window: window,
            scrollView: engine.scrollView,
            textView: engine.textView,
            backdrop: backdrop,
            panelHost: panelHost)
        let attached = attachment.withContext { entry($0) } != 0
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
        detach(pluginID: plugin.id)
        attachments[plugin.id] = Attachment(teardown: teardown, backdrop: backdrop)
        return true
    }

    /// Width to give the panel, from the user's last drag. Zero means they collapsed it.
    private func rememberedPanelWidth() -> CGFloat {
        let stored = SettingsStore.shared.pluginPanelWidth
        guard stored > 0 else { return 0 }
        return min(max(stored, PluginPanelDivider.minimumWidth), PluginPanelDivider.maximumWidth)
    }

    /// Undoes whatever a plugin attached.
    public func detach(pluginID: String) {
        guard let attachment = attachments.removeValue(forKey: pluginID) else { return }
        attachment.teardown?()
        // The plugin owns what it put in the backdrop; clearing it is the one thing
        // the host can do without guessing at the plugin's internals.
        attachment.backdrop.isHidden = true
        attachment.backdrop.image = nil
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

    /// Forgets one editor's backdrop when its window closes.
    public func forget(engine: EditorEngine) {
        let key = ObjectIdentifier(engine)
        guard let backdrop = backdrops.removeValue(forKey: key) else { return }
        backdrop.removeFromSuperview()
    }
}
