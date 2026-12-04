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

    /// The symbol every plugin must export.
    public static let entrySymbol = "ridecpp_plugin_entry"

    /// What the host understands. A plugin declaring a higher version is refused
    /// rather than tried: guessing at its meaning is how a host crashes.
    public static let supportedVersion = 1

    /// What a plugin says it can do, read from `plugin.json` inside the archive.
    public struct Descriptor: Equatable, Sendable {
        /// ABI version the plugin was built against.
        public let abiVersion: Int
        /// Commands the plugin contributes.
        public let commands: [Command]

        public init(abiVersion: Int, commands: [Command]) {
            self.abiVersion = abiVersion
            self.commands = commands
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
        guard let rawCommands = root["commands"] as? [[String: Any]] else {
            // A plugin may legitimately contribute nothing; that is an empty array,
            // not a missing key. Treat missing as empty so a theme-only plugin is
            // not rejected for having no commands.
            return .success(Descriptor(abiVersion: version, commands: []))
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
        return .success(Descriptor(abiVersion: version, commands: commands))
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
