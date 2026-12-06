import XCTest
@testable import EditorCore

/// Keeping every model selectable while putting the working ones first.
///
/// The filter used to hide non-coder models entirely. That looked broken when the only
/// installed model was something else — an empty picker with no hint about what to add —
/// so the ordering moved here instead, where it is testable.
final class ModelOrderingTests: XCTestCase {

    /// Coder models first, then the rest alphabetically.
    func testCoderModelsSortFirst() {
        let models = ["qwen3.5:4b", "qwen2.5-coder:0.5b", "llama3:8b", "deepseek-coder:1.3b"]
        let ordered = sortedForInlineUse(models)
        XCTAssertEqual(ordered.prefix(2).sorted(),
                       ["deepseek-coder:1.3b", "qwen2.5-coder:0.5b"])
        XCTAssertEqual(Array(ordered.suffix(2)).sorted(), ["llama3:8b", "qwen3.5:4b"])
    }

    func testCoderDetection() {
        XCTAssertTrue(isCoderModel("qwen2.5-coder:0.5b"))
        XCTAssertTrue(isCoderModel("deepseek-coder:1.3b"))
        XCTAssertTrue(isCoderModel("Qwen2.5-CODER:7b"), "case insensitive")
        XCTAssertFalse(isCoderModel("qwen3.5:4b"))
        XCTAssertFalse(isCoderModel("deepseek-r1:1.5b"))
    }

    /// An empty list stays empty rather than becoming an error.
    func testEmptyList() {
        XCTAssertTrue(sortedForInlineUse([]).isEmpty)
    }
}
