import Foundation

/// The interface between the app and a compiled plugin.
///
/// A plugin is a `.dylib` exporting C functions. Going through C rather than a Swift
/// protocol means the host does not need the plugin to have been built against the
/// identical Swift runtime version — a `@_cdecl` symbol is stable in a way that a
/// Swift type layout is not.
///
/// # One version per interface
///
/// Each interface is versioned separately. Adding the UI interface must not force
/// every existing command plugin to be rebuilt, and a plugin that only draws colours
/// should not have to care about the command version at all. A plugin declares the
/// interfaces it actually implements:
///
/// ```json
/// { "abi": { "entry": 1, "command": 1, "ui": 1 } }
/// ```
///
/// The old flat form `{ "abi": 1 }` is still accepted and means «every interface this
/// build has, at that version» — otherwise every existing plugin would stop loading
/// the day a new interface appeared.
///
/// # Plugins run in-process
///
/// This is not a sandbox. A plugin is ordinary Swift linked into the app: it can
/// `import AppKit`, walk `NSApplication.shared.windows`, read files, or spawn
/// processes. That was verified, not assumed. The interfaces below exist to make the
/// common work *convenient*, not to make the plugin *safe*; the only real boundary is
/// that a plugin has to be reviewed before it reaches users.
public enum PluginABI {

    // MARK: - Symbols

    /// Describes the plugin. Required.
    public static let entrySymbol = "ridecpp_plugin_entry"

    /// Runs one of the plugin's commands. Required only when it declares commands.
    public static let commandSymbol = "ridecpp_plugin_command"

    /// Gives the plugin the real UI objects. Required only when it declares `ui`.
    public static let uiSymbol = "ridecpp_plugin_ui"

    /// Tells the plugin where its own folder is. Optional.
    ///
    /// The library is loaded from a private copy in the temporary directory, so a plugin
    /// that bundles resources (a web page, a stylesheet) cannot find them from its own
    /// image path. This symbol is optional and additive: plugins that do not export it
    /// are unaffected.
    public static let environmentSymbol = "ridecpp_plugin_environment"

    /// Releases whatever the plugin attached through the UI interface.
    public static let uiTeardownSymbol = "ridecpp_plugin_ui_teardown"

    // MARK: - Versions

    /// Versions of the interfaces this build implements.
    ///
    /// A plugin asking for a higher version of *one* interface is refused on that
    /// interface only: it keeps working for the ones it declares compatibly, and the
    /// refusal is reported rather than silently degrading.
    public enum Version {
        public static let entry = 1
        public static let command = 1
        public static let ui = 1
    }

    /// What a plugin asked for, per interface.
    public struct DeclaredVersions: Equatable, Sendable {
        public let entry: Int
        public let command: Int?
        public let ui: Int?

        public init(entry: Int, command: Int?, ui: Int?) {
            self.entry = entry
            self.command = command
            self.ui = ui
        }

        /// Reads the `abi` field.
        ///
        /// Accepts `{"abi": 1}` (every interface at 1) and
        /// `{"abi": {"entry": 1, "command": 1, "ui": 1}}`.
        public static func parse(_ value: Any?) -> DeclaredVersions? {
            if let flat = value as? Int {
                // The old flat form covered the interfaces that existed when it was
                // written — entry and command. It must not imply the UI interface,
                // which those plugins have no symbol for; doing so rejected every
                // existing plugin the moment the UI interface was added.
                return DeclaredVersions(entry: flat, command: flat, ui: nil)
            }
            guard let object = value as? [String: Any],
                  let entry = object["entry"] as? Int else { return nil }
            return DeclaredVersions(entry: entry,
                                    command: object["command"] as? Int,
                                    ui: object["ui"] as? Int)
        }

        /// Which interfaces this plugin asked for that this build cannot provide.
        ///
        /// Reported per interface so a plugin with a future UI interface still runs
        /// its commands.
        public var unsupported: [String] {
            var problems: [String] = []
            if entry > Version.entry { problems.append("entry \(entry)") }
            if let command, command > Version.command { problems.append("command \(command)") }
            if let ui, ui > Version.ui { problems.append("ui \(ui)") }
            return problems
        }
    }

    // MARK: - Descriptor

    /// What a plugin says it can do, read from its entry reply.
    public struct Descriptor: Equatable, Sendable {
        public let versions: DeclaredVersions
        public let commands: [Command]
        /// Colours the plugin wants applied, when it declares any.
        public let theme: PluginTheme?

        public init(versions: DeclaredVersions, commands: [Command], theme: PluginTheme? = nil) {
            self.versions = versions
            self.commands = commands
            self.theme = theme
        }

        /// Whether the plugin implements the UI interface.
        public var providesUI: Bool { versions.ui != nil }

        /// Interfaces the plugin asked for that this build does not have.
        public var unsupportedInterfaces: [String] { versions.unsupported }
    }

    /// One command a plugin adds to the editor.
    public struct Command: Equatable, Sendable {
        /// Stable within the plugin, e.g. `format-selection`.
        public let id: String
        /// Menu title.
        public let title: String
        /// Optional keyboard shortcut in `cmd+shift+k` form.
        public let shortcut: String?

        public init(id: String, title: String, shortcut: String?) {
            self.id = id
            self.title = title
            self.shortcut = shortcut
        }
    }
}

// MARK: - Parsing the descriptor

public extension PluginABI {

    /// The payload handed to `ridecpp_plugin_environment`.
    static func encodeEnvironment(id: String, directory: String) -> String {
        let object: [String: Any] = ["id": id, "directory": directory]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    enum ParseFailure: Error, Equatable {
        case notJSON
        case missingVersion
        case unsupportedVersion(String)
        case malformedCommand(String)
        /// The theme was present but not usable.
        ///
        /// Reported separately from a malformed command: a bad palette is cosmetic and
        /// the plugin's commands still work. The caller decides whether it is fatal.
        case malformedTheme

        public var message: String {
            switch self {
            case .notJSON:
                return PluginRuntimeStrings.text("pluginRuntime.error.notJSON")
            case .missingVersion:
                return PluginRuntimeStrings.text("pluginRuntime.error.missingVersion")
            case .unsupportedVersion(let detail):
                return PluginRuntimeStrings.text("pluginRuntime.error.unsupportedVersionDetail", detail)
            case .malformedCommand(let detail):
                return PluginRuntimeStrings.text("pluginRuntime.error.malformedCommand", detail)
            case .malformedTheme:
                return PluginRuntimeStrings.text("pluginRuntime.error.malformedTheme")
            }
        }
    }

    /// Reads the descriptor a plugin returned.
    static func parse(_ reply: String) -> Result<Descriptor, ParseFailure> {
        guard let raw = reply.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return .failure(.notJSON)
        }
        guard let versions = DeclaredVersions.parse(root["abi"]) else {
            return .failure(.missingVersion)
        }
        let problems = versions.unsupported
        guard problems.isEmpty else {
            return .failure(.unsupportedVersion(problems.joined(separator: ", ")))
        }
        let rawCommands = root["commands"] as? [[String: Any]] ?? []
        var commands: [Command] = []
        var seen = Set<String>()
        for entry in rawCommands {
            guard let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !id.isEmpty,
                  let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty else {
                return .failure(.malformedCommand("id and title are required"))
            }
            guard seen.insert(id).inserted else {
                return .failure(.malformedCommand("duplicate command id \(id)"))
            }
            let shortcut = (entry["shortcut"] as? String)?.trimmingCharacters(in: .whitespaces)
            commands.append(Command(id: id, title: title,
                                    shortcut: (shortcut?.isEmpty ?? true) ? nil : shortcut))
        }
        // A present-but-broken theme is refused outright rather than partially
        // applied: mixing some plugin colours with the built-in ones gives the author
        // no way to see which of their values was wrong. The loader treats this as a
        // cosmetic failure and keeps the plugin's commands.
        var theme: PluginTheme?
        if root["theme"] != nil {
            switch PluginTheme.parse(root["theme"]) {
            case .success(let parsed): theme = parsed
            case .failure: return .failure(.malformedTheme)
            }
        }
        return .success(Descriptor(versions: versions, commands: commands, theme: theme))
    }
}

/// Localized strings for the runtime.
enum PluginRuntimeStrings {
    static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: ""),
               arguments: arguments)
    }
}
