import XCTest
@testable import EditorCore

/// The last filter before ghost text: no duplicated `;`/`)`/`{`, and one
/// statement per suggestion.
final class InlineSuggestionCleanerTests: XCTestCase {

    private func clean(_ suggestion: String, following: String = "") -> String {
        InlineSuggestionCleaner.clean(suggestion, following: following)
    }

    func testKeepsAGenuineContinuation() {
        XCTAssertEqual(clean(" << endl;", following: ""), " << endl;")
        XCTAssertEqual(clean(" (int i = 0; i < n; ++i) {", following: ""),
                       " (int i = 0; i < n; ++i) {")
    }

    /// The model repeats the `;` that is already after the caret. Keeping both
    /// produced `cout << a[i] << endl;;`.
    /// A leading `;` followed by more code splits the line: `cout << a[0]`
    /// answered with `; << endl;` would insert a statement terminator in the
    /// middle of the stream expression. A bare `;` is still fine.
    func testRejectsASemicolonThatSplitsTheLine() {
        XCTAssertEqual(clean("; << endl;"), "")
        XCTAssertEqual(clean(" ; << endl;"), "")
        XCTAssertEqual(clean(";"), ";")
        XCTAssertEqual(clean(";\n    return a;"), ";")
    }

    func testDropsTheSemicolonAlreadyInTheSuffix() {
        XCTAssertEqual(clean(" << endl;", following: ";"), " << endl")
        XCTAssertEqual(clean("(n);", following: ";"), "(n)")
        XCTAssertEqual(clean(";", following: ";"), "")
    }

    /// The same problem for closing brackets: `foo(x` with `);` after the caret
    /// must not become `foo(x););`.
    func testDropsClosingBracketsAlreadyInTheSuffix() {
        XCTAssertEqual(clean("x);", following: ");"), "x")
        XCTAssertEqual(clean("a.end());", following: ");"), "a.end()")
        XCTAssertEqual(clean(") {", following: ") {"), "")
        // A leading `)` followed by `;` would otherwise land in front of the
        // line's own `) {`.
        XCTAssertEqual(clean(");", following: ") {"), "")
    }

    /// `for (...)` followed by `) {` already has its block opener. A suggestion
    /// that starts another `{` would leave two.
    func testRejectsASecondBlockOpener() {
        XCTAssertEqual(clean(" {", following: ") {"), "")
        XCTAssertEqual(clean(" {\n    s += a[i];", following: ") {"), "")
    }

    /// The model sometimes echoes the whole block that already follows.
    func testRejectsAnEchoOfTheFollowingBlock() {
        XCTAssertEqual(clean(" {\n        s += a[i];",
                             following: " {\n        s += a[i];\n    }"), "")
        XCTAssertEqual(clean("x);", following: "x);"), "")
    }

    /// A new-line suggestion leaves whatever is still on the current line after
    /// the inserted block, so the `;` is no longer at the end of the statement.
    func testRejectsNewLineBeforeDanglingText() {
        XCTAssertEqual(clean("\n    for (int i = 0; i < n; i++) {", following: ";"), "")
        XCTAssertEqual(clean("\n    cout << n;", following: ")"), "")
    }

    func testAllowsNewLineWhenTheRestOfTheLineIsEmpty() {
        XCTAssertEqual(clean("\n    cout << n;", following: "\n    return 0;"),
                       "\n    cout << n;")
        XCTAssertEqual(clean("\n    cout << n;", following: "   "), "\n    cout << n;")
    }

    /// Only the first statement is part of this continuation.
    func testStopsAfterTheFirstStatement() {
        XCTAssertEqual(clean("cout << x; return 0;"), "cout << x;")
        XCTAssertEqual(clean("a = 1; b = 2;"), "a = 1;")
    }

    /// Semicolons inside a `for` header or a string do not end the statement.
    func testIgnoresSemicolonsInsideParensAndStrings() {
        XCTAssertEqual(clean(" (int i = 0; i < n; ++i) {"),
                       " (int i = 0; i < n; ++i) {")
        XCTAssertEqual(clean("cout << \"a;b\"; return 0;"), "cout << \"a;b\";")
    }

    /// A complete block is one statement and keeps its closing brace.
    func testKeepsOneCompleteBlock() {
        XCTAssertEqual(clean(" {\n    a[i] = 0;\n    }"),
                       " {\n    a[i] = 0;\n    }")
        XCTAssertEqual(clean(" {\n    a();\n    } else {", following: ""),
                       " {\n    a();\n    }")
    }

    /// A multi-line body may be followed by another statement: the lines belong
    /// to one continuation, and Tab inserts them together.
    func testKeepsAMultiLineConstructAndTheStatementAfterIt() {
        let suggestion = "for (int i = 0; i < n; ++i) {\n"
            + "        sum += i;\n"
            + "    }\n"
            + "    cout << sum;"
        XCTAssertEqual(clean(suggestion), suggestion)
    }

    /// A single-line answer still stops at one statement.
    func testSingleLineAnswerStillStopsAtOneStatement() {
        XCTAssertEqual(clean("a = 1; b = 2;"), "a = 1;")
    }

    /// Opening the same line the document already has would duplicate it.
    func testRejectsAMultiLineEchoOfTheFollowingLine() {
        let following = "\n    cout << sum;\n}"
        let suggestion = "    cout << sum;\n}"
        XCTAssertEqual(clean(suggestion, following: following), "")
    }

    /// A model that loops on one expression must not paint the loop as ghost text.
    func testRejectsARepeatedExpression() {
        let looped = "sum += i * (n - i) * (n - i) * (n - i) * (n - i) * (n - i) * (n - i);"
        XCTAssertEqual(clean(looped), "")
        let repeatedLines = "cout << x;\ncout << x;\ncout << x;\ncout << x;"
        XCTAssertEqual(clean(repeatedLines), "")
    }

    /// A suggestion that legitimately ends before the suffix's punctuation is
    /// left alone.
    func testDoesNotTouchUnrelatedText() {
        XCTAssertEqual(clean("x + 1", following: ";"), "x + 1")
        XCTAssertEqual(clean("x", following: ");"), "x")
    }

    func testTrimsTrailingWhitespaceAndCarriageReturns() {
        XCTAssertEqual(clean("x; \r\n"), "x;")
        XCTAssertEqual(clean(""), "")
        XCTAssertEqual(clean("   "), "")
    }

    // MARK: - Balancing brackets on accept

    func testBalanceLeavesCompleteTextAlone() {
        XCTAssertEqual(InlineSuggestionCleaner.balance("a = f(x[i]);"), "a = f(x[i]);")
        XCTAssertEqual(InlineSuggestionCleaner.balance("if (x) {\n    y();\n}"), "if (x) {\n    y();\n}")
    }

    func testBalanceClosesAnOpenBlockOnItsOwnLine() {
        XCTAssertEqual(InlineSuggestionCleaner.balance("if (x) {", baseIndent: "    "),
                       "if (x) {\n    }")
        XCTAssertEqual(InlineSuggestionCleaner.balance("for (int i = 0; i < n; i++) {\n    sum += i;"),
                       "for (int i = 0; i < n; i++) {\n    sum += i;\n}")
    }

    func testBalanceClosesNestedBracesWithIndentation() {
        XCTAssertEqual(InlineSuggestionCleaner.balance("if (a) {\n    if (b) {"),
                       "if (a) {\n    if (b) {\n    }\n}")
    }

    func testBalanceClosesParensAndBracketsInline() {
        XCTAssertEqual(InlineSuggestionCleaner.balance("foo("), "foo()")
        XCTAssertEqual(InlineSuggestionCleaner.balance("foo(bar["), "foo(bar[])")
        XCTAssertEqual(InlineSuggestionCleaner.balance("if (x > 0) {\n    a = f(x"), "if (x > 0) {\n    a = f(x)\n}")
    }

    func testBalanceIgnoresBracketsInStringsAndComments() {
        XCTAssertEqual(InlineSuggestionCleaner.balance("cout << \"{\";"), "cout << \"{\";")
        XCTAssertEqual(InlineSuggestionCleaner.balance("char c = '{';"), "char c = '{';")
        XCTAssertEqual(InlineSuggestionCleaner.balance("x = 1; // ("), "x = 1; // (")
        XCTAssertEqual(InlineSuggestionCleaner.balance("x = 1; /* ["), "x = 1; /* [")
        XCTAssertEqual(InlineSuggestionCleaner.balance("if (x) { // (\n    y();"),
                       "if (x) { // (\n    y();\n}")
    }
}
