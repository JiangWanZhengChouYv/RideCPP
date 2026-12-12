import CryptoKit
import Foundation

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

        public var sources: [Source] {
            let repo: String
            switch self {
            case .standard: repo = "RiverGPT-Coder-1.5B-GGUF"
            case .light: repo = "RiverGPT-Coder-0.5B-GGUF"
            }
            return [
                Source(name: "ModelScope",
                       url: URL(string: "https://modelscope.cn/models/MarkZhang0520/\(repo)/resolve/master/\(fileName)")!),
                Source(name: "Hugging Face",
                       url: URL(string: "https://huggingface.co/MarkZhang0520/\(repo)/resolve/main/\(fileName)")!)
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
    private var pending: [Source]
    private var downloader: UpdateDownloader?
    private var finished = false
    private var lastError: Error?

    public init(variant: Variant = .standard, sources: [Source]? = nil) {
        self.variant = variant
        self.pending = sources ?? variant.sources
    }

    public static var destinationDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RideCPP/Models", isDirectory: true)
    }

    public var destinationURL: URL {
        Self.destinationDirectory.appendingPathComponent(variant.fileName)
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
        let variant = variant
        DispatchQueue.global(qos: .utility).async {
            do {
                let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                guard size == variant.byteSize else { throw Failure.sizeMismatch }
                guard try Self.digest(of: url) == variant.sha256 else { throw Failure.checksumMismatch }
                let destination = Self.destinationDirectory.appendingPathComponent(variant.fileName)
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
