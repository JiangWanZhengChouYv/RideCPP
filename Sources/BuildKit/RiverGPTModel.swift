import CryptoKit
import Foundation

/// One published build of a RiverGPT GGUF, read from the repository's `model.json`
/// so the app can tell a newer upload from the one it installed.
public struct RiverGPTModelVersion: Equatable, Sendable {
    /// Monotonically increasing; labels are for display only.
    public let version: Int
    public let label: String
    public let file: String
    public let sha256: String
    public let bytes: Int64
    public let notes: String?

    public init(version: Int, label: String, file: String,
                sha256: String, bytes: Int64, notes: String? = nil) {
        self.version = version
        self.label = label
        self.file = file
        self.sha256 = sha256
        self.bytes = bytes
        self.notes = notes
    }
}

/// Downloads a RiverGPT-Coder GGUF, preferring ModelScope and falling back to
/// Hugging Face.
///
/// The file lives in Caches rather than Application Support because Ollama's
/// Modelfile `FROM` line is easier to keep valid without quoting a path that
/// contains spaces.
public final class RiverGPTModelInstaller {

    public struct Source: Sendable {
        public let name: String
        public let url: URL

        public init(name: String, url: URL) {
            self.name = name
            self.url = url
        }
    }

    public enum Variant: Sendable, Equatable {
        case standard
        case light

        public var ollamaName: String {
            switch self {
            case .standard: return "rivergpt-coder:1.5b"
            case .light: return "rivergpt-coder:0.5b"
            }
        }

        public var fileName: String {
            switch self {
            case .standard: return "rivergpt-coder-1.5b-Q4_K_M.gguf"
            case .light: return "rivergpt-coder-0.5b-Q4_K_M.gguf"
            }
        }

        public var sha256: String {
            switch self {
            case .standard: return "81447aef703b1bda2668183721cef7aa96d376f750801ea46c0b209fb0e9f7e7"
            case .light: return "cde335dd8033728a962dceb97c2573e3c02b849ef63713a5dc10c6b4d16772d4"
            }
        }

        public var byteSize: Int64 {
            switch self {
            case .standard: return 986_048_544
            case .light: return 397_808_064
            }
        }

        /// Repository this variant's GGUF and `model.json` live in.
        public var repository: String {
            switch self {
            case .standard: return "RiverGPT-Coder-1.5B-GGUF"
            case .light: return "RiverGPT-Coder-0.5B-GGUF"
            }
        }

        public var sources: [Source] {
            [
                Source(name: "ModelScope",
                       url: URL(string: "https://modelscope.cn/models/MarkZhang0520/\(repository)/resolve/master/\(fileName)")!),
                Source(name: "Hugging Face",
                       url: URL(string: "https://huggingface.co/MarkZhang0520/\(repository)/resolve/main/\(fileName)")!)
            ]
        }

        /// The build shipped in this app. A repository `model.json` may advertise a
        /// newer one; without a manifest this is what the install button uses.
        public var builtInVersion: Int { 4 }
        public var builtInLabel: String { "v4" }

        /// Where the version manifest is published, in the same preference order.
        public var manifestSources: [Source] {
            [
                Source(name: "ModelScope",
                       url: URL(string: "https://modelscope.cn/models/MarkZhang0520/\(repository)/resolve/master/model.json")!),
                Source(name: "Hugging Face",
                       url: URL(string: "https://huggingface.co/MarkZhang0520/\(repository)/resolve/main/model.json")!)
            ]
        }
    }

    public static var ollamaName: String { Variant.standard.ollamaName }
    public static var fileName: String { Variant.standard.fileName }
    public static var sha256: String { Variant.standard.sha256 }
    public static var byteSize: Int64 { Variant.standard.byteSize }
    public static var sources: [Source] { Variant.standard.sources }

    public enum Failure: LocalizedError {
        case allSourcesFailed(String)
        case checksumMismatch
        case sizeMismatch
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .allSourcesFailed(let detail):
                return detail.isEmpty ? "Could not download RiverGPT-Coder." : detail
            case .checksumMismatch:
                return "The downloaded RiverGPT-Coder file is corrupt."
            case .sizeMismatch:
                return "The downloaded RiverGPT-Coder file has an unexpected size."
            case .cancelled:
                return "The RiverGPT-Coder download was cancelled."
            }
        }
    }

    /// The source name while downloading, or nil while checking an existing file.
    public var onProgress: ((Double, String?) -> Void)?
    public var onCompletion: ((Result<URL, Error>) -> Void)?

    public let variant: Variant
    /// A manifest version to install instead of the built-in one.
    public let version: RiverGPTModelVersion?
    private var pending: [Source]
    private var downloader: UpdateDownloader?
    private var finished = false
    private var lastError: Error?

    public init(variant: Variant = .standard, sources: [Source]? = nil,
                version: RiverGPTModelVersion? = nil) {
        self.variant = variant
        self.version = version
        self.pending = sources
            ?? version.map { remote in
                variant.sources.map { source in
                    Source(name: source.name,
                           url: source.url.deletingLastPathComponent()
                               .appendingPathComponent(remote.file))
                }
            }
            ?? variant.sources
    }

    /// File, digest and size of whatever is being installed.
    public var fileName: String { version?.file ?? variant.fileName }
    public var sha256: String { version?.sha256 ?? variant.sha256 }
    public var byteSize: Int64 { version?.bytes ?? variant.byteSize }

    public static var destinationDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RideCPP/Models", isDirectory: true)
    }

    public var destinationURL: URL {
        Self.destinationDirectory.appendingPathComponent(fileName)
    }

    // MARK: - Version manifest

    /// Reads the repository's `model.json`, trying ModelScope first. nil means the
    /// check failed; callers fall back to the built-in version.
    public static func fetchVersion(variant: Variant = .standard,
                                    completion: @escaping (RiverGPTModelVersion?) -> Void) {
        var sources = variant.manifestSources
        func next() {
            guard !sources.isEmpty else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let source = sources.removeFirst()
            var request = URLRequest(url: source.url)
            request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            URLSession.shared.dataTask(with: request) { data, _, _ in
                if let data, let version = parseVersion(data) {
                    DispatchQueue.main.async { completion(version) }
                } else {
                    next()
                }
            }.resume()
        }
        next()
    }

    /// Reads `{version, label, file, sha256, bytes, notes}`.
    static func parseVersion(_ data: Data) -> RiverGPTModelVersion? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = root["version"] as? Int, number > 0,
              let file = root["file"] as? String, file.hasSuffix(".gguf"),
              let sha = root["sha256"] as? String,
              sha.count == 64, sha.allSatisfy({ $0.isHexDigit }),
              let bytes = root["bytes"] as? Int, bytes > 0 else {
            return nil
        }
        let rawLabel = (root["label"] as? String)?.trimmingCharacters(in: .whitespaces)
        let label = (rawLabel?.isEmpty == false) ? rawLabel! : "v\(number)"
        return RiverGPTModelVersion(version: number, label: label, file: file,
                                    sha256: sha.lowercased(), bytes: Int64(bytes),
                                    notes: root["notes"] as? String)
    }

    public func start() {
        if let existing = existingFile() {
            onProgress?(1, nil)
            verify(existing) { [weak self] result in
                guard let self, !self.finished else { return }
                switch result {
                case .success:
                    self.finish(.success(existing))
                case .failure:
                    try? FileManager.default.removeItem(at: existing)
                    self.attemptNext()
                }
            }
            return
        }
        attemptNext()
    }

    public func cancel() {
        downloader?.cancel()
        finish(.failure(Failure.cancelled))
    }

    private func existingFile() -> URL? {
        let url = destinationURL
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func attemptNext() {
        guard !finished else { return }
        guard !pending.isEmpty else {
            finish(.failure(Failure.allSourcesFailed(lastError?.localizedDescription ?? "")))
            return
        }
        let source = pending.removeFirst()
        let downloader = UpdateDownloader()
        self.downloader = downloader
        onProgress?(0, source.name)
        downloader.onProgress = { [weak self] fraction, _, _ in
            self?.onProgress?(fraction >= 0 ? fraction : 0, source.name)
        }
        downloader.onCompletion = { [weak self] result in
            guard let self, !self.finished else { return }
            switch result {
            case .success(let temporary):
                self.verify(temporary) { [weak self] verified in
                    guard let self, !self.finished else { return }
                    switch verified {
                    case .success(let url):
                        self.finish(.success(url))
                    case .failure(let error):
                        self.lastError = error
                        try? FileManager.default.removeItem(at: temporary)
                        self.attemptNext()
                    }
                }
            case .failure(let error):
                self.lastError = error
                self.attemptNext()
            }
        }
        downloader.start(from: source.url)
    }

    private func verify(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let expectedSize = byteSize
        let expectedDigest = sha256
        let destinationName = fileName
        DispatchQueue.global(qos: .utility).async {
            do {
                let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                guard size == expectedSize else { throw Failure.sizeMismatch }
                guard try Self.digest(of: url) == expectedDigest else { throw Failure.checksumMismatch }
                let destination = Self.destinationDirectory.appendingPathComponent(destinationName)
                // The already-downloaded file is both source and destination;
                // removing the destination here would delete the file we just
                // verified.
                if url.standardizedFileURL == destination.standardizedFileURL {
                    DispatchQueue.main.async { completion(.success(destination)) }
                    return
                }
                try FileManager.default.createDirectory(at: Self.destinationDirectory,
                                                        withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                do {
                    try FileManager.default.moveItem(at: url, to: destination)
                } catch {
                    try FileManager.default.copyItem(at: url, to: destination)
                    try? FileManager.default.removeItem(at: url)
                }
                DispatchQueue.main.async { completion(.success(destination)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private static func digest(of url: URL) throws -> String {
        var hasher = SHA256()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        downloader = nil
        DispatchQueue.main.async { [weak self] in
            self?.onCompletion?(result)
        }
    }
}
