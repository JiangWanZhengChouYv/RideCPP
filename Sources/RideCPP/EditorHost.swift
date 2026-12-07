import SwiftUI
import AppKit
import EditorCore

/// Bridges the AppKit editor engine into SwiftUI.
///
/// The engine owns the `NSScrollView`; this representable just installs it, so
/// each tab's scroll position, selection and undo stack survive view rebuilds.
struct EditorHost: NSViewRepresentable {
    let document: DocumentModel

    func makeNSView(context: Context) -> NSView {
        let container = EditorContainerView()
        container.install(document.engine.scrollView)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let container = nsView as? EditorContainerView else { return }
        container.install(document.engine.scrollView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? EditorContainerView)?.detach()
    }
}

/// Plain view that keeps a single child (the editor's scroll view) sized to fill,
/// leaving room on the right for a plugin panel when one asks for it.
final class EditorContainerView: NSView {
    private weak var installed: NSView?

    /// Where a plugin draws a side panel, if one is attached.
    ///
    /// A real view with a real width, rather than letting plugins add subviews wherever
    /// they like: adding a subview to the scroll view broke its layout and the text
    /// stopped drawing. A plugin gets this container and nothing else, so a mistake in a
    /// plugin cannot take the editor down with it.
    private(set) lazy var pluginPanelHost: NSView = {
        let host = NSView(frame: .zero)
        host.autoresizingMask = []
        host.wantsLayer = true
        return host
    }()

    /// Width the editor gives up while a plugin panel is attached.
    private(set) var pluginPanelWidth: CGFloat = 0

    /// The draggable edge between the editor and the panel.
    private(set) lazy var pluginPanelDivider: PluginPanelDivider = {
        let divider = PluginPanelDivider(frame: .zero)
        divider.onDrag = { [weak self] width in
            guard let self else { return }
            self.setPluginPanelWidth(width)
            self.onPluginPanelWidthChanged?(width)
        }
        return divider
    }()

    /// Notified when the user drags the panel to a new width, so it can be remembered.
    var onPluginPanelWidthChanged: ((CGFloat) -> Void)?

    /// The editor's trailing constraint, swapped when the panel comes or goes.
    private var editorTrailing: NSLayoutConstraint?

    override var isFlipped: Bool { true }

    /// A zero-sized editor is never useful, and a restored window frame can
    /// briefly produce one; this keeps the view out of that state.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Layer-backing plus clipping confines the editor's drawing to this
        // view. Without it, a gutter drawn during an intermediate layout pass
        // leaves stale pixels in the window backing store above the editor —
        // which shows up as a stray vertical line running to the window's top.
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    override func layout() {
        super.layout()
        // The editor scroll view is installed with constraints, but AppKit lays a
        // programmatically added subview out lazily: forcing it here keeps the
        // text view from being left at a stale (often zero) size.
        //
        // The width has to leave room for the plugin panel. Setting the frame to `bounds`
        // unconditionally made the editor full width again on the next pass, undoing the
        // panel's constraint — the panel ended up with no space and the text drew over
        // it.
        if pluginPanelWidth > 0 {
            pluginPanelHost.frame = NSRect(x: bounds.width - pluginPanelWidth, y: 0,
                                           width: pluginPanelWidth, height: bounds.height)
            // Drawn on top of the panel's edge, wide enough to grab.
            pluginPanelDivider.frame = NSRect(x: bounds.width - pluginPanelWidth - 3, y: 0,
                                              width: 4, height: bounds.height)
            for subview in pluginPanelHost.subviews {
                subview.frame = pluginPanelHost.bounds
            }
        }
        (installed as? NSScrollView)?.tile()
    }

    func install(_ view: NSView) {
        guard installed !== view else { return }
        installed?.removeFromSuperview()
        // Constraints, not frames: the container is created by SwiftUI at zero size and
        // sized afterwards, and a frame written here would be that zero — leaving a scroll
        // view with no height, which draws nothing *and* takes no keyboard focus. Both
        // symptoms came from this one line.
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.layer?.masksToBounds = true

        addSubview(view)
        installed = view
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        applyEditorTrailing()
        layoutSubtreeIfNeeded()
        (view as? NSScrollView)?.documentView?.setFrameSize(
            NSSize(width: max(view.bounds.width, 1), height: max(((view as? NSScrollView)?.documentView?.frame.height ?? 0), view.bounds.height)))
    }

    /// Makes room for a plugin panel, or gives the space back when it goes away.
    ///
    /// The editor is constrained to the panel's leading edge, so the editor shrinks
    /// rather than being covered — a panel drawn on top of the text would hide the code
    /// the analysis is about.
    /// Points the editor's trailing edge at the panel, or at the container when there is
    /// no panel. Only this one constraint changes with the width.
    private func applyEditorTrailing() {
        guard let installed else { return }
        editorTrailing?.isActive = false
        let anchor = pluginPanelWidth > 0
            ? pluginPanelHost.leadingAnchor
            : trailingAnchor
        let constraint = installed.trailingAnchor.constraint(equalTo: anchor)
        constraint.isActive = true
        editorTrailing = constraint
    }

    func setPluginPanelWidth(_ width: CGFloat) {
        guard width != pluginPanelWidth else { return }
        pluginPanelWidth = width
        if width > 0 {
            if pluginPanelHost.superview !== self { addSubview(pluginPanelHost) }
            if pluginPanelDivider.superview !== self { addSubview(pluginPanelDivider) }
        } else {
            pluginPanelHost.removeFromSuperview()
            pluginPanelDivider.removeFromSuperview()
        }
        applyEditorTrailing()
        needsLayout = true
        layout()
        (installed as? NSScrollView)?.tile()
    }

    func detach() {
        installed?.removeFromSuperview()
        installed = nil
    }
}

extension NSView {
    /// Walks up to the editor container, which is what owns the panel strip.
    ///
    /// Plugins only ever see a text view and a scroll view, so the host has to find the
    /// container from those.
    var enclosingEditorContainer: EditorContainerView? {
        var view: NSView? = superview
        while let current = view {
            if let container = current as? EditorContainerView { return container }
            view = current.superview
        }
        return nil
    }
}
