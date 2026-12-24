import Foundation
import CryptoKit

/// Downloads and installs plugins from the published index.
///
/// The order of checks is the whole point: hash first, unzip second, and only then
/// write into the plugins folder. A plugin is code that gets compiled and loaded,
/// so nothing untrusted is allowed to land until its bytes match what CI reviewed.
public final class PluginInstaller {

    public enum InstallError: Error, Equatable {
        case downloadFailed(String)
        case checksumMismatch(expected: String, actual: String)
        case notAZip
        case missingEntryPoint(String)
        case archiveUnreadable(String)

        public var message: String {
            switch self {
            case .downloadFailed(let detail):
                return PluginStrings.text("plugin.install.downloadFailed", detail)
            case .checksumMismatch(let expected, let actual):
                return PluginStrings.text("plugin.install.checksumMismatch", expected, actual)
            case .notAZip:
                return PluginStrings.text("plugin.install.notAZip")
            case .missingEntryPoint(let name):
                return PluginStrings.text("plugin.install.missingEntryPoint", name)
            case .archiveUnreadable(let detail):
                return PluginStrings.text("plugin.install.archiveUnreadable", detail)
            }
        }
    }

    public enum Progress: Equatable {
        case downloading(Double)
        case verifying
        case installing
    }

    private let session: URLSession
    private let fileManager: FileManager

    /// Builds an installer.
    ///
    /// The default session goes through the system proxy when one is configured:
    /// plugin archives are hosted on GitHub, which is unreachable from some networks
    /// without it, and a silent download failure would look like the plugin is gone.
    public init(session: URLSession? = nil, fileManager: FileManager = .default) {
        self.session = session ?? URLSession(configuration: SystemProxy.sessionConfiguration())
        self.fileManager = fileManager
    }

    /// Downloads, verifies and installs `entry` into the plugins directory.
    ///
    /// The destination is replaced only after everything has been verified, so a
    /// failed update leaves the previous version in place rather than a half-written
    /// folder the user cannot tell is broken.
    public func install(_ entry: PluginIndexEntry,
                        into pluginsDirectory: URL,
                        enabled: Bool = true, restoring: Bool = false,
                        progress: @escaping (Progress) -> Void,
                        completion: @escaping (Result<URL, InstallError>) -> Void) {
        guard PluginManifest.isValidIdentifier(entry.id), !entry.id.hasPrefix("."),
              PluginManifest.isValidIdentifier(entry.entry), PluginIndex.isHexDigest(entry.sha256) else {
            return finish(.failure(.notAZip), completion)
        }
        if restoring {
            let inventory = PluginInventory(directory: pluginsDirectory)
            if let data = try? Data(contentsOf: inventory.archive(entry)), Self.sha256(of: data) == entry.sha256 {
                DispatchQueue.global(qos: .utility).async {
                    self.unpackAndInstall(data, entry: entry, into: pluginsDirectory, enabled: enabled,
                                          restoring: true, progress: progress, completion: completion)
                }
                return
            }
        }
        // Captured strongly on purpose. A caller that writes `PluginInstaller()
        // .install(...)` has no other reference, and a weak capture would drop the
        // completion silently — the download would run and then report nothing,
        // which looks exactly like a hang.
        let task = session.downloadTask(with: entry.downloadURL) { [self] location, response, error in
            if let error {
                return self.finish(.failure(.downloadFailed(error.localizedDescription)), completion)
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                return self.finish(.failure(.downloadFailed("HTTP \(http.statusCode)")), completion)
            }
            guard let location, let data = try? Data(contentsOf: location) else {
                return self.finish(.failure(.downloadFailed("empty response")), completion)
            }
            progress(.verifying)
            let actual = Self.sha256(of: data)
            guard actual == entry.sha256.lowercased() else {
                return self.finish(.failure(.checksumMismatch(expected: entry.sha256, actual: actual)),
                                   completion)
            }
            self.unpackAndInstall(data, entry: entry, into: pluginsDirectory,
                                  enabled: enabled, restoring: restoring, progress: progress, completion: completion)
        }
        // Progress reporting is per-download-task rather than byte-level here: the
        // archives are small, and a byte-accurate bar would need a delegate object
        // for a spinner that is on screen for a fraction of a second.
        progress(.downloading(0))
        task.resume()
    }

    // MARK: - Installing

    private func unpackAndInstall(_ data: Data, entry: PluginIndexEntry, into pluginsDirectory: URL,
                                  enabled: Bool, restoring: Bool, progress: @escaping (Progress) -> Void,
                                  completion: @escaping (Result<URL, InstallError>) -> Void) {
        progress(.installing)
        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("ridecpp-plugin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }

        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            let archive = staging.appendingPathComponent("plugin.zip")
            try data.write(to: archive)
            let unpacked = staging.appendingPathComponent("contents", isDirectory: true)
            try fileManager.createDirectory(at: unpacked, withIntermediateDirectories: true)

            guard Self.unzip(archive, to: unpacked) else {
                return finish(.failure(.archiveUnreadable("unzip failed")), completion)
            }
            // A zip made from a folder nests everything one level down; accept both.
            let source = try Self.pluginRoot(in: unpacked, fileManager: fileManager)
            guard source != nil else {
                return finish(.failure(.notAZip), completion)
            }
            let payload = source!

            // The entry point is the one file the host will load; refusing an
            // archive without it turns "plugin does nothing" into an explicit error.
            let entryFile = payload.appendingPathComponent("\(entry.entry).dylib")
            guard fileManager.fileExists(atPath: entryFile.path) else {
                return finish(.failure(.missingEntryPoint("\(entry.entry).dylib")), completion)
            }

            let paths = try fileManager.subpathsOfDirectory(atPath: payload.path)
            for path in paths {
                let file = payload.appendingPathComponent(path)
                if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            try Self.writeInstalledManifest(entry, into: payload)
            guard case .success(let manifest) = PluginManifest.load(from: payload), manifest.id == entry.id,
                  manifest.entryModuleName == entry.entry else { throw CocoaError(.fileReadCorruptFile) }
            let destination = try PluginInventory(directory: pluginsDirectory)
                .install(entry, payload: payload, data: data, enabled: enabled, restoring: restoring)
            finish(.success(destination), completion)
        } catch {
            finish(.failure(.archiveUnreadable(error.localizedDescription)), completion)
        }
    }

    /// Writes the manifest the scanner reads, derived from the index entry.
    ///
    /// Written by the host rather than trusted from the archive: the index is the
    /// reviewed description, and letting the archive describe itself would let it
    /// claim an id or version different from the one that was reviewed.
    static func writeInstalledManifest(_ entry: PluginIndexEntry, into directory: URL) throws {
        var manifest: [String: Any] = [
            "id": entry.id,
            "name": entry.name,
            "version": entry.version,
            "author": entry.author,
            "description": entry.summary,
            // The module name from the index, not the archive's file name: the
            // library is loaded as `<entry>.dylib`, and deriving it from
            // `hello.zip` produced `hello.zip.dylib`, which never exists.
            "entry": entry.entry,
            "capabilities": entry.capabilities.map(\.rawValue)
        ]
        if let homepage = entry.homepage { manifest["homepage"] = homepage.absoluteString }
        let data = try JSONSerialization.data(withJSONObject: manifest,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent(PluginManifest.manifestFileName))
    }

    /// The folder inside an unpacked archive that holds the plugin.
    ///
    /// Returns nil when the archive is empty or has more than one top-level entry,
    /// which is not a plugin and almost certainly represents a mistake.
    static func pluginRoot(in directory: URL, fileManager: FileManager) throws -> URL? {
        let contents = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles])
        guard contents.count == 1, let only = contents.first else {
            // Several files at the top level is a valid flat layout.
            return contents.isEmpty ? nil : directory
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: only.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return directory
        }
        return only
    }

    // MARK: - Helpers

    /// Lower-case hex SHA-256.
    public static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Unzips `archive` into `destination`. Returns whether it succeeded.
    ///
    /// Uses `/usr/bin/ditto`, which is present on every macOS install and preserves
    /// the structure a plugin folder needs.
    static func unzip(_ archive: URL, to destination: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func finish(_ result: Result<URL, InstallError>,
                        _ completion: @escaping (Result<URL, InstallError>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }
}
