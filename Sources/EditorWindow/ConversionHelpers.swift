import AppKit
import ObjectiveC

/// Storage the completion monitor needs, kept off `CodeTextView` because that class is
/// at its length budget.
extension CodeTextView {
    /// Watches for clicks anywhere in the app while the list is open.
    var clickAwayMonitor: Any? {
        get { objc_getAssociatedObject(self, &Self.monitorKey) }
        set { objc_setAssociatedObject(self, &Self.monitorKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }

    private nonisolated(unsafe) static var monitorKey: UInt8 = 0
}
