import XCTest
@testable import PluginCore

/// Scanning the plugins folder: what appears in the list, and in what order.
final class PluginScannerTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makePlugin(folder: String, id: String, name: String) throws {
        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = """
        { "id": "\(id)", "name": "\(name)" }
        """
        try json.write(to: directory.appendingPathComponent(PluginManifest.manifestFileName),
                       atomically: true, encoding: .utf8)
    }

    /// No folder means nothing installed, which is not an error.
    func testMissingDirectoryScansToEmpty() {
        let absent = root.appendingPathComponent("not-there", isDirectory: true)
        XCTAssertTrue(PluginScanner.scan(directory: absent).isEmpty)
    }

    func testFindsEveryLoadedPlugin() throws {
        try makePlugin(folder: "a", id: "one", name: "Alpha")
        try makePlugin(folder: "b", id: "two", name: "Beta")
        let entries = PluginScanner.scan(directory: root)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map(\.title), ["Alpha", "Beta"])
        XCTAssertTrue(entries.allSatisfy(\.isLoaded))
    }

    /// A folder without a manifest must still be listed, with the reason.
    func testBrokenFolderIsListedWithReason() throws {
        let broken = root.appendingPathComponent("broken", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let entries = PluginScanner.scan(directory: root)
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].isLoaded)
        XCTAssertEqual(entries[0].failure, .missingManifest)
        XCTAssertEqual(entries[0].title, "broken", "falls back to the folder name")
    }

    /// Two folders claiming one id would make the toggle ambiguous.
    func testDuplicateIdentifierKeepsFirstAndReportsSecond() throws {
        try makePlugin(folder: "first", id: "same.id", name: "First")
        try makePlugin(folder: "second", id: "same.id", name: "Second")
        let entries = PluginScanner.scan(directory: root)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.filter(\.isLoaded).count, 1, "only one may own the id")
        XCTAssertEqual(entries.filter { !$0.isLoaded }.count, 1)
    }

    /// A failed folder still needs a stable key so its row keeps its identity.
    func testFailedEntryHasStableIdentifier() throws {
        let broken = root.appendingPathComponent("nameless", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let entries = PluginScanner.scan(directory: root)
        XCTAssertEqual(entries.first?.identifier, "folder:nameless")
    }

    func testPlainFilesAreIgnored() throws {
        try "not a plugin".write(to: root.appendingPathComponent("readme.txt"),
                                 atomically: true, encoding: .utf8)
        XCTAssertTrue(PluginScanner.scan(directory: root).isEmpty)
    }

    func testEnsureDirectoryCreatesIt() {
        let target = root.appendingPathComponent("Plugins", isDirectory: true)
        XCTAssertTrue(PluginScanner.ensureDirectory(target))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        // Idempotent: opening the page twice must not fail.
        XCTAssertTrue(PluginScanner.ensureDirectory(target))
    }
}
