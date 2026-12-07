import AppKit
import SwiftUI
import EditorCore
import EditorWindow

/// The editor must draw inside the SwiftUI container, not just inside a bare window.
///
/// Every existing editor check builds its own window and drops the scroll view straight
/// in, so all of them passed while the real window showed an empty editor: the container
/// `EditorHost` installs is where the difference lives. This walks that path — container,
/// install, layout — and asserts the text has a size afterwards.
@MainActor
func checkEditorInContainer() -> (ok: Bool, detail: String) {
    let container = EditorContainerView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
    let window = NSWindow(contentRect: container.frame, styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.contentView = container

    let engine = EditorEngine(settings: EditSettings())
    engine.load(text: "int main() {\n    return 0;\n}\n", undoManager: UndoManager())
    container.install(engine.scrollView)
    container.layoutSubtreeIfNeeded()
    window.makeKeyAndOrderFront(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    container.layoutSubtreeIfNeeded()

    let scroll = engine.scrollView.frame
    let text = engine.textView.frame
    let containerWidth = engine.textView.textContainer?.containerSize.width ?? 0
    // All three have to be real: a container with no width, a text view with no height,
    // or a scroll view left at zero all render nothing.
    let ok = scroll.width > 200 && scroll.height > 100
        && text.width > 100 && text.height > 50
        && containerWidth > 100
    window.orderOut(nil)
    return (ok, "scroll=\(Int(scroll.width))x\(Int(scroll.height)) "
        + "text=\(Int(text.width))x\(Int(text.height)) containerWidth=\(Int(containerWidth))")
}

/// Reading the document back out of the editor must work after the container installs it.
///
/// A blank editor is one symptom; text that cannot be read is the other, and both come
/// from the same place.
@MainActor
func checkEditorTextReadableInContainer() -> (ok: Bool, detail: String) {
    let container = EditorContainerView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
    let window = NSWindow(contentRect: container.frame, styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.contentView = container

    let engine = EditorEngine(settings: EditSettings())
    engine.load(text: "#include <iostream>\nint main() { return 0; }\n", undoManager: UndoManager())
    container.install(engine.scrollView)
    container.layoutSubtreeIfNeeded()
    window.makeKeyAndOrderFront(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    container.layoutSubtreeIfNeeded()

    let hasCode = engine.textView.string.contains("int main")
    let laidOut = engine.textView.layoutManager?.usedRect(for: engine.textView.textContainer!).width ?? 0
    window.orderOut(nil)
    return (hasCode && laidOut > 100,
            "hasCode=\(hasCode) laidOutWidth=\(Int(laidOut))")
}

/// The editor must draw when SwiftUI hosts it, which is how the app actually shows one.
///
/// Going through `NSHostingView` is what makes this different from the other editor
/// checks: SwiftUI sizes its child views itself, and a container that fights that sizing
/// renders an empty editor while every isolated check still passes.
@MainActor
func checkEditorUnderSwiftUIHost() -> (ok: Bool, detail: String) {
    let engine = EditorEngine(settings: EditSettings())
    engine.load(text: "int main() {\n    return 0;\n}\n", undoManager: UndoManager())

    let hosting = NSHostingView(rootView: EditorProbeView(scrollView: engine.scrollView)
        .frame(width: 800, height: 400))
    hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
    let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.contentView = hosting
    window.makeKeyAndOrderFront(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(1.0))

    let scroll = engine.scrollView.frame
    let text = engine.textView.frame
    let hasCode = engine.textView.string.contains("int main")
    window.orderOut(nil)
    let ok = scroll.width > 200 && scroll.height > 100 && text.width > 100 && hasCode
    return (ok, "scroll=\(Int(scroll.width))x\(Int(scroll.height)) "
        + "text=\(Int(text.width))x\(Int(text.height)) hasCode=\(hasCode)")
}

/// Hosts the editor the way `EditorHost` does, for the check above.
private struct EditorProbeView: NSViewRepresentable {
    let scrollView: NSScrollView

    func makeNSView(context: Context) -> NSView {
        let container = EditorContainerView()
        container.install(scrollView)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
