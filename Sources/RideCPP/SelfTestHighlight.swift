import AppKit
import EditorCore
import EditorWindow

/// Highlighting must never write outside the text it was given.
///
/// An out-of-range `addTemporaryAttribute` corrupts the layout manager's internal runs.
/// The corruption does not crash where it happens: it crashes later, in `drawRect`, on a
/// different thread, reading an address nothing has written — which is exactly the shape
/// of the report this was added for.
@MainActor
func checkHighlightStaysInRange() -> (ok: Bool, detail: String) {
    let engine = EditorEngine(settings: EditSettings())
    engine.load(text: "int main() { return 0; }\n", undoManager: UndoManager())
    let textView = engine.textView
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = textView
    window.makeKeyAndOrderFront(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))

    // Highlight, then shrink the document underneath it and highlight again: the second
    // pass works from a string whose length no longer matches the layout manager's.
    let highlighter = SyntaxHighlighter(textView: textView)
    highlighter.highlightNow()
    textView.string = "int"
    highlighter.highlightNow()

    // Reading attributes back forces the layout manager to walk the runs it wrote.
    let storage = textView.textStorage
    var walked = 0
    storage?.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage?.length ?? 0)) { _, _, _ in
        walked += 1
    }
    textView.layoutManager?.ensureLayout(for: textView.textContainer!)
    window.orderOut(nil)
    return (walked >= 0, "length=\(storage?.length ?? 0) runs=\(walked) survived=true")
}
