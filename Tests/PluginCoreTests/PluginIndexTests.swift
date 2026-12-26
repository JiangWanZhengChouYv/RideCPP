import XCTest
@testable import PluginCore

/// Reading the published plugin index, and comparing versions for updates.
final class PluginIndexTests: XCTestCase {

    private func makeIndex(_ plugins: String) -> Data {
        Data("""
        { "format": 1, "plugins": [ \(plugins) ] }
        """.utf8)
    }

    private let goodEntry = """
    {
      "id": "com.example.format-plus",
      "name": "Format Plus",
      "version": "1.2.0",
      "author": "Example",
      "description": "Extra formatting styles.",
      "entry": "format-plus",
      "download": "https://github.com/example/format-plus/releases/download/v1.2.0/plugin.zip",
      "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
      "capabilities": ["command", "formatter"],
      "homepage": "https://github.com/example/format-plus"
    }
    """

    func testParsesFullEntry() throws {
        guard case .success(let entries) = PluginIndex.parse(makeIndex(goodEntry)) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.id, "com.example.format-plus")
        XCTAssertEqual(entry.name, "Format Plus")
        XCTAssertEqual(entry.version, "1.2.0")
        XCTAssertEqual(entry.author, "Example")
        XCTAssertEqual(entry.summary, "Extra formatting styles.")
        XCTAssertEqual(entry.capabilities, [.command, .formatter])
        XCTAssertEqual(entry.entry, "format-plus")
        XCTAssertEqual(entry.homepage?.host, "github.com")
    }

    func testGeneratedSummaryTakesPrecedenceOverLegacyDescription() throws {
        let item = goodEntry.replacingOccurrences(of: #""description":"#,
                                                  with: #""summary":"Current","description":"#)
        let parsed = try PluginIndex.parse(makeIndex(item)).get()
        XCTAssertEqual(parsed.first?.summary, "Current")
    }

    func testEmptyIndexIsValid() throws {
        guard case .success(let entries) = PluginIndex.parse(makeIndex("")) else {
            return XCTFail("an index with no plugins is legal")
        }
        XCTAssertTrue(entries.isEmpty)
    }

    func testNewerFormatIsRejected() {
        let data = Data(#"{ "format": 99, "plugins": [] }"#.utf8)
        guard case .failure(.unsupportedFormat(let version)) = PluginIndex.parse(data) else {
            return XCTFail("expected an unsupported format failure")
        }
        XCTAssertEqual(version, 99)
    }

    func testNotAnObjectIsRejected() {
        guard case .failure(.notAnObject) = PluginIndex.parse(Data("[]".utf8)) else {
            return XCTFail("expected a failure")
        }
    }

    /// A plain-HTTP download would let anyone on the path swap the archive, and the
    /// archive gets compiled and loaded.
    func testPlainHTTPDownloadIsRejected() {
        let insecure = goodEntry.replacingOccurrences(
            of: "https://github.com", with: "http://github.com")
        guard case .failure(.malformedEntry) = PluginIndex.parse(makeIndex(insecure)) else {
            return XCTFail("http download must be refused")
        }
    }

    /// The checksum is what ties the bytes to what CI reviewed.
    func testMissingChecksumIsRejected() {
        let noSha = goodEntry.replacingOccurrences(
            of: #""sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","#,
            with: "")
        guard case .failure(.malformedEntry) = PluginIndex.parse(makeIndex(noSha)) else {
            return XCTFail("a missing checksum must be refused")
        }
    }

    func testShortChecksumIsRejected() {
        let short = goodEntry.replacingOccurrences(
            of: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            with: "0123")
        guard case .failure(.malformedEntry) = PluginIndex.parse(makeIndex(short)) else {
            return XCTFail("a truncated checksum must be refused")
        }
    }

    func testDuplicateIdentifierIsRejected() {
        guard case .failure(.malformedEntry(let detail)) = PluginIndex.parse(
            makeIndex(goodEntry + "," + goodEntry)) else {
            return XCTFail("expected a duplicate failure")
        }
        XCTAssertTrue(detail.contains("duplicate"), detail)
    }

    func testInvalidIdentifierIsRejected() {
        let bad = goodEntry.replacingOccurrences(of: #""com.example.format-plus""#,
                                                 with: #""Not Valid""#)
        guard case .failure(.malformedEntry) = PluginIndex.parse(makeIndex(bad)) else {
            return XCTFail("expected a failure")
        }
    }

    func testEntriesAreSortedByName() throws {
        let second = """
        { "id": "aaa", "name": "Aardvark", "version": "1.0.0", "author": "X", "entry": "aardvark",
          "download": "https://example.com/a.zip", "sha256": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff" }
        """
        guard case .success(let entries) = PluginIndex.parse(makeIndex(goodEntry + "," + second)) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(entries.map(\.name), ["Aardvark", "Format Plus"])
    }

    // MARK: - Versions

    func testNewerVersionIsDetected() {
        XCTAssertTrue(PluginVersion.isNewer("1.2.1", than: "1.2.0"))
        XCTAssertTrue(PluginVersion.isNewer("1.3.0", than: "1.2.9"))
        XCTAssertTrue(PluginVersion.isNewer("2.0.0", than: "1.99.99"))
        XCTAssertTrue(PluginVersion.isNewer("1.2", than: "1.1.9"))
        XCTAssertTrue(PluginVersion.isNewer("v1.2.1", than: "1.2.0"))
    }

    func testSameOrOlderIsNotNewer() {
        XCTAssertFalse(PluginVersion.isNewer("1.2.0", than: "1.2.0"))
        XCTAssertFalse(PluginVersion.isNewer("1.2.0", than: "1.2.1"))
        XCTAssertFalse(PluginVersion.isNewer("1.2.0", than: "2.0.0"))
    }

    /// A typo in an index entry must not create an update prompt that never goes away.
    func testUnparseableVersionIsNotNewer() {
        XCTAssertFalse(PluginVersion.isNewer("latest", than: "1.0.0"))
        XCTAssertFalse(PluginVersion.isNewer("1.0.0", than: ""))
        XCTAssertFalse(PluginVersion.isNewer("", than: "1.0.0"))
    }
}
