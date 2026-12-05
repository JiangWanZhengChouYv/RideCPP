import Foundation

/// Finds the plugin index published on GitHub.
///
/// Two sources, tried in order:
///
/// 1. the release tagged `plugin-index`, whose asset is the generated index;
/// 2. the file on the default branch.
///
/// The release comes first because it is the reviewed artefact: publishing the
/// index as a release asset means it was attached by CI after the plugin pull
/// request was checked. The branch file is the fallback for a repository that has
/// not published that release yet, and for a network that can reach one host but
/// not the other — which is common enough behind a proxy to be worth handling.
public final class PluginIndexLocator {

    /// The release tag whose asset holds the index.
    public static let releaseTag = "plugin-index"
    /// Asset name inside that release.
    public static let assetName = "plugins.json"

    public enum Source: Equatable, Sendable {
        case releaseAsset(String)
        case branchFile
    }

    public struct Found {
        public let data: Data
        public let source: Source
        /// URL the bytes actually came from, for the status line.
        public let origin: URL
    }

    public enum LookupFailure: Error, Equatable {
        case allSourcesFailed(String)

        public var message: String {
            switch self {
            case .allSourcesFailed(let detail):
                return PluginIndexLocatorStrings.text("pluginIndex.error.noSource", detail)
            }
        }
    }

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            // A delegate queue of nil keeps completions on a background queue, so the
            // caller's callback never depends on the main thread being free.
            self.session = URLSession(configuration: SystemProxy.sessionConfiguration(timeout: 20),
                                      delegate: nil, delegateQueue: nil)
        }
    }

    /// The release API endpoint for the index tag.
    public static func releaseAPIURL(owner: String, repository: String) -> URL {
        URL(string: "https://api.github.com/repos/\(owner)/\(repository)/releases/tags/\(releaseTag)")!
    }

    /// The raw file on the default branch.
    public static func branchFileURL(owner: String, repository: String, branch: String) -> URL {
        URL(string: "https://raw.githubusercontent.com/\(owner)/\(repository)/\(branch)/\(assetName)")!
    }

    /// Tries the release first, then the branch file.
    ///
    /// Failures are collected rather than returning the first one: when both fail the
    /// user needs to see both reasons, because "the release is missing" and "the
    /// network is blocked" call for completely different responses.
    public func find(owner: String, repository: String, branch: String = "main",
                     completion: @escaping (Result<Found, LookupFailure>) -> Void) {
        // Captured strongly: `PluginIndexLocator().find(...)` has no other reference,
        // and a weak capture would drop the fallback silently — the lookup would
        // appear to hang rather than fail.
        findInRelease(owner: owner, repository: repository) { [self] releaseResult in
            switch releaseResult {
            case .success(let found):
                completion(.success(found))
            case .failure(let releaseFailure):
                self.findOnBranch(owner: owner, repository: repository, branch: branch) { branchResult in
                    switch branchResult {
                    case .success(let found):
                        completion(.success(found))
                    case .failure(let branchFailure):
                        completion(.failure(.allSourcesFailed(
                            "\(self.describe(releaseFailure)); \(self.describe(branchFailure))")))
                    }
                }
            }
        }
    }

    // MARK: - Release

    /// Reads the asset URL from the release, then downloads it.
    private func findInRelease(owner: String, repository: String,
                               completion: @escaping (Result<Found, Error>) -> Void) {
        let endpoint = Self.releaseAPIURL(owner: owner, repository: repository)
        var request = URLRequest(url: endpoint)
        // The GitHub API rejects a request with no user agent.
        request.setValue("RideCPP", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        session.dataTask(with: request) { [self] data, response, error in
            if let error {
                return completion(.failure(LookupError("release: \(error.localizedDescription)")))
            }
            guard let http = response as? HTTPURLResponse else {
                return completion(.failure(LookupError("release: no response")))
            }
            guard http.statusCode == 200 else {
                // 404 is expected until the release is published; it is not an error
                // worth showing on its own, since the branch file may well work.
                return completion(.failure(LookupError("release: HTTP \(http.statusCode)")))
            }
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let assets = object["assets"] as? [[String: Any]],
                  let asset = assets.first(where: { ($0["name"] as? String) == Self.assetName }),
                  let link = asset["browser_download_url"] as? String,
                  let url = URL(string: link) else {
                return completion(.failure(LookupError("release: no \(Self.assetName) asset")))
            }
            self.download(url, source: .releaseAsset(Self.releaseTag), completion: completion)
        }.resume()
    }

    // MARK: - Branch file

    private func findOnBranch(owner: String, repository: String, branch: String,
                              completion: @escaping (Result<Found, Error>) -> Void) {
        let url = Self.branchFileURL(owner: owner, repository: repository, branch: branch)
        download(url, source: .branchFile, completion: completion)
    }

    private func download(_ url: URL, source: Source,
                          completion: @escaping (Result<Found, Error>) -> Void) {
        session.dataTask(with: url) { data, response, error in
            if let error {
                return completion(.failure(LookupError("\(url.lastPathComponent): \(error.localizedDescription)")))
            }
            guard let http = response as? HTTPURLResponse else {
                return completion(.failure(LookupError("\(url.lastPathComponent): no response")))
            }
            guard http.statusCode == 200, let data, !data.isEmpty else {
                return completion(.failure(LookupError("\(url.lastPathComponent): HTTP \(http.statusCode)")))
            }
            // A release asset can answer 200 with an XML error body while its CDN is
            // still catching up (BlobNotFound). Passing that on as "the index is
            // malformed" hides the real cause, so it is recognised here.
            if let head = String(data: data.prefix(64), encoding: .utf8),
               head.contains("<?xml"), let message = Self.cdnErrorMessage(in: data) {
                return completion(.failure(LookupError("\(url.lastPathComponent): \(message)")))
            }
            completion(.success(Found(data: data, source: source, origin: url)))
        }.resume()
    }

    /// The message inside a CDN error body, when the body is one.
    ///
    /// Only the `<Message>` text is taken, so the user sees "The specified blob does
    /// not exist" rather than a page of XML.
    static func cdnErrorMessage(in data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.components(separatedBy: "<Message>")
        guard parts.count > 1,
              let message = parts[1].components(separatedBy: "</Message>").first else {
            return nil
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func describe(_ error: Error) -> String {
        (error as? LookupError)?.detail ?? error.localizedDescription
    }

    /// A short reason, kept as a value so the combined message reads cleanly.
    struct LookupError: Error {
        let detail: String

        init(_ detail: String) {
            self.detail = detail
        }
    }
}

enum PluginIndexLocatorStrings {
    static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: ""),
               arguments: arguments)
    }
}
