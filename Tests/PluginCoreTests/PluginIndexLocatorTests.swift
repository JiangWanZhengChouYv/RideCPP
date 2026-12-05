import XCTest
@testable import PluginCore

/// Finding the index: release asset first, branch file second.
///
/// The network is stubbed with a protocol handler, so the tests assert the exact
/// fallback behaviour without depending on GitHub being reachable or on what is
/// published today.
final class PluginIndexLocatorTests: XCTestCase {

    /// Serves canned responses per URL.
    private final class Stub: URLProtocol {
        /// Path fragment → (status, body).
        nonisolated(unsafe) static var responses: [(String, Int, Data)] = []
        nonisolated(unsafe) static var requested: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let url = request.url?.absoluteString ?? ""
            Self.requested.append(url)
            guard let match = Self.responses.first(where: { url.contains($0.0) }) else {
                let error = NSError(domain: "stub", code: -1)
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: match.1,
                                           httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: match.2)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func makeLocator() -> PluginIndexLocator {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return PluginIndexLocator(session: URLSession(configuration: configuration))
    }

    /// Waits for the callback.
    ///
    /// A semaphore rather than `wait(for:timeout:)`: the latter blocks the main
    /// thread, which strands a completion delivered on the main queue, and every
    /// lookup then times out even though the stub answered.
    private func awaitSemaphore(_ semaphore: DispatchSemaphore) {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if semaphore.wait(timeout: .now() + 0.02) == .success { return }
        }
        XCTFail("the lookup never completed")
    }

    override func tearDown() {
        Stub.responses = []
        Stub.requested = []
        super.tearDown()
    }

    private let index = Data(#"{"format":1,"plugins":[]}"#.utf8)

    private func releasePayload(assetURL: String) -> Data {
        Data("""
        { "assets": [ { "name": "plugins.json", "browser_download_url": "\(assetURL)" } ] }
        """.utf8)
    }

    // MARK: - Sources

    func testPrefersTheReleaseAsset() {
        let asset = "https://example.com/asset/plugins.json"
        Stub.responses = [
            ("api.github.com", 200, releasePayload(assetURL: asset)),
            ("example.com/asset", 200, index),
            ("raw.githubusercontent.com", 200, index)
        ]
        let done = DispatchSemaphore(value: 0)
        makeLocator().find(owner: "o", repository: "r") { result in
            if case .success(let found) = result {
                XCTAssertEqual(found.source, .releaseAsset("plugin-index"))
                XCTAssertEqual(found.data, self.index)
            } else {
                XCTFail("expected the release asset to be used")
            }
            done.signal()
        }
        awaitSemaphore(done)
        XCTAssertFalse(Stub.requested.contains { $0.contains("raw.githubusercontent.com") },
                       "the branch file must not be fetched when the release worked")
    }

    /// A 404 from the API is the normal state before the release exists.
    func testFallsBackToTheBranchFile() {
        Stub.responses = [
            ("api.github.com", 404, Data()),
            ("raw.githubusercontent.com", 200, index)
        ]
        let done = DispatchSemaphore(value: 0)
        makeLocator().find(owner: "o", repository: "r") { result in
            if case .success(let found) = result {
                XCTAssertEqual(found.source, .branchFile)
            } else {
                XCTFail("the branch file should have been used")
            }
            done.signal()
        }
        awaitSemaphore(done)
    }

    /// A release that exists but carries no index asset is also a fallback case.
    func testReleaseWithoutAssetFallsBack() {
        Stub.responses = [
            ("api.github.com", 200, Data(#"{ "assets": [] }"#.utf8)),
            ("raw.githubusercontent.com", 200, index)
        ]
        let done = DispatchSemaphore(value: 0)
        makeLocator().find(owner: "o", repository: "r") { result in
            if case .success(let found) = result {
                XCTAssertEqual(found.source, .branchFile)
            } else {
                XCTFail("the branch file should have been used")
            }
            done.signal()
        }
        awaitSemaphore(done)
    }

    /// When both fail the message names both reasons: "no release" and "network
    /// blocked" call for completely different responses from the user.
    func testBothFailingReportsEveryReason() {
        Stub.responses = [
            ("api.github.com", 404, Data()),
            ("raw.githubusercontent.com", 500, Data())
        ]
        let done = DispatchSemaphore(value: 0)
        makeLocator().find(owner: "o", repository: "r") { result in
            guard case .failure(.allSourcesFailed(let detail)) = result else {
                return XCTFail("expected both-reasons failure")
            }
            // The reasons are checked on the interpolated detail rather than the
            // formatted message: these tests run without an app bundle, so the
            // localized string resolves to its key.
            XCTAssertTrue(detail.contains("404"), detail)
            XCTAssertTrue(detail.contains("500"), detail)
            done.signal()
        }
        awaitSemaphore(done)
    }

    /// A release asset can answer 200 with an XML error while its CDN catches up.
    /// Passing that through would report "the index is malformed", which is both
    /// wrong and unactionable.
    func testCDNErrorBodyIsReportedAsSuch() {
        let body = Data("""
        \u{FEFF}<?xml version="1.0" encoding="utf-8"?><Error><Code>BlobNotFound</Code>\
        <Message>The specified blob does not exist.</Message></Error>
        """.utf8)
        let message = PluginIndexLocator.cdnErrorMessage(in: body)
        XCTAssertEqual(message, "The specified blob does not exist.")
    }

    func testOrdinaryJSONIsNotMistakenForAnError() {
        XCTAssertNil(PluginIndexLocator.cdnErrorMessage(in: index))
    }

    // MARK: - URLs

    func testEndpointsAreBuiltFromTheRepository() {
        let api = PluginIndexLocator.releaseAPIURL(owner: "JiangWanZhengChouYv", repository: "RideCPP")
        XCTAssertEqual(api.absoluteString,
                       "https://api.github.com/repos/JiangWanZhengChouYv/RideCPP/releases/tags/plugin-index")
        let raw = PluginIndexLocator.branchFileURL(owner: "a", repository: "b", branch: "main")
        XCTAssertEqual(raw.absoluteString, "https://raw.githubusercontent.com/a/b/main/plugins.json")
    }
}
