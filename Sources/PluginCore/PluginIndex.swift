import Foundation

/// One plugin as described by the published index.
///
/// Distinct from `PluginManifest`, which is what an *installed* plugin carries in
/// its own folder. The index is the catalogue: it knows where to download a plugin
/// and what the current version is; the manifest knows what is already on disk.
public struct PluginIndexEntry: Codable, Equatable, Sendable {

    /// Stable id, the same value the manifest uses.
    public let id: String
    public let name: String
    /// Latest published version.
    public let version: String
    public let author: String
    public let summary: String
    /// Module name of the compiled plugin, i.e. `<entry>.dylib` inside the archive.
    ///
    /// The host looks this up by name, so it is part of the reviewed index rather
    /// than something the archive gets to decide for itself.
    public let entry: String
    /// Where the plugin archive lives. Must be HTTPS: this is code that will be
    /// compiled and loaded, and a plain-HTTP URL would let anyone on the path
    /// substitute their own.
    public let downloadURL: URL
    /// SHA-256 of the archive, lower-case hex.
    ///
    /// Required, not optional. The index is fetched from a URL, so the checksum is
    /// the only thing that ties the bytes on disk to what the reviewing CI checked.
    public let sha256: String
    public let capabilities: [PluginManifest.Capability]
    /// Original source repository, for the "review this before enabling" path.
    public let homepage: URL?

    public init(id: String, name: String, version: String, author: String, summary: String,
                entry: String, downloadURL: URL, sha256: String,
                capabilities: [PluginManifest.Capability], homepage: URL?) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.summary = summary
        self.entry = entry
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.capabilities = capabilities
        self.homepage = homepage
    }
}

// MARK: - Reading the index

public enum PluginIndex {

    /// The format version this build understands.
    public static let supportedFormat = 1

    /// How a downloaded index can be wrong.
    public enum Failure: Error, Equatable {
        case notAnObject
        case unsupportedFormat(Int)
        case malformedEntry(String)

        public var message: String {
            switch self {
            case .notAnObject:
                return PluginIndexStrings.text("pluginIndex.error.notAnObject")
            case .unsupportedFormat(let version):
                return PluginIndexStrings.text("pluginIndex.error.unsupportedFormat", version)
            case .malformedEntry(let detail):
                return PluginIndexStrings.text("pluginIndex.error.malformedEntry", detail)
            }
        }
    }

    /// Parses the published index.
    ///
    /// One bad entry fails the whole index rather than being skipped: the index is
    /// produced by CI, so a malformed entry means something went wrong upstream,
    /// and quietly ignoring it would hide a plugin the user was told to expect.
    public static func parse(_ data: Data) -> Result<[PluginIndexEntry], Failure> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.notAnObject)
        }
        let format = root["format"] as? Int ?? supportedFormat
        guard format == supportedFormat else {
            return .failure(.unsupportedFormat(format))
        }
        guard let rawEntries = root["plugins"] as? [[String: Any]] else {
            return .failure(.notAnObject)
        }

        var entries: [PluginIndexEntry] = []
        var seen = Set<String>()
        for raw in rawEntries {
            guard let entry = entry(from: raw) else {
                let label = (raw["id"] as? String) ?? (raw["name"] as? String) ?? "?"
                return .failure(.malformedEntry(label))
            }
            guard seen.insert(entry.id).inserted else {
                return .failure(.malformedEntry("duplicate id \(entry.id)"))
            }
            entries.append(entry)
        }
        return .success(entries.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        })
    }

    /// Converts one index object, or nil when a required field is missing or wrong.
    static func entry(from raw: [String: Any]) -> PluginIndexEntry? {
        func text(_ key: String) -> String? {
            guard let value = raw[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let id = text("id"), PluginManifest.isValidIdentifier(id),
              let name = text("name"),
              let version = text("version"),
              let author = text("author"),
              let entry = text("entry"), PluginManifest.isValidIdentifier(entry),
              let link = text("download"), let downloadURL = URL(string: link),
              downloadURL.scheme?.lowercased() == "https",
              let sha = text("sha256"), isHexDigest(sha) else {
            return nil
        }
        let summary = text("summary") ?? text("description") ?? ""
        let capabilities = (raw["capabilities"] as? [String] ?? [])
            .compactMap { PluginManifest.Capability(rawValue: $0.lowercased()) }
        let homepage = text("homepage").flatMap(URL.init(string:))
        return PluginIndexEntry(id: id, name: name, version: version, author: author,
                                summary: summary, entry: entry, downloadURL: downloadURL,
                                sha256: sha.lowercased(),
                                capabilities: capabilities, homepage: homepage)
    }

    /// Whether `value` is a 64-character hex string.
    static func isHexDigest(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { "0123456789abcdefABCDEF".unicodeScalars.contains($0) }
    }
}

/// User-visible strings for the index, kept here because `EditorCore` sits below
/// the app layer and cannot use its `L10n`.
enum PluginIndexStrings {
    static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: ""),
               arguments: arguments)
    }
}

// MARK: - Versions

/// Which of two plugin versions is newer.
///
/// A small local version comparison rather than reusing the app's `SemanticVersion`:
/// that type lives in `BuildKit`, and `EditorCore` must not depend upward. Plugin
/// versions carry no build number, so only the three dotted components matter.
public enum PluginVersion {

    /// The numeric components of a version string, ignoring a leading `v`.
    static func components(of text: String) -> [Int]? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("v") || body.hasPrefix("V") { body.removeFirst() }
        guard !body.isEmpty else { return nil }
        var numbers: [Int] = []
        for part in body.split(separator: ".", omittingEmptySubsequences: false) {
            // A suffix such as `-beta` is dropped rather than treated as zero, so
            // `1.2.0-beta` compares equal to `1.2.0` — pre-release ordering is not
            // modelled, and pretending otherwise would invent a rule plugins do
            // not follow.
            let digits = part.prefix { $0.isNumber }
            guard let value = Int(digits) else { return numbers.isEmpty ? nil : numbers }
            numbers.append(value)
        }
        return numbers.isEmpty ? nil : numbers
    }

    /// Whether `candidate` is newer than `current`.
    ///
    /// An unparseable version is treated as *not* newer, so a typo in an index entry
    /// cannot cause an endless string of "update available" prompts.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let new = components(of: candidate), let old = components(of: current) else {
            return false
        }
        let width = max(new.count, old.count)
        for index in 0..<width {
            let lhs = index < new.count ? new[index] : 0
            let rhs = index < old.count ? old[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }
}
