import AppKit
import EditorCore

// MARK: - Inline suggestions

/// Accepting, dismissing and scheduling the predicted continuation.
///
/// Split out of the main class body to stay within the file budget; the state
/// it touches lives on `CodeTextView` and is internal for this reason.
extension CodeTextView {
public func acceptSuggestion() -> Bool {
    guard inlineSuggestion.isVisible else { return false }
    let text = inlineSuggestion.text
    inlineSuggestion.clear()
    let caret = selectedRange()
    // Re-indent continuation lines to match the caret's column, so a
    // multi-line suggestion does not land flush against the left margin.
    let indented = preparedSuggestion(text, at: caret.location)
    refreshInlineSuggestionLayout()
    insertText(indented, replacementRange: caret)
    onAcceptSuggestion?()
    return true
}

/// The exact text Tab would insert: aligned with the caret and closed.
func preparedSuggestion(_ suggestion: String, at offset: Int) -> String {
    let indented = reindent(suggestion, at: offset)
    return InlineSuggestionCleaner.balance(indented, baseIndent: lineIndent(at: offset))
}

/// Leading whitespace of the document line containing `offset`.
func lineIndent(at offset: Int) -> String {
    let ns = string as NSString
    guard offset <= ns.length else { return "" }
    let lineRange = ns.lineRange(for: NSRange(location: offset, length: 0))
    let beforeCaret = ns.substring(with: NSRange(location: lineRange.location,
                                                 length: offset - lineRange.location))
    return String(beforeCaret.prefix { $0 == " " || $0 == "\t" })
}

/// Aligns the second and later lines of a suggestion with the caret.
func reindent(_ suggestion: String, at offset: Int) -> String {
    let ns = string as NSString
    guard suggestion.contains("\n"), offset <= ns.length else { return suggestion }
    let indent = lineIndent(at: offset)
    guard !indent.isEmpty else { return suggestion }
    var lines = suggestion.components(separatedBy: "\n")
    guard lines.count > 1 else { return suggestion }
    let base = lines[0].prefix { $0 == " " }.count
    lines = [lines[0]] + lines.dropFirst().map { line in
        guard !line.isEmpty else { return line }
        let own = line.prefix { $0 == " " }.count
        let relative = max(0, own - base)
        return indent + String(repeating: " ", count: relative) + line.drop { $0 == " " }
    }
    return lines.joined(separator: "\n")
}

/// Schedules a prediction request after the user stops typing.
///
/// Debounced because every keystroke would otherwise ask the model, and the
/// request that matters is the one for the text the user actually paused on.
public func scheduleSuggestionRequest() {
    guard onRequestSuggestion != nil else { return }
    pendingSuggestionWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
        self?.requestSuggestionNow()
    }
    pendingSuggestionWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.suggestionDelay, execute: work)
}

/// Asks for a prediction for the current caret position.
public func requestSuggestionNow() {
    guard let onRequestSuggestion else { return }
    let ns = string as NSString
    let caret = min(selectedRange().location, ns.length)
    guard selectedRange().length == 0 else { return dismissSuggestion() }
    // Only continue the line being typed; predicting in blank space or in a
    // comment produces noise.
    // `lineRange` for a caret at the start of an empty last line covers that
    // empty line, so the text shown is "" even though the line above is full.
    // Look backwards to the first non-empty line instead of giving up.
    // Only the line being typed is continued. Walking back to the previous
    // non-empty line made a suggestion reappear after Enter, once the line was
    // finished — a prediction for a line the user had already moved past.
    let lineRange = ns.lineRange(for: NSRange(location: caret, length: 0))
    let beforeCaret = ns.substring(with: NSRange(location: lineRange.location,
                                                 length: caret - lineRange.location))
    var trimmed = beforeCaret.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty {
        // The line right after any non-empty line is exactly where the next
        // statement goes — that is the moment a completion is most useful, and
        // withholding it here made the feature feel absent.
        let previous = ns.substring(to: lineRange.location)
            .components(separatedBy: "\n")
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard previous != nil else {
            return dismissSuggestion()
        }
        trimmed = "{"
    }
    guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("#") else {
        return dismissSuggestion()
    }
    // A line that already ends a statement is finished; nothing to continue.
    // `{` is *not* among them any more: the body that follows is the useful
    // multi-line suggestion.
    if trimmed.hasSuffix(";") || trimmed.hasSuffix("}") {
        return dismissSuggestion()
    }
    // The model was trained on a file-level FIM context, not one line. Send the
    // bounded text before the caret (includes, function body, earlier
    // statements) and only the near suffix, so it knows the names and types in
    // scope instead of guessing from the current line alone.
    let prefixStart = max(0, caret - Self.contextPrefixLimit)
    let prefix = ns.substring(with: NSRange(location: prefixStart, length: caret - prefixStart))
    let suffix = String(ns.substring(from: caret).prefix(Self.contextSuffixLimit))
    let requestOffset = caret
    guard let suggestion = onRequestSuggestion(prefix, suffix), !suggestion.isEmpty else {
        return dismissSuggestion()
    }
    // The document may have moved while the model was thinking.
    guard selectedRange().location == requestOffset, selectedRange().length == 0 else { return }
    showSuggestion(suggestion)
}

/// How long typing must pause before a prediction is requested.
static let suggestionDelay: TimeInterval = 0.12

/// Bounded file context sent to the model, in characters. It matches the
/// window used to build the fine-tuning examples; `num_ctx` stays small enough
/// for the local model.
static let contextPrefixLimit = 1600
static let contextSuffixLimit = 900

/// Dismisses the ghost text (Escape, or any edit that invalidates it).
public func dismissSuggestion() {
    guard inlineSuggestion.isVisible else { return }
    inlineSuggestion.clear()
    refreshInlineSuggestionLayout()
}

    /// Paints the predicted continuation as ghost text at the caret.
    func drawInlineSuggestion() {
        guard inlineSuggestion.isVisible, let caretRect = caretRectInView(),
              caretRect.intersects(bounds) else { return }
        let font = self.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        inlineSuggestion.draw(in: self, caretRect: caretRect, font: font)
    }

    /// Rect the caret occupies, in this view's coordinates.
    ///
    /// Built from the line fragment and the glyph's own offset rather than from
    /// `boundingRect(forGlyphRange:)`: a zero-length range has no reliable bounds,
    /// and on a line with trailing spaces the text view reports the fragment's
    /// own rect — which is why the ghost text drifted away from the caret.
    func caretRectInView() -> NSRect? {
        guard let layoutManager, let container = textContainer else {
            return nil
        }
        let length = (string as NSString).length
        let location = min(max(0, selectedRange().location), length)
        // At the end of the document there is no glyph at `location`; anchor to
        // the last one and advance past it.
        let glyphIndex: Int
        var advancePastGlyph = false
        if location >= length, length > 0 {
            glyphIndex = layoutManager.glyphIndexForCharacter(at: length - 1)
            advancePastGlyph = true
        } else {
            glyphIndex = layoutManager.glyphIndexForCharacter(at: location)
        }
        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        var x = lineRect.minX
        if advancePastGlyph {
            x = layoutManager.location(forGlyphAt: glyphIndex).x
                + layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1),
                                             in: container).width
        } else {
            x = layoutManager.location(forGlyphAt: glyphIndex).x
        }
        return NSRect(x: x + textContainerOrigin.x,
                      y: lineRect.minY + textContainerOrigin.y,
                      width: 2,
                      height: lineRect.height)
    }

public func showSuggestion(_ text: String, requestedAt caret: NSRange) {
    guard caret.length == 0, selectedRange() == caret else { return }
    showSuggestion(text)
}

public func showSuggestion(_ text: String?) {
    let offset = selectedRange().location
    guard let text, !text.isEmpty else {
        inlineSuggestion.clear()
        refreshInlineSuggestionLayout()
        return
    }
    // Strip the part the model echoed from the text after the caret, and stop
    // at one statement. Without this, `cout << a[i]` followed by an existing
    // `;` became `cout << a[i] << endl;;`, and `for (…)` gained a second `{`.
    let ns = string as NSString
    guard offset <= ns.length else { return }
    let following = ns.substring(from: offset)
    let cleaned = InlineSuggestionCleaner.clean(text, following: following)
    guard !cleaned.isEmpty else {
        inlineSuggestion.clear()
        refreshInlineSuggestionLayout()
        return
    }
    inlineSuggestion.offer(cleaned, at: offset)
    refreshInlineSuggestionLayout()
}

public var hasSuggestion: Bool { inlineSuggestion.isVisible }

/// Reserves vertical space under the caret line for extra ghost-text lines.
///
/// The document text is untouched: the layout manager temporarily makes the
/// caret's line fragment taller, which pushes every following line down as if
/// the suggestion had already been inserted.
func refreshInlineSuggestionLayout() {
    guard let layoutManager else { return }
    let ns = string as NSString
    let offset = min(max(0, inlineSuggestion.anchor), ns.length)
    let lineRange = ns.lineRange(for: NSRange(location: offset, length: 0))
    if inlineSuggestion.isVisible {
        inlineSuggestion.spacerGlyphRange = layoutManager.glyphRange(
            forCharacterRange: lineRange, actualCharacterRange: nil)
    } else {
        inlineSuggestion.spacerGlyphRange = nil
    }
    let remaining = max(0, ns.length - lineRange.location)
    if remaining > 0 {
        let range = NSRange(location: lineRange.location, length: remaining)
        layoutManager.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
    }
    needsDisplay = true
}

/// Number of lines the preview will draw for the current suggestion.
func inlineSuggestionDisplayLineCount() -> Int {
    guard inlineSuggestion.isVisible else { return 0 }
    let display = preparedSuggestion(inlineSuggestion.text, at: inlineSuggestion.anchor)
    return display.components(separatedBy: "\n").count
}
}

extension CodeTextView: NSLayoutManagerDelegate {
    public func layoutManager(_ layoutManager: NSLayoutManager,
                              shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                              lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
                              baselineOffset: UnsafeMutablePointer<CGFloat>,
                              in textContainer: NSTextContainer,
                              forGlyphRange glyphRange: NSRange) -> Bool {
        guard let target = inlineSuggestion.spacerGlyphRange,
              glyphRange.location == target.location,
              inlineSuggestion.isVisible else { return false }
        let lines = inlineSuggestionDisplayLineCount()
        guard lines > 1 else { return false }
        let font = self.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let lineHeight = layoutManager.defaultLineHeight(for: font)
        lineFragmentRect.pointee.size.height += CGFloat(lines - 1) * lineHeight
        return true
    }
}
