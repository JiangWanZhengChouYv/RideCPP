import Foundation

/// Final safety net between the model and the ghost text.
///
/// Small code models often repeat the code that already follows the caret: a
/// suggestion for `cout << a[i]` can end with the `;` that is already there,
/// and one for `for (...)` can open a second `{` in front of the existing one.
/// Inserting those produces `;;`, `))`, or two block openers. This type removes
/// the duplicated part and stops the suggestion at one statement, so the text
/// on the line keeps a single ending.
public enum InlineSuggestionCleaner {

    /// Returns the part of `suggestion` that is safe to insert before `suffix`,
    /// or "" when nothing useful remains.
    public static func clean(_ suggestion: String, following suffix: String) -> String {
        var text = suggestion
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        while let last = text.last, last.isWhitespace {
            text.removeLast()
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }

        // A semicolon followed by more code on the same line sits in the middle
        // of an expression: `cout << a[0]` answered with `; << endl;`. Only a
        // bare statement terminator is useful here.
        if hasCodeAfterLeadingSemicolon(text) { return "" }

        // Only the rest of the current line can be echoed; anything after a
        // newline is outside this insertion.
        let followingLine = String(suffix.prefix { $0 != "\n" })

        // The model repeated the text after the caret, or only part of it.
        let compactSuggestion = compact(text)
        let compactFollowing = compact(followingLine)
        if !compactFollowing.isEmpty {
            if compactSuggestion.hasPrefix(compactFollowing) { return "" }
            if compactFollowing.hasPrefix(compactSuggestion) { return "" }
        }

        // A suggestion that opens with the same closer the line already starts
        // with (`);` in front of `) {`) would insert a second `)` or `;`.
        if let leading = leadingCloser(text), leading == leadingCloser(followingLine) {
            return ""
        }

        // Closing punctuation at the end of the suggestion is usually the
        // punctuation already waiting after the caret: `;` becomes `;;`,
        // `);` becomes `));`. Keep the copy that is already in the document.
        text = removingClosingOverlap(text, following: followingLine)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }

        // Opening a block that the rest of the line already opens would put a
        // second `{` in front of the existing `) {`.
        if opensBlock(text), followingLineOpensBlock(followingLine) {
            return ""
        }

        // A suggestion that starts on a new line cannot be merged with the
        // text still sitting after the caret. The leftover `;` would end up
        // after the inserted block instead of at the end of the statement.
        if text.hasPrefix("\n"),
           !followingLine.trimmingCharacters(in: .whitespaces).isEmpty {
            return ""
        }

        // One statement or one block: the second `;` in `a = 1; b = 2;` is a
        // new statement, not part of this continuation.
        text = firstStatement(text)

        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
    }

    private static func compact(_ text: String) -> String {
        String(text.filter { !$0.isWhitespace })
    }

    /// Removes a trailing run of `)`, `]`, `}`, `;`, `,` that the suffix
    /// already starts with.
    private static func removingClosingOverlap(_ text: String, following line: String) -> String {
        let closers: Set<Character> = [")", "]", "}", ";", ","]
        var characters = Array(text)
        let target = Array(line)
        let limit = min(characters.count, target.count)
        guard limit > 0 else { return text }
        for count in stride(from: limit, through: 1, by: -1) {
            let tail = characters.suffix(count)
            guard tail.allSatisfy({ closers.contains($0) || $0.isWhitespace }) else {
                continue
            }
            guard Array(tail) == Array(target.prefix(count)) else { continue }
            characters.removeLast(count)
            return String(characters)
        }
        return text
    }

    private static func opensBlock(_ text: String) -> Bool {
        text.first { !$0.isWhitespace } == "{"
    }

    private static func hasCodeAfterLeadingSemicolon(_ text: String) -> Bool {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }),
              text[first] == ";" else {
            return false
        }
        let rest = text[text.index(after: first)...]
        let sameLine = rest.prefix { $0 != "\n" }
        return sameLine.contains { !$0.isWhitespace }
    }

    private static func leadingCloser(_ text: String) -> Character? {
        let closers: Set<Character> = [")", "]", "}", ";", ","]
        guard let first = text.first(where: { !$0.isWhitespace }) else { return nil }
        return closers.contains(first) ? first : nil
    }

    /// Whether the code left on the current line already opens a block,
    /// ignoring a trailing `//` comment.
    private static func followingLineOpensBlock(_ line: String) -> Bool {
        var code = ""
        var inString = false
        var escaped = false
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "/" {
                let next = line.index(after: index)
                if next < line.endIndex, line[next] == "/" { break }
            }
            code.append(character)
            index = line.index(after: index)
        }
        return code.trimmingCharacters(in: .whitespaces).hasSuffix("{")
    }

    /// Cuts the suggestion after its first complete statement or block.
    ///
    /// Semicolons inside `for (…)`, strings and comments do not end anything,
    /// and a `}` only closes the suggestion once its matching `{` was part of
    /// the suggestion.
    private static func firstStatement(_ text: String) -> String {
        let characters = Array(text)
        var paren = 0
        var bracket = 0
        var brace = 0
        var inString = false
        var inCharacter = false
        var inLineComment = false
        var inBlockComment = false
        var index = 0

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil

            if inLineComment {
                if character == "\n" { inLineComment = false }
                index += 1
                continue
            }
            if inBlockComment {
                if character == "*", next == "/" {
                    inBlockComment = false
                    index += 2
                    continue
                }
                index += 1
                continue
            }
            if inString || inCharacter {
                if character == "\\" {
                    index += 2
                    continue
                }
                if inString, character == "\"" { inString = false }
                if inCharacter, character == "'" { inCharacter = false }
                index += 1
                continue
            }

            switch character {
            case "/" where next == "/":
                inLineComment = true
                index += 2
                continue
            case "/" where next == "*":
                inBlockComment = true
                index += 2
                continue
            case "\"":
                inString = true
            case "'":
                inCharacter = true
            case "(":
                paren += 1
            case ")":
                paren = max(0, paren - 1)
            case "[":
                bracket += 1
            case "]":
                bracket = max(0, bracket - 1)
            case "{":
                brace += 1
            case "}":
                brace = max(0, brace - 1)
                if paren == 0, bracket == 0, brace == 0 {
                    return String(characters[0...index])
                }
            case ";":
                if paren == 0, bracket == 0, brace == 0 {
                    return String(characters[0...index])
                }
            default:
                break
            }
            index += 1
        }
        return text
    }
}
