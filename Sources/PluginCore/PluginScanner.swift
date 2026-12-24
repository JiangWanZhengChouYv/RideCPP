import Foundation

/// One entry in the plugins folder, whether or not it loaded.
///
/// A folder that fails to parse still produces an entry: a plugin sitting on disk
/// with nothing in the app to show for it looks like the app is broken.
public struct PluginEntry: Equatable, Sendable {

    /// The folder on disk.
    public let directory: URL
    /// The manifest, when it could be read.
    public let manifest: PluginManifest?
    /// Why it could not be read, when it could not.
    public let failure: PluginManifest.LoadFailure?

    public init(directory: URL, manifest: PluginManifest?, failure: PluginManifest.LoadFailure?) {
        self.directory = directory
        self.manifest = manifest
        self.failure = failure
    }

    /// The manifest's id, or the folder name when it could not be read.
    ///
    /// A failed folder still needs a stable key so its row keeps its identity
    /// across refreshes.
    public var identifier: String {
        manifest?.id ?? "folder:" + directory.lastPathComponent
    }

    /// What to show as the row's title.
    public var title: String {
        manifest?.name ?? directory.lastPathComponent
    }

    public var isLoaded: Bool { manifest != nil }
}

/// Reads the plugins folder.
///
/// Scanning is deliberately separate from running anything: this build only
/// discovers and describes plugins, so the list can be shown and the installation
/// flow can be exercised before any plugin code is ever loaded.
public enum PluginScanner {

    /// Folder scanned under Application Support.
    public static let folderName = "Plugins"

    /// `~/Library/Application Support/RideCPP/Plugins`.
    ///
    /// Uses the running bundle's name so the test build reads its own folder and
    /// the two installations cannot enable each other's plugins.
    public static func defaultDirectory(appName: String? = nil) -> URL {
        AssetPaths.root(.applicationSupportDirectory, name: appName ?? AssetPaths.name)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// Every plugin folder in `directory`, loaded where possible.
    ///
    /// Missing directory is not an error — it means nothing has been installed yet.
    /// Entries are sorted by title so the list does not reorder itself when a
    /// folder happens to be read first.
    public static func scan(directory: URL) -> [PluginEntry] {
        do {
            return try scanChecked(directory: directory)
        } catch {
            return [PluginEntry(directory: directory, manifest: nil, failure: .malformed(error.localizedDescription))]
        }
    }

    public static func scanChecked(directory: URL) throws -> [PluginEntry] {
        let manager = FileManager.default
        let contents: [URL]
        do {
            contents = try manager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }

        var entries: [PluginEntry] = []
        var seenIdentifiers: [String: URL] = [:]
        for url in contents {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }

            switch PluginManifest.load(from: url) {
            case .success(let manifest):
                // Two folders claiming one id would make the enabled state apply to
                // whichever happened to be scanned last; keep the first and mark the
                // rest as duplicates instead of silently dropping them.
                if let first = seenIdentifiers[manifest.id] {
                    entries.append(PluginEntry(
                        directory: url, manifest: nil,
                        failure: .malformed("duplicate id \(manifest.id), also in \(first.lastPathComponent)")))
                    continue
                }
                seenIdentifiers[manifest.id] = url
                entries.append(PluginEntry(directory: url, manifest: manifest, failure: nil))
            case .failure(let failure):
                entries.append(PluginEntry(directory: url, manifest: nil, failure: failure))
            }
        }
        return entries.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    /// Creates the plugins folder if it is not there yet, and returns it.
    ///
    /// The settings page opens this in Finder, and an empty folder that does not
    /// exist yet would make that button appear to do nothing.
    @discardableResult
    public static func ensureDirectory(_ directory: URL) -> Bool {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return true
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }
}
