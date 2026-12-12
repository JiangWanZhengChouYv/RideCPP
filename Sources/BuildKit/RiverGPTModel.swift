import CryptoKit
import Foundation

/// Downloads the RiverGPT-Coder GGUF, preferring ModelScope and falling back to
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

    public static let ollamaName = "rivergpt-coder:1.5b"
    public static let fileName = "rivergpt-coder-1.5b-Q4_K_M.gguf"
    public static let sha256 = "81447aef703b1bda2668183721cef7aa96d376f750801ea46c0b209fb0e9f7e7"
    public static let byteSize: Int64 = 986_048_544

    /// ModelScope first (fast for users in China); Hugging Face is the fallback.
    public static let sources: [Source] = [
        Source(name: "ModelScope",
               url: URL(string: "https://modelscope.cn/models/MarkZhang0520/RiverGPT-Coder-1.5B-GGUF/resolve/master/\(fileName)")!),
        Source(name: "Hugging Face",
               url: URL(string: "https://huggingface.co/MarkZhang0520/RiverGPT-Coder-1.5B-GGUF/resolve/main/\(fileName)")!)
    ]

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

    private var pending: [Source]
    private var downloader: UpdateDownloader?
    private var finished = false
    private var lastError: Error?

    public init(sources: [Source] = RiverGPTModelInstaller.sources) {
        self.pending = sources
    }

    public static var destinationDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RideCPP/Models", isDirectory: true)
    }

    public static var destinationURL: URL {
        destinationDirectory.appendingPathComponent(fileName)
    }

    public func start() {
        if let existing = Self.existingFile() {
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

    private static func existingFile() -> URL? {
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
        DispatchQueue.global(qos: .utility).async {
            do {
                let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                guard size == Self.byteSize else { throw Failure.sizeMismatch }
                guard try Self.digest(of: url) == Self.sha256 else { throw Failure.checksumMismatch }
                let destination = Self.destinationURL
                // The already-downloaded file is both source and destination;
                // removing the destination here would delete the file we just
                // verified.
                if url.standardizedFileURL == destination.standardizedFileURL {
                    DispatchQueue.main.async { completion(.success(destination)) }
                    return
                }
                let directory = Self.destinationDirectory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
