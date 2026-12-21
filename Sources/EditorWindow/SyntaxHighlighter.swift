import AppKit
import EditorCore

/// Applies syntax colors to the text view.
///
/// Colors are installed as *temporary attributes* on the layout manager, which
/// is what keeps highlighting out of the document's attribute storage and out of
/// the undo stack: the user's undo history only contains text edits.
public final class SyntaxHighlighter {

    /// Files bigger than this are highlighted by visible range only.
    public static let largeFileThreshold = 1024 * 1024
    /// Files bigger than this are not highlighted at all.
    public static let maximumHighlightedSize = 12 * 1024 * 1024

    public weak var textView: CodeTextView?
    public private(set) var lastTokenCount = 0

    private var usesViewport = false

    @objc func viewportChanged() {
        if usesViewport { scheduleHighlight() }
    }

    private var pendingWork: DispatchWorkItem?
    private let highlightDelay: TimeInterval = 0.06

    public init(textView: CodeTextView) {
        self.textView = textView
    }

    deinit {
        pendingWork?.cancel()
    }

    /// Schedules a full highlight after a short debounce.
    public func scheduleHighlight() {
        guard textView != nil else { return }
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.highlightNow()
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + highlightDelay, execute: work)
    }

    /// Highlights immediately (used after loading a file).
    ///
    /// Always on the main thread: `NSLayoutManager` is not thread-safe, and one
    /// out-of-range `addTemporaryAttribute` corrupts it badly enough that the crash
    /// surfaces later, in `drawRect`, on whatever thread happens to draw next — which is
    /// how this was first seen.
    public func highlightNow() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.highlightNow() }
            return
        }
        pendingWork?.cancel()
        guard let textView, let layoutManager = textView.layoutManager else { return }
        let nsText = textView.string as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        // Clear previous colors.
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)

        let byteCount = textView.string.utf8.count
        usesViewport = byteCount > Self.largeFileThreshold && byteCount <= Self.maximumHighlightedSize
        guard byteCount <= Self.maximumHighlightedSize else {
            lastTokenCount = 0
            return
        }

        let source: String
        if usesViewport {
            // Only highlight what is on screen (plus a margin) for big files.
            let visible = textView.visibleRect
            if let container = textView.textContainer {
                let glyphs = layoutManager.glyphRange(forBoundingRect: visible.insetBy(dx: 0, dy: -visible.height), in: container)
                let chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                // The document can change between asking for the glyph range and using
                // it; `substring(with:)` on a stale range raises rather than returning.
                guard chars.location >= 0, chars.location + chars.length <= nsText.length else {
                    return
                }
                let lines = nsText.lineRange(for: chars)
                source = nsText.substring(with: lines)
                applyColors(on: source, at: lines.location, layoutManager: layoutManager)
                return
            }
        }
        source = textView.string
        applyColors(on: source, at: 0, layoutManager: layoutManager)
    }

    private func applyColors(on source: String, at baseLocation: Int, layoutManager: NSLayoutManager) {
        let tokens = CppLexer.tokenize(source)
        lastTokenCount = tokens.count
        // Group by color so the layout manager does fewer attribute runs.
        var rangesByKind: [SyntaxToken.Kind: [NSRange]] = [:]
        for token in tokens {
            let shifted = NSRange(location: token.range.location + baseLocation, length: token.range.length)
            rangesByKind[token.kind, default: []].append(shifted)
        }
        // Clamped against the layout manager's own text length, not the string we were
        // handed: the document can change between reading it and applying attributes, and
        // an out-of-range `addTemporaryAttribute` corrupts the layout manager's internal
        // runs — the crash appeared later, in `drawRect`, on a background thread, reading
        // an address nothing had written.
        let limit = layoutManager.textStorage?.length ?? 0
        for (kind, ranges) in rangesByKind {
            let color = EditorTheme.color(for: kind)
            for range in ranges where range.location >= 0 && range.length > 0 {
                guard range.location + range.length <= limit else { continue }
                layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
            }
        }
        // Re-apply error/warning text colours last: this pass just overwrote the
        // whole visible range with syntax colours, so without this an error's red
        // text would disappear on the next keystroke and only come back when
        // clangd reported again.
        textView?.reapplyDiagnosticColors()
    }

    /// Restores the plain text color without re-lexing.
    public func clearHighlighting() {
        guard let textView, let layoutManager = textView.layoutManager else { return }
        let full = NSRange(location: 0, length: (textView.string as NSString).length)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        lastTokenCount = 0
    }
}
