import AppKit

/// The UI interface: letting a plugin attach real views, change the window, and draw
/// the editor's background.
///
/// This module exists so `PluginCore` can stay free of AppKit. The core knows *that*
/// a plugin wants to touch the UI and stores the opaque pointer; this module is the
/// only place that knows what such a pointer means.
///
/// # There is no sandbox
///
/// A plugin is ordinary Swift linked into the process. Even without this interface it
/// could `import AppKit` and reach `NSApplication.shared` itself — verified, not
/// assumed. What this interface adds is that the common work becomes convenient and
/// has an explicit lifecycle, so a well-behaved plugin does not have to guess.
///
/// The only real boundary is review before a plugin reaches users.
public enum PluginUIABI {

    /// Version of this interface, independent of the others.
    ///
    /// 2 adds `panelHost` to the context. The field was appended, but `version` now sits
    /// after it, so a plugin built for version 1 would read the version from the wrong
    /// offset — hence a new version rather than a silent addition.
    ///
    /// 3 appends `documentPath` **after** `version`, which older plugins never read, so
    /// they stay compatible.
    public static let version = 3

    /// The context handed to a plugin's UI entry point.
    ///
    /// A struct of pointers rather than individual arguments: adding a field later
    /// means the plugin reads one more member, not that the calling convention breaks.
    ///
    /// Every pointer is owned by the host and valid only for the duration of the call
    /// unless documented otherwise.
    public struct Context {
        /// The `NSWindow` the editor lives in, as an opaque pointer.
        public var window: UnsafeMutableRawPointer?
        /// The editor's `NSScrollView`.
        public var scrollView: UnsafeMutableRawPointer?
        /// The `CodeTextView` itself.
        public var textView: UnsafeMutableRawPointer?
        /// The view that draws behind the editor, for a background image.
        public var backdrop: UnsafeMutableRawPointer?
        /// An empty view beside the editor, sized by the host, for a panel.
        ///
        /// Add subviews here rather than to `window` or `scrollView`. Those are the
        /// editor's own views: adding to the scroll view broke its layout and the text
        /// stopped drawing entirely, which looked like the app had lost the file.
        public var panelHost: UnsafeMutableRawPointer?
        /// Version of the interface this context was built for.
        public var version: Int
        /// Path of the document this editor shows, valid for the duration of the call.
        ///
        /// The window title is the *selected* tab's title, so a plugin that keyed off it
        /// showed whichever file was in front instead of the one its panel belonged to.
        /// nil for an unsaved document.
        public var documentPath: UnsafePointer<CChar>?

        public init(window: UnsafeMutableRawPointer?, scrollView: UnsafeMutableRawPointer?,
                    textView: UnsafeMutableRawPointer?, backdrop: UnsafeMutableRawPointer?,
                    panelHost: UnsafeMutableRawPointer?, version: Int,
                    documentPath: UnsafePointer<CChar>? = nil) {
            self.window = window
            self.scrollView = scrollView
            self.textView = textView
            self.backdrop = backdrop
            self.panelHost = panelHost
            self.version = version
            self.documentPath = documentPath
        }
    }

    /// What a plugin's UI entry point looks like.
    ///
    /// Returns 1 to say it attached something, 0 to say it did not. The host records
    /// that so teardown knows whether to call the plugin back.
    /// `@convention(c)` cannot carry a Swift struct, so the context crosses the
    /// boundary as a raw pointer. The plugin casts it back to `Context`, which is why
    /// `Context` is `@frozen`-shaped: plain pointers and an `Int`, no classes.
    public typealias EntryFunction = @convention(c) (UnsafeRawPointer?) -> Int32

    /// Releases whatever the plugin attached. Optional.
    public typealias TeardownFunction = @convention(c) () -> Void

    /// The symbols a plugin exports when it declares the UI interface.
    public static let entrySymbol = "ridecpp_plugin_ui"
    public static let teardownSymbol = "ridecpp_plugin_ui_teardown"
}

// MARK: - Bridging opaque pointers back to objects

public extension PluginUIABI {

    /// What a host hands to a plugin, already bridged to real objects.
    ///
    /// Constructing this is the host's job; the plugin only ever sees the struct.
    final class Attachment {
        public let window: NSWindow?
        public let scrollView: NSScrollView?
        public let textView: NSTextView?
        /// A layer-backed view placed behind the editor for background images.
        public let backdrop: BackdropView?
        /// An empty view beside the editor for a plugin's own panel.
        public let panelHost: NSView?
        /// The document this editor shows, when it has been saved.
        public let documentPath: String?

        public init(window: NSWindow?, scrollView: NSScrollView?,
                    textView: NSTextView?, backdrop: BackdropView?,
                    panelHost: NSView? = nil, documentPath: String? = nil) {
            self.window = window
            self.scrollView = scrollView
            self.textView = textView
            self.backdrop = backdrop
            self.panelHost = panelHost
            self.documentPath = documentPath
        }

        /// Runs `body` with a context whose pointers refer to these objects.
        ///
        /// The pointers are unretained: they are valid for the call because the
        /// objects are held by this instance, which outlives it.
        public func withContext(_ body: (UnsafeRawPointer?) -> Int32) -> Int32 {
            func call(_ documentPath: UnsafePointer<CChar>?) -> Int32 {
                var context = Context(
                    window: window.map { Unmanaged.passUnretained($0).toOpaque() },
                    scrollView: scrollView.map { Unmanaged.passUnretained($0).toOpaque() },
                    textView: textView.map { Unmanaged.passUnretained($0).toOpaque() },
                    backdrop: backdrop.map { Unmanaged.passUnretained($0).toOpaque() },
                    panelHost: panelHost.map { Unmanaged.passUnretained($0).toOpaque() },
                    version: PluginUIABI.version,
                    documentPath: documentPath)
                return withUnsafePointer(to: &context) { body(UnsafeRawPointer($0)) }
            }
            guard let documentPath else { return call(nil) }
            return documentPath.withCString { call($0) }
        }
    }
}

// MARK: - Backdrop

/// A view that draws an image behind the editor.
///
/// Exists so a plugin can set a background without having to turn off the text view's
/// own drawing — the editor keeps its opaque background and this sits underneath a
/// transparent one.
public final class BackdropView: NSView {

    /// Image drawn to fill the view.
    public var image: NSImage? {
        didSet { needsDisplay = true }
    }

    /// How the image fills the view.
    public var scaling: Scaling = .fill {
        didSet { needsDisplay = true }
    }

    public enum Scaling {
        /// Fill the view, cropping the overflow.
        case fill
        /// Fit inside the view, leaving bars.
        case fit
        /// Tile at natural size.
        case tile
    }

    public override var isFlipped: Bool { true }

    public override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        switch scaling {
        case .fill, .fit:
            let content = scaling == .fill ? image.cgImageFill(rect: bounds)
                                           : image.cgImageFit(rect: bounds)
            guard let content else { return }
            context.draw(content, in: bounds)
        case .tile:
            let size = image.size
            guard size.width > 0, size.height > 0 else { return }
            var y = bounds.minY
            while y < bounds.maxY {
                var x = bounds.minX
                while x < bounds.maxX {
                    image.draw(in: NSRect(x: x, y: y, width: size.width, height: size.height))
                    x += size.width
                }
                y += size.height
            }
        }
    }
}

private extension NSImage {
    /// A `CGImage` cropped to fill `rect`'s aspect ratio.
    func cgImageFill(rect: NSRect) -> CGImage? {
        guard let source = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let sourceAspect = CGFloat(source.width) / CGFloat(source.height)
        let targetAspect = rect.width / rect.height
        var crop = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        if sourceAspect > targetAspect {
            let width = CGFloat(source.height) * targetAspect
            crop.origin.x = (CGFloat(source.width) - width) / 2
            crop.size.width = width
        } else {
            let height = CGFloat(source.width) / targetAspect
            crop.origin.y = (CGFloat(source.height) - height) / 2
            crop.size.height = height
        }
        return source.cropping(to: crop)
    }

    /// A `CGImage` scaled to fit inside `rect`.
    func cgImageFit(rect: NSRect) -> CGImage? {
        cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
