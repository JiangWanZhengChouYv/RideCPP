import AppKit

/// Shows a predicted continuation as ghost text after the caret.
///
/// Drawn inside the text view rather than as a floating panel: a suggestion
/// belongs to the line it continues, must scroll with it, and must never steal
/// focus or appear over another application. Inline drawing gives all three for
/// free.
///
/// The text is *not* inserted. It exists only as a hint until the user presses
/// Tab, which keeps the document — and the undo history — free of text the user
/// never chose.
public final class InlineSuggestionView {

    /// The suggestion currently offered, and where it would be inserted.
    public private(set) var text: String = ""
    /// Character offset the suggestion is anchored at.
    public private(set) var anchor: Int = 0
    /// Suggestions that span lines get a line-count marker in the preview.
    private(set) var isMultiLine = false
    /// Glyph range of the caret's line while a suggestion reserves space below.
    var spacerGlyphRange: NSRange?

    public var isVisible: Bool { !text.isEmpty }

    /// Replaces the current suggestion.
    ///
    /// Rejections are silent: a continuation that does not start where the caret
    /// is now, or that is already present, is simply dropped.
    public func offer(_ suggestion: String, at offset: Int) {
        // Only trailing whitespace is dropped: the leading space is meaningful,
        // since `for` followed by ` (int i...` must not become `for(int`.
        let normalised = suggestion.replacingOccurrences(of: "\r\n", with: "\n")
        let cleaned = String(normalised.reversed().drop { $0.isWhitespace }.reversed())
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            clear()
            return
        }
        text = cleaned
        anchor = offset
        isMultiLine = cleaned.contains("\n")
    }

    public func clear() {
        text = ""
        isMultiLine = false
    }

    /// Advance the anchor after the user typed inside the suggestion's line.
    ///
    /// Without this the ghost text slides one character to the left on every
    /// keystroke, which makes it look like it is running away.
    public func shiftAnchor(by delta: Int) {
        guard isVisible else { return }
        anchor = max(0, anchor + delta)
    }

    /// Draws the ghost text at the caret.
    ///
    /// - Parameter caretScreenRect: the caret's rect in the text view's own
    ///   coordinates, already including the container inset.
    public func draw(in textView: NSTextView, caretRect: NSRect, font: NSFont) {
        guard isVisible else { return }
        // Draw what Tab would insert, including the alignment and any bracket
        // closers added on accept, so the preview never lies.
        let display = (textView as? CodeTextView)?.preparedSuggestion(text, at: anchor) ?? text
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        let lines = display.components(separatedBy: "\n")
        let lineHeight = caretRect.height
        let originY = caretRect.minY + (caretRect.height - font.ascender) / 4
        let containerOrigin = textView.textContainerOrigin
        let padding = textView.textContainer?.lineFragmentPadding ?? 5
        let background = textView.backgroundColor
        var lastX = caretRect.maxX
        var lastWidth: CGFloat = 0
        var lastIndex = 0

        for (index, line) in lines.enumerated() {
            guard !line.isEmpty else { continue }
            // Continuation lines already carry their indentation as literal
            // spaces, so start them at the container's left edge rather than
            // adding the indent a second time.
            let x = index == 0 ? caretRect.maxX : containerOrigin.x + padding
            // Cover code already on the lines below: multi-line ghost text is
            // drawn over the document, and without an opaque backing the two
            // sets of glyphs overlap into noise.
            let top = caretRect.minY + CGFloat(index) * lineHeight
            let cover = NSRect(x: x, y: top, width: max(0, textView.bounds.maxX - x),
                               height: lineHeight)
            background.setFill()
            cover.fill()
            let origin = NSPoint(x: x, y: originY + CGFloat(index) * lineHeight)
            (line as NSString).draw(at: origin, withAttributes: attributes)
            lastX = x
            lastWidth = (line as NSString).size(withAttributes: attributes).width
            lastIndex = index
        }

        if lines.count > 1 {
            // A small marker so the user knows how many lines Tab inserts.
            let marker = " ⏎\(lines.count)"
            let markerAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: font.pointSize * 0.7),
                .foregroundColor: NSColor.tertiaryLabelColor.withAlphaComponent(0.8)
            ]
            (marker as NSString).draw(
                at: NSPoint(x: lastX + lastWidth + 2, y: originY + CGFloat(lastIndex) * lineHeight),
                withAttributes: markerAttributes)
        }
    }
}
