import XCTest
import AppKit
import EditorCore
@testable import EditorWindow

/// Tab is the key people press to accept a suggestion. It must work on the
/// first press, and it must not swallow the keystroke when there is nothing to
/// accept.
@MainActor
final class TabAcceptsCompletionTests: XCTestCase {

    /// No `NSWindow`: creating one inside xctest has crashed this suite before.
    /// The completion panel and the text view work without a window.
    private func makeEngine() -> EditorEngine {
        let engine = EditorEngine(settings: EditSettings())
        engine.load(text: "int main() {\n    int flag = 0;\n    fl\n}\n",
                    undoManager: UndoManager())
        engine.textView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        return engine
    }

    private func placeCaretAfterFl(_ engine: EditorEngine) {
        let text = engine.textView.string as NSString
        engine.textView.setSelectedRange(NSRange(location: text.range(of: "    fl\n").location + 6,
                                                 length: 0))
    }

    /// One press. Tab arrives through `insertTab`, which used to indent without
    /// consulting the open list, so the first press did nothing useful.
    func testOneTabAcceptsTheSelectedItem() {
        let engine = makeEngine()
        placeCaretAfterFl(engine)
        engine.textView.showCompletions(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(engine.textView.isShowingCompletions)
        XCTAssertEqual(engine.textView.selectedCompletionText, "flag")

        engine.textView.insertTab(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(engine.textView.string.contains("    flag\n"),
                      "string=\\(engine.textView.string.debugDescription)")
        XCTAssertFalse(engine.textView.isShowingCompletions)
    }

    /// When the completion list and the ghost text are both visible, the ghost
    /// text is the more specific prediction and must win the single Tab press.
    func testTabPrefersTheInlineSuggestionOverTheOpenList() {
        let engine = makeEngine()
        placeCaretAfterFl(engine)
        engine.textView.showCompletions(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(engine.textView.isShowingCompletions)
        XCTAssertEqual(engine.textView.selectedCompletionText, "flag")

        engine.textView.showSuggestion("ag = 1;")
        XCTAssertTrue(engine.textView.hasSuggestion)

        engine.textView.insertTab(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(engine.textView.string.contains("    flag = 1;"),
                      "string=\(engine.textView.string.debugDescription)")
        XCTAssertFalse(engine.textView.string.contains("    flag\n"),
                       "the completion item must not be inserted")
        XCTAssertFalse(engine.textView.isShowingCompletions)
    }

    /// The real key path goes through `keyDown` before `insertTab`; that path
    /// must also let the inline suggestion win over the open list.
    func testKeyDownTabPrefersTheInlineSuggestionOverTheOpenList() {
        let engine = makeEngine()
        placeCaretAfterFl(engine)
        engine.textView.showCompletions(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(engine.textView.isShowingCompletions)

        engine.textView.showSuggestion("ag = 1;")
        XCTAssertTrue(engine.textView.hasSuggestion)

        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: 0, windowNumber: 0, context: nil,
                                     characters: "\t", charactersIgnoringModifiers: "\t",
                                     isARepeat: false, keyCode: 48)
        if let event {
            engine.textView.keyDown(with: event)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertTrue(engine.textView.string.contains("    flag = 1;"),
                      "string=\(engine.textView.string.debugDescription)")
        XCTAssertFalse(engine.textView.string.contains("    flag\n"))
        XCTAssertFalse(engine.textView.isShowingCompletions)
    }

    /// Multi-line ghost text must reserve vertical space visually, pushing the
    /// document lines below it down without changing the string.
    func testMultiLineSuggestionPushesFollowingLinesDown() {
        let engine = makeEngine()
        engine.load(text: "int main() {\n    int flag = 0;\n    \n    return 0;\n}\n",
                    undoManager: UndoManager())
        let view = engine.textView
        let ns = view.string as NSString
        let caret = ns.range(of: "    \n    return").location + 4
        view.setSelectedRange(NSRange(location: caret, length: 0))
        guard let layoutManager = view.layoutManager, let container = view.textContainer else {
            XCTFail("missing text kit stack")
            return
        }
        func returnRect() -> NSRect {
            layoutManager.ensureLayout(for: container)
            let chars = ns.range(of: "    return 0;")
            let glyphs = layoutManager.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
            return layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        }
        let before = returnRect()
        view.showSuggestion("if (flag) {\n    flag = 1;")
        let after = returnRect()
        XCTAssertGreaterThan(after.minY, before.minY + 10,
                             "before=\(before) after=\(after)")
        XCTAssertFalse(view.string.contains("flag = 1"), "document text must stay untouched")

        view.dismissSuggestion()
        let restored = returnRect()
        XCTAssertEqual(restored.minY, before.minY, accuracy: 1.0)
    }

    /// Accepting an open block must also insert its closing brace, aligned with
    /// the caret's line, or the document is left uncompilable.
    func testAcceptingAnOpenBlockBalancesTheBrace() {
        let engine = makeEngine()
        engine.load(text: "int main() {\n    int flag = 0;\n    \n}\n",
                    undoManager: UndoManager())
        let text = engine.textView.string as NSString
        let blank = text.range(of: "    \n}")
        let caret = blank.location + 4
        engine.textView.setSelectedRange(NSRange(location: caret, length: 0))
        engine.textView.showSuggestion("if (flag) {")
        XCTAssertTrue(engine.textView.hasSuggestion)

        engine.textView.insertTab(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(engine.textView.string.contains("    if (flag) {\n    }"),
                      "string=\(engine.textView.string.debugDescription)")
    }

    /// Accepting a suggestion that equals what was typed would consume a
    /// keystroke and change nothing.
    func testTheWordBeingTypedIsNotOffered() {
        let engine = makeEngine()
        let items = engine.textView.completionProvider?
            .completionItems(forPrefix: "fl", document: engine.textView.string, context: .code) ?? []
        XCTAssertFalse(items.contains { $0.text == "fl" },
                       "offered: \\(items.map(\\.text))")
        XCTAssertTrue(items.contains { $0.text == "flag" })
    }

    /// With nothing open, Tab must still indent.
    func testTabIndentsWhenNoListIsOpen() {
        let engine = makeEngine()
        engine.textView.hideCompletions()
        let before = engine.textView.string
        engine.textView.setSelectedRange(NSRange(location: 20, length: 0))
        engine.textView.insertTab(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNotEqual(engine.textView.string, before, "Tab must still indent")
    }

    /// Every edit must notify the owner, which is what invalidates a prediction
    /// still in flight for the older text.
    func testEditsNotifyTheRevisionHook() {
        let engine = makeEngine()
        var revisions = 0
        engine.textView.onDocumentRevisionChanged = { revisions += 1 }
        engine.textView.setSelectedRange(NSRange(location: 0, length: 0))
        engine.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        engine.textView.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(revisions, 2, "each edit must bump the revision")
    }

    /// The ghost text must clear when the line it described changes.
    func testGhostTextClearsOnEdit() {
        let engine = makeEngine()
        engine.textView.setSelectedRange(NSRange(location: 0, length: 0))
        engine.textView.showSuggestion(" (int i = 0; i < n; ++i) {")
        XCTAssertTrue(engine.textView.hasSuggestion)
        engine.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(engine.textView.hasSuggestion, "a suggestion for older text must not linger")
    }
}
