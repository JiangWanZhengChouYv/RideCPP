import Foundation

/// The interface between the app and a compiled plugin.
///
/// A plugin is a `.dylib` exporting one C function. Going through C rather than a
/// Swift protocol means the host does not need the plugin to have been built
/// against the identical Swift runtime version — a `@_cdecl` symbol is stable in a
/// way that a Swift type layout is not.
///
/// The function returns a C string holding a JSON object:
///
/// ```c
/// const char *ridecpp_plugin_entry(void);
/// ```
///
/// JSON rather than a struct of pointers: the payload is small, it survives
/// changes without an ABI break, and a malformed reply is a parse failure instead
/// of a misinterpreted pointer.
public enum PluginABI {

    /// The symbol every plugin must export to describe itself.
    public static let entrySymbol = "ridecpp_plugin_entry"

    /// The symbol a plugin exports to run one of its commands.
    ///
    /// Separate from the descriptor symbol so a plugin that only contributes a
    /// theme does not need to implement anything that runs.
    public static let commandSymbol = "ridecpp_plugin_command"

    /// What the host understands. A plugin declaring a higher version is refused
    /// rather than tried: guessing at its meaning is how a host crashes.
    public static let supportedVersion = 1

    /// What a plugin says it can do, read from `plugin.json` inside the archive.
    public struct Descriptor: Equatable, Sendable {
        /// ABI version the plugin was built against.
        public let abiVersion: Int
        /// Commands the plugin contributes.
        public let commands: [Command]
        /// Colours the plugin wants applied, when it declares any.
        ///
        /// Optional and additive: a plugin that omits it behaves exactly as before,
        /// which is why this did not need an ABI version bump.
        public let theme: PluginTheme?

        public init(abiVersion: Int, commands: [Command], theme: PluginTheme? = nil) {
            self.abiVersion = abiVersion
            self.commands = commands
            self.theme = theme
        }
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

    /// Why a plugin's reply could not be used.
    public enum ParseFailure: Error, Equatable {
        case notJSON
        case missingVersion
        case unsupportedVersion(Int)
        case missingCommands
        case malformedCommand(String)
        case malformedTheme(String)

        public var message: String {
            switch self {
            case .notJSON:
                return PluginRuntimeStrings.text("pluginRuntime.error.notJSON")
            case .missingVersion:
                return PluginRuntimeStrings.text("pluginRuntime.error.missingVersion")
            case .unsupportedVersion(let version):
                return PluginRuntimeStrings.text("pluginRuntime.error.unsupportedVersion",
                                                 version, PluginABI.supportedVersion)
            case .missingCommands:
                return PluginRuntimeStrings.text("pluginRuntime.error.missingCommands")
            case .malformedCommand(let detail):
                return PluginRuntimeStrings.text("pluginRuntime.error.malformedCommand", detail)
            case .malformedTheme(let detail):
                return PluginRuntimeStrings.text("pluginRuntime.error.malformedTheme", detail)
            }
        }
    }

    /// Reads the descriptor a plugin returned.
    public static func parse(_ reply: String) -> Result<Descriptor, ParseFailure> {
        guard let raw = reply.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return .failure(.notJSON)
        }
        guard let version = root["abi"] as? Int else {
            return .failure(.missingVersion)
        }
        guard version == supportedVersion else {
            return .failure(.unsupportedVersion(version))
        }
        // The theme is read before the commands so a bad theme is reported as a bad
        // theme, not as a missing command list.
        let theme: PluginTheme?
        switch PluginTheme.parse(root["theme"]) {
        case .success(let parsed):
            theme = parsed
        case .failure(let failure):
            return .failure(.malformedTheme(failure.message))
        }

        guard let rawCommands = root["commands"] as? [[String: Any]] else {
            // A plugin may legitimately contribute nothing; that is an empty array,
            // not a missing key. Treat missing as empty so a theme-only plugin is
            // not rejected for having no commands.
            return .success(Descriptor(abiVersion: version, commands: [], theme: theme))
        }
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
        return .success(Descriptor(abiVersion: version, commands: commands, theme: theme))
    }
}

// MARK: - Running commands

public extension PluginABI {

    /// What the editor gives a command to work on.
    ///
    /// Only what a command legitimately needs: the text, where the caret is, and
    /// which file. No window, no file system, no process — a command that could
    /// reach those could do anything, and the ABI is the place to be small.
    struct Invocation: Equatable, Sendable {
        public let commandID: String
        public let text: String
        /// UTF-16 offset of the caret.
        public let caret: Int
        /// UTF-16 range of the selection, when there is one.
        public let selectionLength: Int
        /// Base file name, for a command that wants to branch on it.
        public let fileName: String

        public init(commandID: String, text: String, caret: Int,
                    selectionLength: Int, fileName: String) {
            self.commandID = commandID
            self.text = text
            self.caret = caret
            self.selectionLength = selectionLength
            self.fileName = fileName
        }
    }

    /// What a command wants the editor to do.
    ///
    /// A closed set of outcomes rather than a callback the plugin can call later:
    /// a plugin that keeps running after it returns could touch the document while
    /// the user is typing, and there would be no way to bound it.
    enum Outcome: Equatable, Sendable {
        /// Replace the whole document.
        case replaceDocument(String)
        /// Do nothing.
        case noChange
        /// Report a message without touching the text.
        case message(String)
    }

    enum RunFailure: Error, Equatable {
        case symbolMissing
        case returnedNothing
        case notJSON
        case unknownAction(String)
        case missingText

        public var message: String {
            switch self {
            case .symbolMissing:
                return PluginRuntimeStrings.text("pluginRuntime.error.symbolMissing",
                                                 PluginABI.commandSymbol)
            case .returnedNothing:
                return PluginRuntimeStrings.text("pluginRuntime.error.returnedNothing")
            case .notJSON:
                return PluginRuntimeStrings.text("pluginRuntime.error.notJSON")
            case .unknownAction(let action):
                return PluginRuntimeStrings.text("pluginRuntime.error.unknownAction", action)
            case .missingText:
                return PluginRuntimeStrings.text("pluginRuntime.error.missingText")
            }
        }
    }

    /// Encodes an invocation for the plugin to read.
    static func encode(_ invocation: Invocation) -> String {
        let object: [String: Any] = [
            "command": invocation.commandID,
            "text": invocation.text,
            "caret": invocation.caret,
            "selectionLength": invocation.selectionLength,
            "fileName": invocation.fileName
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// Reads what a command wants to do.
    static func parseOutcome(_ reply: String) -> Result<Outcome, RunFailure> {
        guard let raw = reply.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return .failure(.notJSON)
        }
        let action = (root["action"] as? String) ?? ""
        switch action {
        case "replace":
            guard let text = root["text"] as? String else {
                return .failure(.missingText)
            }
            return .success(.replaceDocument(text))
        case "message":
            return .success(.message(root["text"] as? String ?? ""))
        case "none":
            return .success(.noChange)
        default:
            // An unrecognised action is refused rather than treated as "none": a
            // plugin written for a newer host would otherwise appear to work and
            // silently do nothing.
            return .failure(.unknownAction(action))
        }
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
