import AppKit

/// The draggable edge between the editor and a plugin panel.
///
/// The host owns resizing, not the plugin: a plugin implementing its own dragging would
/// also have to know when it is collapsed, and every plugin would get it slightly wrong.
/// The host gives the plugin a width; the plugin fills it.
final class PluginPanelDivider: NSView {

    /// Called while dragging, with the width the panel should take.
    var onDrag: ((CGFloat) -> Void)?
    /// Where the divider sat, and how wide the panel was, when the drag began.
    var startOriginX: CGFloat = 0
    var startWidth: CGFloat = 0

    /// Narrow enough to stay usable, wide enough that the divider remains grabbable.
    static let minimumWidth: CGFloat = 120
    static let maximumWidth: CGFloat = 560

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.separatorColor.cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// A 1-point line is hard to hit; this widens the target without widening the line.
    override func resetCursorRects() {
        addCursorRect(bounds.insetBy(dx: -3, dy: 0), cursor: .resizeLeftRight)
    }

    /// Width the panel should take for a drag at `point`, in window coordinates.
    ///
    /// Derived from the pointer's position rather than accumulated deltas: deltas drift
    /// when a drag is interrupted, and the divider is one line the user can see, so the
    /// panel edge should sit under the pointer.
    func width(forWindowPointX pointX: CGFloat) -> CGFloat {
        guard let window else { return startWidth }
        let pointInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        // The panel grows as the divider moves left.
        let proposed = window.frame.width - (pointInWindow.x - window.frame.minX)
        return min(max(proposed, Self.minimumWidth), Self.maximumWidth)
    }

    override func mouseDown(with event: NSEvent) {
        startOriginX = frame.minX
        startWidth = superview?.bounds.width ?? 0
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        let pointInSuperview = superview.convert(event.locationInWindow, from: nil)
        // The divider's own left edge follows the pointer; the space to its right is the
        // panel's width.
        let width = superview.bounds.width - pointInSuperview.x
        onDrag?(min(max(width, Self.minimumWidth), Self.maximumWidth))
    }
}
