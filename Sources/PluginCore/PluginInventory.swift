import Foundation

/// Kept beside Plugins so deleting the installation directory doesn't erase recovery data.
public struct PluginInventory {
    public struct Record: Codable, Identifiable, Sendable {
        public let id: String
        public let version: String
        public let source: PluginIndexEntry?
        public var enabled: Bool
        let folder: String
    }

    private static let lock = NSLock()
    private let directory: URL
    private let store: URL
    private var receipt: URL { store.appendingPathComponent("installed.json") }
    private let manager = FileManager.default

    public init(directory: URL) {
        self.directory = directory
        store = directory.deletingLastPathComponent()
            .appendingPathComponent(directory.lastPathComponent + "-Recovery", isDirectory: true)
    }

    private func read() throws -> [Record] {
        do {
            let records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: receipt))
            for record in records {
                guard PluginManifest.isValidIdentifier(record.id), !record.folder.contains("/"),
                      !["", ".", ".."].contains(record.folder) else { throw CocoaError(.fileReadCorruptFile) }
                if let source = record.source {
                    guard source.id == record.id, source.version == record.version,
                          PluginManifest.isValidIdentifier(source.entry),
                          PluginIndex.isHexDigest(source.sha256), source.downloadURL.scheme == "https" else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
            }
            return records
        } catch CocoaError.fileReadNoSuchFile { return [] }
    }

    private func save(_ records: [Record]) throws {
        try manager.createDirectory(at: store, withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: receipt, options: .atomic)
    }

    func archive(_ entry: PluginIndexEntry) -> URL {
        store.appendingPathComponent(entry.id + "-" + entry.sha256 + ".zip")
    }

    public func hasBackup(_ entry: PluginIndexEntry) -> Bool {
        guard PluginManifest.isValidIdentifier(entry.id), PluginIndex.isHexDigest(entry.sha256),
              let data = try? Data(contentsOf: archive(entry)) else { return false }
        return PluginInstaller.sha256(of: data) == entry.sha256
    }

    public struct Snapshot {
        public let entries: [PluginEntry]
        public let missing: [Record]
        public let disabled: Set<String>
    }

    /// A rescan can discover manual installs, but never implies an uninstall.
    public func reconcile(disabled: Set<String>, catalogue: [PluginIndexEntry] = []) throws -> Snapshot {
        try Self.lock.withLock {
            let entries = try PluginScanner.scanChecked(directory: directory)
            var records = try read()
            var changed = false
            var present = Set<String>()
            for entry in entries {
                guard let manifest = entry.manifest else { continue }
                let module = manifest.entryModuleName ?? entry.directory.lastPathComponent
                let library = entry.directory.appendingPathComponent(module + ".dylib")
                guard manager.fileExists(atPath: library.path) else { continue }
                present.insert(manifest.id)
                if let index = records.firstIndex(where: { $0.id == manifest.id }) {
                    if records[index].version != manifest.version {
                        records[index] = Record(id: manifest.id, version: manifest.version, source: nil,
                                                enabled: records[index].enabled, folder: entry.directory.lastPathComponent)
                        changed = true
                    }
                } else {
                    records.append(Record(id: manifest.id, version: manifest.version, source: nil,
                                          enabled: !disabled.contains(manifest.id), folder: entry.directory.lastPathComponent))
                    changed = true
                }
            }
            // Adopt recovery metadata only for an exact release reviewed by the registry.
            for index in records.indices where records[index].source == nil {
                let record = records[index]
                if let source = catalogue.first(where: { $0.id == record.id && $0.version == record.version }) {
                    records[index] = Record(id: record.id, version: record.version, source: source,
                                            enabled: record.enabled, folder: record.folder)
                    changed = true
                }
            }
            if changed { try save(records) }
            let missing = records.filter { !present.contains($0.id) }
            return Snapshot(entries: entries, missing: missing, disabled: Set(records.filter { !$0.enabled }.map(\.id)))
        }
    }

    public func setEnabled(_ enabled: Bool, id: String) throws {
        try Self.lock.withLock {
            var records = try read()
            guard let index = records.firstIndex(where: { $0.id == id }) else { return }
            records[index].enabled = enabled
            try save(records)
        }
    }

    /// Stage next to the destination. Roll back the directory if the atomic receipt write fails.
    func install(_ entry: PluginIndexEntry, payload: URL, data: Data, enabled: Bool, restoring: Bool) throws -> URL {
        try Self.lock.withLock {
            var records = try read()
            let old = records.first { $0.id == entry.id }
            let destination = directory.appendingPathComponent(entry.id, isDirectory: true)
            if restoring {
                guard old?.source == entry else { throw CocoaError(.fileReadCorruptFile) }
                if manager.fileExists(atPath: destination.path) {
                    // Only repair a partial copy of this exact release. Never overwrite another install.
                    guard case .success(let manifest) = PluginManifest.load(from: destination),
                          manifest.id == entry.id, manifest.version == entry.version,
                          manifest.entryModuleName == entry.entry,
                          !manager.fileExists(atPath: destination.appendingPathComponent(entry.entry + ".dylib").path)
                    else { throw CocoaError(.fileWriteFileExists) }
                }
            }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try manager.createDirectory(at: store, withIntermediateDirectories: true)
            try data.write(to: archive(entry), options: .atomic)
            let next = directory.appendingPathComponent(".install-" + UUID().uuidString)
            var cleanup = true
            defer { if cleanup { try? manager.removeItem(at: next) } }
            try manager.copyItem(at: payload, to: next)
            let replacing = manager.fileExists(atPath: destination.path)
            if replacing {
                try swap(next, destination)
            } else {
                try manager.moveItem(at: next, to: destination)
            }
            do {
                records.removeAll { $0.id == entry.id }
                records.append(Record(id: entry.id, version: entry.version, source: entry,
                                      enabled: old?.enabled ?? enabled, folder: entry.id))
                try save(records)
            } catch {
                if replacing {
                    cleanup = false
                    try swap(next, destination)
                    cleanup = true
                } else {
                    try manager.moveItem(at: destination, to: next)
                }
                throw error
            }
            if let source = old?.source, source.sha256 != entry.sha256 { try? manager.removeItem(at: archive(source)) }
            return destination
        }
    }

    private func swap(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public func uninstall(id: String, folder: URL?) throws {
        try Self.lock.withLock {
            let records = try read()
            let removed = records.first { $0.id == id }
            let backup = directory.appendingPathComponent(".uninstall-" + UUID().uuidString)
            if let folder {
                guard folder.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
                else { throw CocoaError(.fileWriteNoPermission) }
                try manager.moveItem(at: folder, to: backup)
            }
            do {
                try save(records.filter { $0.id != id })
            } catch {
                if let folder { try? manager.moveItem(at: backup, to: folder) }
                throw error
            }
            if let source = removed?.source { try? manager.removeItem(at: archive(source)) }
            if folder != nil { try? manager.removeItem(at: backup) }
        }
    }
}
