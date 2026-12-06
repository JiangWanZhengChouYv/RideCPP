import AppKit

/// Closes the completion list when the user clicks away from it.
///
/// Neither `setSelectedRanges` nor `mouseDown` covers this: the popup is its own
/// `NSPanel`, so a click can be delivered to the panel or consumed by AppKit's event
/// handling before the text view hears about it, and the caret moves without either
/// override being called. A local monitor sees every event in this app regardless of
/// which view consumes it, which is the only place that reliably catches all the ways
/// a user moves away.
extension CodeTextView {

    /// Installs the monitor once the view is in a window, and removes it on teardown.
    ///
    /// Kept here rather than in the class body: it exists only for the monitor below.
    public func startClickAwayMonitoring() {
        installClickAwayMonitor()
    }

    /// Installs the monitor once the view is in a window.
    ///
    /// Idempotent: `viewDidMoveToWindow` runs again when a tab is dragged between
    /// windows, and a second monitor would dismiss twice for one click.
    public func installClickAwayMonitor() {
        guard clickAwayMonitor == nil else { return }
        clickAwayMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, isShowingCompletions else { return event }
            // A click inside the list is the user choosing an item.
            if let panel = completionPanel, event.window === panel { return event }
            hideCompletions()
            return event
        }
    }

    /// Removes the monitor.
    public func removeClickAwayMonitor() {
        guard let monitor = clickAwayMonitor else { return }
        NSEvent.removeMonitor(monitor)
        clickAwayMonitor = nil
    }
}
