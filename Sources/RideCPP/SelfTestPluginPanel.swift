import AppKit
import EditorWindow

/// The plugin panel must get real space beside the editor, not sit at zero size.
///
/// The panel is invisible when this goes wrong, and a screenshot cannot tell the
/// difference between "not attached" and "attached with no room", so this checks the
/// frames the host computes. Kept in its own file because `SelfTest` is at its length
/// budget.
@MainActor
func checkPluginPanelLayout() -> (ok: Bool, detail: String) {
    let container = EditorContainerView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
    let editor = NSScrollView(frame: .zero)
    container.install(editor)
    container.layoutSubtreeIfNeeded()

    let panel = NSView(frame: .zero)
    container.pluginPanelHost.addSubview(panel)
    container.setPluginPanelWidth(240)
    container.layoutSubtreeIfNeeded()

    let editorFrame = editor.frame
    let hostFrame = container.pluginPanelHost.frame
    let panelFrame = panel.frame
    // The editor keeps the left 660, the panel owns the right 240, and the plugin's own
    // view fills that strip.
    let ok = editorFrame.width == 660 && hostFrame.width == 240
        && hostFrame.minX == 660 && panelFrame.width == 240 && panelFrame.height == 400
    return (ok, "editor=\(editorFrame) host=\(hostFrame) panel=\(panelFrame)")
}

/// Taking the panel away must give the editor its full width back.
@MainActor
func checkPluginPanelRelease() -> (ok: Bool, detail: String) {
    let container = EditorContainerView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
    let editor = NSScrollView(frame: .zero)
    container.install(editor)
    container.layoutSubtreeIfNeeded()

    container.setPluginPanelWidth(240)
    container.layoutSubtreeIfNeeded()
    let narrowed = editor.frame.width

    container.setPluginPanelWidth(0)
    container.layoutSubtreeIfNeeded()
    let restored = editor.frame.width
    let ok = narrowed == 660 && restored == 900
    return (ok, "narrowed=\(narrowed) restored=\(restored)")
}
