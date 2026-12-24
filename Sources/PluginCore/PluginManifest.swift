import Foundation

/// What a plugin declares about itself in its `plugin.json`.
///
/// Kept in `EditorCore` so the parsing and validation rules are testable without a
/// window, and so the future loader and the settings UI agree on one definition of
/// a valid plugin.
public struct PluginManifest: Equatable, Sendable {

    /// What a plugin is allowed to hook into.
    ///
    /// Declared up front so the settings list can say what a plugin would do before
    /// any of its code runs — and so a future loader can refuse a capability it
    /// does not implement instead of failing at call time.
    public enum Capability: String, Codable, CaseIterable, Sendable {
        /// Adds entries to the command palette / menu.
        case command
        /// Contributes colours and fonts.
        case theme
        /// Adds syntax rules for another language.
        case language
        /// Reformats code.
        case formatter
        /// Reacts to build output.
        case build
        /// Draws into the editor: colours, a background, or its own views.
        ///
        /// Added when the UI interface shipped; the registry accepted the plugins but
        /// had no name for what they used, so a plugin declaring it was rejected.
        case ui

        /// Human-readable name, falling back to the raw value for a capability a
        /// newer plugin knows about and this build does not.
        public var displayName: String {
            switch self {
            case .command: return PluginStrings.text("plugin.capability.command")
            case .theme: return PluginStrings.text("plugin.capability.theme")
            case .language: return PluginStrings.text("plugin.capability.language")
            case .formatter: return PluginStrings.text("plugin.capability.formatter")
            case .build: return PluginStrings.text("plugin.capability.build")
            case .ui: return PluginStrings.text("plugin.capability.ui")
            }
        }
    }

    /// Stable identity, e.g. `com.example.format-plus`. Used as the key for the
    /// enabled/disabled state, so it must not change between versions.
    public let id: String
    public let name: String
    public let version: String
    public let author: String
    public let summary: String
    public let capabilities: [Capability]
    /// The folder the manifest was read from.
    public let directory: URL
    /// Module name of the compiled plugin, from the `entry` field the installer
    /// writes. nil for a hand-made plugin folder that predates the field.
    public let entryModuleName: String?

    public init(id: String, name: String, version: String, author: String,
                summary: String, capabilities: [Capability], directory: URL,
                entryModuleName: String? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.summary = summary
        self.capabilities = capabilities
        self.directory = directory
        self.entryModuleName = entryModuleName
    }
}

// MARK: - Reading

public extension PluginManifest {

    /// The file every plugin folder must contain.
    static let manifestFileName = "plugin.json"

    /// Why a plugin could not be read.
    enum LoadFailure: Error, Equatable {
        /// No `plugin.json` in the folder.
        case missingManifest
        /// The file is not valid JSON, or a required field is missing/empty.
        case malformed(String)
        /// The id does not match the allowed shape.
        case invalidIdentifier(String)

        public var message: String {
            switch self {
            case .missingManifest:
                return PluginStrings.text("plugin.error.missingManifest")
            case .malformed(let detail):
                return PluginStrings.text("plugin.error.malformed", detail)
            case .invalidIdentifier(let id):
                return PluginStrings.text("plugin.error.invalidIdentifier", id)
            }
        }
    }

    /// Reads the manifest in `directory`.
    ///
    /// Every failure is reported rather than skipped silently: a plugin folder that
    /// does not load has to appear in the list with its reason, otherwise the user
    /// sees a folder on disk and nothing in the app.
    static func load(from directory: URL) -> Result<PluginManifest, LoadFailure> {
        let file = directory.appendingPathComponent(manifestFileName)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return .failure(.missingManifest)
        } catch {
            return .failure(.malformed(error.localizedDescription))
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.malformed("not a JSON object"))
        }

        func text(_ key: String) -> String? {
            guard let value = root[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        guard let id = text("id") else {
            return .failure(.malformed("missing id"))
        }
        guard isValidIdentifier(id) else {
            return .failure(.invalidIdentifier(id))
        }
        guard let name = text("name") else {
            return .failure(.malformed("missing name"))
        }
        // Version and author are optional: a plugin that omits them is still usable,
        // and refusing to load it would be a surprising failure.
        let version = text("version") ?? ""
        let author = text("author") ?? ""
        let summary = text("description") ?? text("summary") ?? ""
        let capabilities = (root["capabilities"] as? [String] ?? [])
            .compactMap { Capability(rawValue: $0.lowercased()) }
        let module = text("entry")
        if let module, module.contains("/") || module.contains("\0") {
            return .failure(.malformed("invalid entry"))
        }

        return .success(PluginManifest(id: id, name: name, version: version,
                                       author: author, summary: summary,
                                       capabilities: capabilities, directory: directory,
                                       entryModuleName: module))
    }

    /// Whether `id` is safe to use as a persistence key.
    ///
    /// Restricted to lowercase letters, digits, `.`, `-` and `_`: the id is written
    /// into user defaults, and anything exotic there invites a plugin to collide
    /// with another by accident.
    static func isValidIdentifier(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        guard id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        // A leading separator is legal in reverse-DNS ids but a lone `.` is not.
        return id.contains(where: { $0.isLetter || $0.isNumber })
    }
}

/// User-visible strings for plugins.
///
/// `EditorCore` sits below the app layer and so cannot use its `L10n`; this reads
/// the same bundle the app installs its tables into.
enum PluginStrings {
    static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: ""),
               arguments: arguments)
    }
}
