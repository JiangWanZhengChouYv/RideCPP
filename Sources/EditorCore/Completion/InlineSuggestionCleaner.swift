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
        if isDegenerate(text) { return "" }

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

        // A suggestion that already produced the line waiting after the caret
        // would duplicate it wholesale.
        if echoesNextLine(text, suffix: suffix) { return "" }

        // Single-line answers still stop at one statement (`a = 1; b = 2;`).
        // A construct that spans lines — a loop with its body, or two lines that
        // belong together — may carry a few complete statements, bounded so Tab
        // never inserts half a screen of code.
        let first = firstStatement(text)
        text = first.contains("\n") ? cutMultiLine(text) : first

        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
    }

    /// Multi-line suggestions may hold up to this many complete statements and
    /// this much text; anything past it is cut at the last whole statement.
    static let maximumSuggestionUnits = 3
    static let maximumSuggestionLines = 6
    static let maximumSuggestionCharacters = 400

    /// Keeps as many complete statements as fit the limits, cutting only between
    /// them. An unfinished tail is kept as-is, since it is still a valid
    /// continuation at the caret.
    private static func cutMultiLine(_ text: String) -> String {
        let characters = Array(text)
        var paren = 0
        var bracket = 0
        var brace = 0
        var inString = false
        var inCharacter = false
        var inLineComment = false
        var inBlockComment = false
        var boundaries: [Int] = []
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
                if paren == 0, bracket == 0, brace == 0 { boundaries.append(index) }
            case ";":
                if paren == 0, bracket == 0, brace == 0 { boundaries.append(index) }
            default:
                break
            }
            index += 1
        }

        var chosen: Int?
        var units = 0
        for (position, boundary) in boundaries.enumerated() {
            let candidate = String(characters[0...boundary])
            let lines = candidate.filter { $0 == "\n" }.count + 1
            // The first whole construct is always kept, however long; the limits
            // decide whether a second or third one joins it.
            if position > 0 {
                guard units < maximumSuggestionUnits,
                      candidate.count <= maximumSuggestionCharacters,
                      lines <= maximumSuggestionLines else { break }
            }
            chosen = boundary
            units += 1
        }

        let end = chosen.map { $0 + 1 } ?? min(characters.count, maximumSuggestionCharacters)
        var result = String(characters[0..<end])
        while let last = result.last, last == "\n" { result.removeLast() }
        return result
    }

    /// True when the suggestion's first code line repeats the first non-empty
    /// line waiting after the caret.
    private static func echoesNextLine(_ text: String, suffix: String) -> Bool {
        let nextLine = suffix.components(separatedBy: "\n")
            .map { compact($0) }
            .first { $0.count > 3 }
        guard let nextLine else { return false }
        let firstLine = text.components(separatedBy: "\n")
            .map { compact($0) }
            .first { !$0.isEmpty }
        return firstLine == nextLine
    }

    /// Appends the closing brackets a suggestion leaves open.
    ///
    /// A model often stops after `if (x) {` or `for (...)` halfway through a
    /// line. Accepting that as-is leaves the document uncompilable, so missing
    /// `)`, `]` and `}` are added in reverse order; braces get their own line
    /// at the opener's indentation. Brackets inside strings, characters and
    /// comments are ignored. `baseIndent` is the document indentation of the
    /// caret's line, used for braces opened on the suggestion's first line.
    public static func balance(_ suggestion: String, baseIndent: String = "") -> String {
        let lines = suggestion.components(separatedBy: "\n")
        let indents = lines.enumerated().map { index, line -> String in
            index == 0 ? baseIndent : String(line.prefix { $0 == " " || $0 == "\t" })
        }
        var stack: [(character: Character, indent: String)] = []
        for token in bracketTokens(Array(suggestion)) {
            switch token.character {
            case "(", "[", "{":
                stack.append((token.character, indents[min(token.line, indents.count - 1)]))
            case ")", "]", "}":
                let wanted: Character = token.character == ")" ? "(" : (token.character == "]" ? "[" : "{")
                if let last = stack.lastIndex(where: { $0.character == wanted }) {
                    stack.removeLast(stack.count - last)
                }
            default:
                break
            }
        }

        guard !stack.isEmpty else { return suggestion }
        var result = suggestion
        while let last = result.last, last.isWhitespace { result.removeLast() }
        for opener in stack.reversed() {
            switch opener.character {
            case "{":
                result += "\n" + opener.indent + "}"
            case "(":
                result.append(")")
            default:
                result.append("]")
            }
        }
        return result
    }

    /// Brackets in code order, skipping strings, characters and comments.
    private static func bracketTokens(_ characters: [Character]) -> [(character: Character, line: Int)] {
        var tokens: [(character: Character, line: Int)] = []
        var inString = false
        var inCharacter = false
        var inLineComment = false
        var inBlockComment = false
        var line = 0
        var index = 0

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil

            if inLineComment {
                if character == "\n" { inLineComment = false; line += 1 }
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
            case "(", ")", "[", "]", "{", "}":
                tokens.append((character, line))
            case "\n":
                line += 1
            default:
                break
            }
            index += 1
        }
        return tokens
    }

    /// Small models sometimes loop on one expression. A suggestion that repeats a
    /// six-character run five times, or mostly repeats one line, is noise the
    /// user would have to delete.
    static func isDegenerate(_ text: String) -> Bool {
        let characters = Array(text)
        guard characters.count <= maximumSuggestionCharacters else { return true }
        if characters.count >= 24 {
            var counts: [String: Int] = [:]
            for index in 0...(characters.count - 6) {
                let gram = String(characters[index..<(index + 6)])
                let count = (counts[gram] ?? 0) + 1
                if count >= 5 { return true }
                counts[gram] = count
            }
        }
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.count >= 4,
           Set(lines).count * 2 <= lines.count {
            return true
        }
        return false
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
