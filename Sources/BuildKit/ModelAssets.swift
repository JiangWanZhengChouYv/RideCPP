import Foundation
import PluginCore

/// Immutable, digest-addressed files. Only the small receipt changes on promotion.
public struct ModelAssets: Sendable {
    public typealias Variant = RiverGPTModelInstaller.Variant
    public typealias Version = RiverGPTModelVersion
    public let root: URL
    let legacy: URL
    private static let lock = NSLock()

    public init(root: URL = AssetPaths.root(.applicationSupportDirectory).appendingPathComponent("Models"),
                legacy: URL = AssetPaths.root(.cachesDirectory).appendingPathComponent("Models")) {
        self.root = root
        self.legacy = legacy
    }

    func receipt(_ variant: Variant) -> URL {
        root.appendingPathComponent(variant == .standard ? "standard.json" : "light.json")
    }

    public func location(_ version: Version) -> URL {
        root.appendingPathComponent(version.sha256).appendingPathComponent(version.file)
    }

    private func validate(_ version: Version) throws {
        guard version.version > 0, version.bytes > 0, version.file.hasSuffix(".gguf"),
              !version.file.contains("/"), !version.file.contains("\0"),
              version.sha256.count == 64, version.sha256.allSatisfy({ $0.isHexDigit }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func matches(_ url: URL, _ version: Version) throws -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  values.fileSize == Int(version.bytes) else { return false }
            return try RiverGPTModelInstaller.digest(of: url) == version.sha256
        } catch CocoaError.fileReadNoSuchFile { return false }
    }

    private func read(_ variant: Variant) throws -> Version? {
        do {
            let data = try Data(contentsOf: receipt(variant))
            let version = try JSONDecoder().decode(Version.self, from: data)
            try validate(version)
            return version
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// Never remove the original. Copy on the destination volume and verify before rename.
    func stage(_ source: URL, version: Version) throws -> URL {
        try validate(version)
        let target = location(version)
        if try matches(target, version) { return target }
        guard source.standardizedFileURL != target.standardizedFileURL else {
            throw RiverGPTModelInstaller.Failure.checksumMismatch
        }
        let manager = FileManager.default
        let folder = target.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".partial-" + UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: source, to: temporary)
        guard try matches(temporary, version) else { throw RiverGPTModelInstaller.Failure.checksumMismatch }
        if rename(temporary.path, target.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return target
    }

    /// Call after Ollama accepts the new model. A failed import leaves the old receipt intact.
    public func commit(_ version: Version, for variant: Variant) throws {
        try validate(version)
        try Self.lock.withLock {
            guard FileManager.default.fileExists(atPath: location(version).path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            if let current = try read(variant), current.version > version.version {
                throw CocoaError(.fileWriteFileExists)
            }
            try JSONEncoder().encode(version).write(to: receipt(variant), options: .atomic)
        }
    }

    public func recover(_ variant: Variant, installed: Int = 0,
                        history: [Version] = []) throws -> Version? {
        let saved = try read(variant)
        if let saved, try matches(location(saved), saved) { return saved }
        var candidates = [saved].compactMap { $0 } + history + [variant.builtIn]
        if variant == .standard {
            candidates += [
                Version(version: (1...3).contains(installed) ? installed : 1, label: "Q4 (legacy)",
                        file: variant.fileName, sha256: "81447aef703b1bda2668183721cef7aa96d376f750801ea46c0b209fb0e9f7e7",
                        bytes: 986_048_544),
                Version(version: 1, label: "F16 (legacy)", file: "rivergpt-coder-1.5b-f16.gguf",
                        sha256: "2b7336a211e0c98e541b57c4a85132193ad6a888be18f288d990d45312fa9c94",
                        bytes: 3_093_669_408)
            ]
        }
        for folder in [root, legacy] {
            for candidate in candidates where candidate.version >= (saved?.version ?? 0) {
                try validate(candidate)
                let source = folder.appendingPathComponent(candidate.file)
                if try matches(source, candidate) {
                    _ = try stage(source, version: candidate)
                    try commit(candidate, for: variant)
                    return candidate
                }
            }
        }
        return nil
    }
}

extension RiverGPTModelInstaller.Variant {
    public var builtIn: RiverGPTModelVersion {
        RiverGPTModelVersion(version: builtInVersion, label: builtInLabel, file: fileName, sha256: sha256, bytes: byteSize)
    }

    public var importName: String {
        AssetPaths.isTest ? "ridecpp-test-" + ollamaName : ollamaName
    }
}
