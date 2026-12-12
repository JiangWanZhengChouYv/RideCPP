import XCTest
import AppKit
import EditorCore
@testable import EditorWindow

/// A prediction must see the file it belongs to, not just the current line.
@MainActor
final class InlineContextTests: XCTestCase {

    func testRequestUsesTheFilePrefixNotOnlyTheCurrentLine() {
        let engine = EditorEngine(settings: EditSettings())
        let source = "#include <vector>\nusing namespace std;\nint main() {\n"
            + "    int n;\n    cin >> n;\n    vector<int> a(n);\n    a[0] = 0"
        engine.load(text: source, undoManager: UndoManager())
        engine.textView.setSelectedRange(
            NSRange(location: (source as NSString).length, length: 0))

        var capturedPrefix = ""
        var capturedSuffix = ""
        engine.textView.onRequestSuggestion = { prefix, suffix in
            capturedPrefix = prefix
            capturedSuffix = suffix
            return nil
        }

        engine.textView.requestSuggestionNow()

        XCTAssertTrue(capturedPrefix.contains("#include <vector>"),
                      "prefix=\(capturedPrefix)")
        XCTAssertTrue(capturedPrefix.contains("vector<int> a(n);"),
                      "prefix=\(capturedPrefix)")
        XCTAssertLessThanOrEqual(capturedPrefix.count, 1600)
        XCTAssertLessThanOrEqual(capturedSuffix.count, 900)
    }
}
