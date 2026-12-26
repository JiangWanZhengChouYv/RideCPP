import XCTest
@testable import PluginCore

/// The generated index must be readable by the app that consumes it.
///
/// CI validates `plugins/**` with a Python script and the app parses the generated
/// `plugins.json` with Swift. Nothing compared the two, and they disagreed: the
/// generator emitted `downloadURL` while the parser read `download`, so every
/// published index failed to load in the app while CI stayed green.
///
/// This test runs the generator and parses its output, which is the only way to
/// catch a drift that lives between two languages.
final class PluginIndexFormatTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-index-format-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The repository root, however deep the test bundle sits in build products.
    private var repositoryRoot: URL? {
        var candidate = URL(fileURLWithPath: #filePath)
        while candidate.path != "/" {
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("project.yml").path) {
                return candidate
            }
            candidate.deleteLastPathComponent()
        }
        return nil
    }

    /// Whether the generator can run here (needs python3 and the scripts).
    private func runGenerator(arguments: [String], in directory: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.currentDirectoryURL = directory
        process.arguments = [directory.appendingPathComponent("scripts/build-plugin-index.py").path] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Copies the generator and a fixture plugin into a scratch tree.
    private func stageFixture() throws -> URL {
        let checkout = ProcessInfo.processInfo.environment["RIDECPP_PLUGINS_ROOT"]
        guard let source = checkout.map({ URL(fileURLWithPath: $0) }) ?? repositoryRoot else {
            throw XCTSkip("repository root not found from \(#filePath)")
        }
        // The generator moved to the RideCPP-Plugins repository with the registry, so
        // this repository alone cannot run the cross-language check. The check is still
        // the only thing that catches the generator and the parser disagreeing about a
        // field name. Set RIDECPP_PLUGINS_ROOT to the trusted registry checkout.
        guard FileManager.default.fileExists(
            atPath: source.appendingPathComponent("scripts/build-plugin-index.py").path) else {
            throw XCTSkip("the index generator lives in the RideCPP-Plugins repository")
        }
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.appendingPathComponent("scripts/build-plugin-index.py"),
                                         to: scripts.appendingPathComponent("build-plugin-index.py"))
        let plugin = root.appendingPathComponent("plugins/com.test.format", isDirectory: true)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try """
        {
          "id": "com.test.format",
          "name": "Format Test",
          "version": "1.2.3",
          "author": "Tester",
          "description": "Fixture.",
          "entry": "format",
          "download": {
            "url": "https://example.com/format.zip",
            "sha256": "\(String(repeating: "a", count: 64))"
          },
          "capabilities": ["command"]
        }
        """.write(to: plugin.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        return root
    }

    /// The generator's output must parse with the app's own parser.
    func testGeneratedIndexParsesWithTheAppParser() throws {
        let tree = try stageFixture()
        let result = try runGenerator(arguments: ["--write"], in: tree)
        XCTAssertEqual(result.status, 0, "generator failed: \(result.output)")

        let data = try Data(contentsOf: tree.appendingPathComponent("plugins.json"))
        switch PluginIndex.parse(data) {
        case .success(let entries):
            let entry = try XCTUnwrap(entries.first)
            XCTAssertEqual(entry.id, "com.test.format")
            XCTAssertEqual(entry.version, "1.2.3")
            XCTAssertEqual(entry.entry, "format")
            XCTAssertEqual(entry.summary, "Fixture.")
            // The field that broke: the download URL has to survive the round trip.
            XCTAssertEqual(entry.downloadURL.absoluteString, "https://example.com/format.zip")
            XCTAssertEqual(entry.sha256, String(repeating: "a", count: 64))
            XCTAssertEqual(entry.capabilities, [.command])
        case .failure(let failure):
            XCTFail("the app cannot parse what the generator produced: \(failure.message)")
        }
    }

    /// Every field the parser requires must be present in the generated file.
    ///
    /// Stated as an explicit list so a future rename fails here with a clear message
    /// instead of silently producing an unreadable index again.
    func testGeneratedFieldsMatchWhatTheParserReads() throws {
        let tree = try stageFixture()
        XCTAssertEqual(try runGenerator(arguments: ["--write"], in: tree).status, 0)
        let data = try Data(contentsOf: tree.appendingPathComponent("plugins.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let plugins = try XCTUnwrap(root["plugins"] as? [[String: Any]])
        let entry = try XCTUnwrap(plugins.first)

        for field in ["id", "name", "version", "author", "entry", "download", "sha256"] {
            XCTAssertNotNil(entry[field], "the parser needs `\(field)`")
        }
        // The old, wrong spelling must be gone: keeping both would hide the bug.
        XCTAssertNil(entry["downloadURL"], "the parser reads `download`, not `downloadURL`")
    }
}
