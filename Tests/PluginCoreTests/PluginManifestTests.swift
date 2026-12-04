import XCTest
@testable import PluginCore

/// Reading plugin manifests, and what happens when one is wrong.
///
/// A plugin folder that will not load still has to be describable, so most of these
/// tests are about the failure cases rather than the happy path.
final class PluginManifestTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-plugin-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes `json` as a manifest in a new folder and scans nothing.
    @discardableResult
    private func makePlugin(folder: String, json: String) throws -> URL {
        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try json.write(to: directory.appendingPathComponent(PluginManifest.manifestFileName),
                       atomically: true, encoding: .utf8)
        return directory
    }

    private func makeFolder(_ name: String) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: - Reading

    func testReadsFullManifest() throws {
        let directory = try makePlugin(folder: "fmt", json: """
        {
          "id": "com.example.format-plus",
          "name": "Format Plus",
          "version": "1.2.0",
          "author": "Example",
          "description": "Extra formatting commands.",
          "capabilities": ["command", "formatter"]
        }
        """)
        guard case .success(let manifest) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a manifest")
        }
        XCTAssertEqual(manifest.id, "com.example.format-plus")
        XCTAssertEqual(manifest.name, "Format Plus")
        XCTAssertEqual(manifest.version, "1.2.0")
        XCTAssertEqual(manifest.author, "Example")
        XCTAssertEqual(manifest.summary, "Extra formatting commands.")
        XCTAssertEqual(manifest.capabilities, [.command, .formatter])
        XCTAssertEqual(manifest.directory, directory)
    }

    /// Version and author are optional; refusing to load without them would be a
    /// surprising failure for a plugin that works.
    func testOptionalFieldsMayBeAbsent() throws {
        let directory = try makePlugin(folder: "min", json: """
        { "id": "min", "name": "Minimal" }
        """)
        guard case .success(let manifest) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a manifest")
        }
        XCTAssertEqual(manifest.version, "")
        XCTAssertEqual(manifest.author, "")
        XCTAssertTrue(manifest.capabilities.isEmpty)
    }

    /// An unknown capability is dropped, not fatal: a newer plugin may declare one
    /// this build has never heard of.
    func testUnknownCapabilityIsIgnored() throws {
        let directory = try makePlugin(folder: "future", json: """
        { "id": "future", "name": "Future", "capabilities": ["command", "telepathy"] }
        """)
        guard case .success(let manifest) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a manifest")
        }
        XCTAssertEqual(manifest.capabilities, [.command])
    }

    // MARK: - Failures

    func testMissingManifestIsReported() throws {
        let directory = try makeFolder("empty")
        guard case .failure(let failure) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure, .missingManifest)
    }

    func testBrokenJSONIsReported() throws {
        let directory = try makePlugin(folder: "broken", json: "{ this is not json")
        guard case .failure(.malformed) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a malformed failure")
        }
    }

    func testMissingNameIsReported() throws {
        let directory = try makePlugin(folder: "noname", json: """
        { "id": "no-name" }
        """)
        guard case .failure(.malformed(let detail)) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a malformed failure")
        }
        XCTAssertTrue(detail.contains("name"), "the reason should name the missing field: \(detail)")
    }

    /// A blank string is as missing as an absent key.
    func testBlankNameIsRejected() throws {
        let directory = try makePlugin(folder: "blank", json: """
        { "id": "blank", "name": "   " }
        """)
        guard case .failure(.malformed) = PluginManifest.load(from: directory) else {
            return XCTFail("expected a malformed failure")
        }
    }

    // MARK: - Identity

    /// The id keys the enabled/disabled state, so its shape is enforced.
    func testIdentifierRules() {
        XCTAssertTrue(PluginManifest.isValidIdentifier("com.example.plugin"))
        XCTAssertTrue(PluginManifest.isValidIdentifier("simple"))
        XCTAssertTrue(PluginManifest.isValidIdentifier("with-dash_and.dot1"))

        XCTAssertFalse(PluginManifest.isValidIdentifier(""), "empty")
        XCTAssertFalse(PluginManifest.isValidIdentifier("Has Space"), "space")
        XCTAssertFalse(PluginManifest.isValidIdentifier("UPPER"), "uppercase would split one plugin into two keys")
        XCTAssertFalse(PluginManifest.isValidIdentifier("with/slash"), "path separator")
        XCTAssertFalse(PluginManifest.isValidIdentifier("..."), "no letters or digits")
        XCTAssertFalse(PluginManifest.isValidIdentifier(String(repeating: "a", count: 129)), "too long")
    }

    func testInvalidIdentifierIsReported() throws {
        let directory = try makePlugin(folder: "bad", json: """
        { "id": "Not Valid", "name": "Bad" }
        """)
        guard case .failure(.invalidIdentifier(let id)) = PluginManifest.load(from: directory) else {
            return XCTFail("expected an invalid identifier failure")
        }
        XCTAssertEqual(id, "Not Valid")
    }
}
