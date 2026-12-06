import AppKit
import EditorWindow
import PluginCore

/// Applies a plugin's colours on top of the editor palette.
///
/// The editor draws with `EditorTheme`'s static colours, so a plugin theme works by
/// overriding the resolved value for specific names rather than by replacing the
/// palette object: `EditorTheme.color(for:)` asks `active` before falling back to
/// its own value.
///
/// What this can and cannot do is worth stating plainly, because it is easy to
/// assume more: it repaints colours the editor already draws with. It cannot move a
/// panel, add a view, change a font or the window layout. A plugin that wants those
/// would need an ABI with view callbacks, which does not exist.
public enum PluginThemeApplier {

    /// The colours currently in force, or empty when no plugin theme is active.
    public private(set) nonisolated(unsafe) static var active: [PluginTheme.ColorName: NSColor] = [:]

    /// Replaces the active theme.
    ///
    /// Passing nil restores the built-in palette. Applying is all-or-nothing: the
    /// parser already refused a partly valid theme, so what arrives here is coherent.
    public static func apply(_ theme: PluginTheme?) {
        // The editor asks through this closure, so it never has to know that plugin
        // themes exist until one is applied.
        EditorTheme.pluginOverride = { name in active[name] }
        guard let theme else {
            active = [:]
            invalidate()
            return
        }
        var resolved: [PluginTheme.ColorName: NSColor] = [:]
        for (name, color) in theme.colors {
            resolved[name] = EditorTheme.color(forPlugin: color, isBackground: name.isBackground)
        }
        active = resolved
        invalidate()
    }

    /// Asks open editors to repaint.
    ///
    /// A theme change alters colours without changing text, so nothing re-lays-out;
    /// the views only need to draw again.
    private static func invalidate() {
        DispatchQueue.main.async {
            // Editors cache their background, caret and selection colours, so they
            // have to re-read them; a plain redraw would keep the previous palette.
            for window in NSApp.windows {
                reloadEditors(in: window.contentView)
            }
            for window in NSApp.windows {
                window.contentView?.needsDisplay = true
            }
            NotificationCenter.default.post(name: .pluginThemeDidChange, object: nil)
        }
    }

    /// Re-applies theme colours to every editor under `view`.
    private static func reloadEditors(in view: NSView?) {
        guard let view else { return }
        if let editor = view as? CodeTextView {
            editor.reloadThemeColours()
        }
        for child in view.subviews {
            reloadEditors(in: child)
        }
    }
}

public extension Notification.Name {
    /// Posted after a plugin theme is applied or cleared.
    static let pluginThemeDidChange = Notification.Name("RideCPP.pluginThemeDidChange")
}
