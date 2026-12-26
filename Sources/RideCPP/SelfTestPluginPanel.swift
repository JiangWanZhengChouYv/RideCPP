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

/// A tiny UI plugin that accepts only a real panel slot. No user plugin is loaded.
@MainActor
private func panelFixture(in root: URL) throws -> PluginCenter {
    let folder = root.appendingPathComponent("com.selftest.panel")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #"{"id":"com.selftest.panel","name":"Panel","version":"1.0.0","entry":"panel","capabilities":["ui"]}"#
        .write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
    let source = root.appendingPathComponent("panel.c")
    try #"""
    const char *ridecpp_plugin_entry(void) { return "{\"abi\":{\"entry\":1,\"ui\":1}}"; }
    struct Context { void *window, *scroll, *text, *backdrop, *panel; };
    int ridecpp_plugin_ui(struct Context *ctx) { return ctx && ctx->panel && ctx->text; }
    """#.write(to: source, atomically: true, encoding: .utf8)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
    compiler.arguments = ["-dynamiclib", source.path, "-o", folder.appendingPathComponent("panel.dylib").path]
    try compiler.run()
    compiler.waitUntilExit()
    guard compiler.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    let plugins = PluginCenter(directory: root)
    plugins.checkHealth(settings: SettingsStore.shared)
    return plugins
}

extension SelfTestRunner {
    /// Exercise SwiftUI's actual tab change, including the deferred plugin mount.
    func checkPluginEditorClose(_ state: AppState, closing: DocumentModel, remaining: DocumentModel) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        guard let plugins = try? panelFixture(in: root) else {
            record("plugin-editor-close", false, "could not compile panel fixture")
            return
        }
        let key = ObjectIdentifier(state)
        let saved = state.pluginCenter
        AppState.pluginCenters[key] = plugins
        defer {
            state.pluginUIHost.detach(pluginID: "com.selftest.panel")
            AppState.pluginCenters[key] = saved
        }
        let probe = EditorProbe()
        let center = NotificationCenter.default
        center.addObserver(probe, selector: #selector(EditorProbe.observe), name: .pluginEditorWillClose, object: nil)
        center.addObserver(probe, selector: #selector(EditorProbe.observe), name: .pluginEditorDidAttach, object: nil)
        defer { center.removeObserver(probe) }
        await settle()
        state.attachPluginUILater(to: closing)
        await settle()
        let backdrop = state.pluginUIHost.backdrop(for: closing.engine)
        let other = state.pluginUIHost.backdrop(for: remaining.engine)
        let first = ObjectIdentifier(closing.engine.textView)
        let second = ObjectIdentifier(remaining.engine.textView)
        let mounted = probe.attached.contains(first)
        probe.attached.removeAll()
        state.close(document: closing, askToSave: false)
        state.close(document: closing, askToSave: false)
        await settle()
        let container = remaining.engine.scrollView.enclosingEditorContainer
        let visible = container?.pluginPanelHost.window != nil && (container?.pluginPanelWidth ?? 0) > 0
        record("plugin-editor-close", probe.closed == [first] && state.selectedDocument === remaining
               && backdrop.superview == nil && other.superview === remaining.engine.textView,
               "closed=\(probe.closed.count) sibling=\(state.selectedDocument === remaining)")
        record("plugin-editor-remount", mounted && probe.attached.contains(second) && visible,
               "first=\(mounted) reattached=\(probe.attached.contains(second)) visible=\(visible)")
    }
}

private final class EditorProbe: NSObject {
    var closed: [ObjectIdentifier] = []
    var attached: [ObjectIdentifier] = []

    @objc func observe(_ note: Notification) {
        guard let editor = note.object as? NSTextView else { return }
        if note.name == .pluginEditorWillClose { closed.append(ObjectIdentifier(editor)) }
        if note.name == .pluginEditorDidAttach { attached.append(ObjectIdentifier(editor)) }
    }
}
