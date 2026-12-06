import Foundation

/// Colours a plugin may override in the editor.
///
/// The set is deliberately closed and small: a plugin can repaint the syntax
/// palette, not rearrange the window. Every name here corresponds to a colour the
/// editor already draws with, so a theme can only make the existing UI look
/// different — it cannot add or move anything.
///
/// Declared in the plugin's `ridecpp_plugin_entry` reply as:
///
/// ```json
/// { "abi": 1, "theme": { "background": "#1E1E1E", "keyword": "#C586C0" } }
/// ```
public struct PluginTheme: Equatable, Sendable {

    /// Colours the editor draws with, by the names used in `EditorTheme`.
    ///
    /// A closed enum rather than free-form strings: an unknown name has no
    /// destination to paint, and accepting it would let a plugin believe it changed
    /// something it did not.
    public enum ColorName: String, CaseIterable, Sendable {
        case background
        case plainText = "plain"
        case selection
        case currentLine
        case cursor
        case keyword
        case type
        case number
        case string
        case comment
        case preprocessor
        case punctuation
        case inlayHint
        case findMatch
        case findCurrentMatch
        case errorText
        case warningText
        case lineNumberText = "lineNumber"
        case lineNumberActiveText = "lineNumberActive"
        case lineNumberBackground
        case lineNumberSeparator

        /// Whether the colour is drawn behind text rather than as text itself.
        ///
        /// Background colours are accepted as opaque hex and applied with reduced
        /// alpha by the applier, so the syntax colours on top stay readable.
        public var isBackground: Bool {
            switch self {
            case .background, .selection, .currentLine, .findMatch, .findCurrentMatch,
                 .lineNumberBackground:
                return true
            default:
                return false
            }
        }
    }

    /// One parsed colour.
    public struct Color: Equatable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    /// Parsed colours, by name.
    public let colors: [ColorName: Color]

    public init(colors: [ColorName: Color]) {
        self.colors = colors
    }

    /// Why a theme could not be used.
    public enum Failure: Error, Equatable {
        /// The `theme` value is present but is not an object.
        case notAnObject
        /// A colour is not `#RRGGBB`.
        case malformedColor(name: String, value: String)

        public var message: String {
            switch self {
            case .notAnObject:
                return PluginThemeStrings.text("pluginTheme.error.notAnObject")
            case .malformedColor(let name, let value):
                return PluginThemeStrings.text("pluginTheme.error.malformedColor", name, value)
            }
        }
    }

    /// Reads a `theme` object from a parsed entry reply.
    ///
    /// Returns nil when the plugin declares no theme at all, which is the case for
    /// every plugin written before this existed — absence is not an error.
    ///
    /// A malformed colour fails the whole theme rather than being skipped. A partly
    /// applied palette is worse than none: the editor would show a mix of the
    /// plugin's colours and the built-in ones, and the user would have no way to tell
    /// which part the plugin got wrong.
    public static func parse(_ value: Any?) -> Result<PluginTheme?, Failure> {
        guard let value else { return .success(nil) }
        guard let object = value as? [String: Any] else {
            return .failure(.notAnObject)
        }
        var colors: [ColorName: Color] = [:]
        for (rawName, rawValue) in object {
            // An unknown name is skipped, not rejected: it means the plugin was
            // written for a host that has a colour this build does not, and the rest
            // of its theme still applies cleanly.
            guard let name = ColorName(rawValue: rawName) else { continue }
            guard let text = rawValue as? String,
                  let color = parseHex(text) else {
                return .failure(.malformedColor(name: rawName,
                                                value: String(describing: rawValue)))
            }
            colors[name] = color
        }
        return .success(PluginTheme(colors: colors))
    }

    /// Parses `#RRGGBB` into components in 0…1.
    ///
    /// Strict about the shape: exactly seven characters and valid hex. `#RGB`,
    /// `#RRGGBBAA` and named colours are refused so a plugin author finds out their
    /// value is wrong instead of seeing it interpreted as something else.
    static func parseHex(_ text: String) -> Color? {
        guard text.count == 7, text.hasPrefix("#") else { return nil }
        let digits = text.dropFirst()
        guard digits.allSatisfy({ $0.isHexDigit }) else { return nil }
        guard let value = UInt32(digits, radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

/// Localized strings for themes.
enum PluginThemeStrings {
    static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: ""),
               arguments: arguments)
    }
}
