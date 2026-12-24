import XCTest
@testable import PluginCore

/// Installing: the checksum gate, and what a bad archive does.
///
/// The network path is exercised through a local file URL backed by a stub server,
/// so the tests never depend on what is published.
final class PluginInstallerTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Builds a zip containing `<entry>.dylib` inside a folder, like a real plugin.
    private func makePluginArchive(entry: String) throws -> Data {
        let build = root.appendingPathComponent("build-\(UUID().uuidString)", isDirectory: true)
        let inner = build.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("not a real dylib".utf8).write(to: inner.appendingPathComponent("\(entry).dylib"))
        try Data("{}".utf8).write(to: inner.appendingPathComponent("plugin.json"))

        let zip = root.appendingPathComponent("archive-\(UUID().uuidString).zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", inner.path, zip.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "fixture zip must be created")
        return try Data(contentsOf: zip)
    }

    // MARK: - Checksums

    func testSHA256MatchesSystemTool() throws {
        let data = Data("hello".utf8)
        XCTAssertEqual(PluginInstaller.sha256(of: data),
                       "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }

    // MARK: - Archive layout

    func testPluginRootAcceptsNestedFolder() throws {
        let outer = root.appendingPathComponent("nested", isDirectory: true)
        let inner = outer.appendingPathComponent("plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let resolved = try PluginInstaller.pluginRoot(in: outer, fileManager: .default)
        XCTAssertEqual(resolved?.lastPathComponent, "plugin")
    }

    func testPluginRootAcceptsFlatLayout() throws {
        let flat = root.appendingPathComponent("flat", isDirectory: true)
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        try Data().write(to: flat.appendingPathComponent("a.dylib"))
        try Data().write(to: flat.appendingPathComponent("plugin.json"))
        let resolved = try PluginInstaller.pluginRoot(in: flat, fileManager: .default)
        XCTAssertEqual(resolved, flat, "several files at top level is fine")
    }

    func testPluginRootRejectsEmptyArchive() throws {
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertNil(try PluginInstaller.pluginRoot(in: empty, fileManager: .default))
    }

    // MARK: - Installed manifest

    /// The manifest is written from the index, not taken from the archive: the index
    /// is the reviewed description, and the archive must not be able to relabel itself.
    func testInstalledManifestComesFromTheIndex() throws {
        let entry = PluginIndexEntry(
            id: "com.example.thing", name: "Thing", version: "1.4.2", author: "Example",
            summary: "Does a thing.", entry: "thing",
            downloadURL: URL(string: "https://example.com/thing.zip")!,
            sha256: String(repeating: "b", count: 64),
            capabilities: [.command], homepage: URL(string: "https://example.com"))
        let directory = root.appendingPathComponent("com.example.thing", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PluginInstaller.writeInstalledManifest(entry, into: directory)

        guard case .success(let manifest) = PluginManifest.load(from: directory) else {
            return XCTFail("the written manifest must be readable")
        }
        XCTAssertEqual(manifest.id, "com.example.thing")
        XCTAssertEqual(manifest.version, "1.4.2")
        XCTAssertEqual(manifest.capabilities, [.command])
        // The module name, not the archive's file name. Deriving it from
        // `thing.zip` produced `thing.zip.dylib`, which never exists, and no test
        // checked this field — so an installed plugin failed to load with a message
        // about a file nobody had asked for.
        XCTAssertEqual(manifest.entryModuleName, "thing")
    }

    /// The manifest's entry must name a file that the installer actually placed.
    func testInstalledEntryMatchesTheLibraryOnDisk() throws {
        let entry = PluginIndexEntry(
            id: "com.example.match", name: "Match", version: "1.0.0", author: "Example",
            summary: "", entry: "library",
            downloadURL: URL(string: "https://example.com/archive-with-different-name.zip")!,
            sha256: String(repeating: "c", count: 64),
            capabilities: [], homepage: nil)
        let directory = root.appendingPathComponent("com.example.match", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The library the installer would have unpacked.
        try Data("library".utf8).write(to: directory.appendingPathComponent("library.dylib"))
        try PluginInstaller.writeInstalledManifest(entry, into: directory)

        guard case .success(let manifest) = PluginManifest.load(from: directory),
              let module = manifest.entryModuleName else {
            return XCTFail("the written manifest must name an entry module")
        }
        let expected = directory.appendingPathComponent("\(module).dylib")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path),
                      "\(module).dylib must be the file that was installed")
        XCTAssertEqual(module, "library", "the archive name must not leak into the entry")
    }

    func testInventorySurvivesCleanupAndRestoresDisabledPlugin() throws {
        let directory = root.appendingPathComponent("Plugins")
        let inventory = PluginInventory(directory: directory)
        let data = try makePluginArchive(entry: "example")
        let entry = PluginIndexEntry(id: "com.example.test", name: "Example", version: "1.0", author: "test",
                                     summary: "", entry: "example", downloadURL: URL(string: "https://example.invalid/x")!,
                                     sha256: PluginInstaller.sha256(of: data), capabilities: [.command], homepage: nil)
        let payload = root.appendingPathComponent("payload")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data("lib".utf8).write(to: payload.appendingPathComponent("example.dylib"))
        try PluginInstaller.writeInstalledManifest(entry, into: payload)
        let installed = try inventory.install(entry, payload: payload, data: data, enabled: true, restoring: false)
        try inventory.setEnabled(false, id: entry.id)
        _ = try inventory.install(entry, payload: payload, data: data, enabled: true, restoring: false)
        XCTAssertTrue(try inventory.reconcile(disabled: []).disabled.contains(entry.id))
        try FileManager.default.removeItem(at: directory)
        let missing = try inventory.reconcile(disabled: []).missing
        XCTAssertEqual(missing.first?.source, entry)
        XCTAssertTrue(inventory.hasBackup(entry))
        let restored = expectation(description: "offline recovery")
        PluginInstaller().install(entry, into: directory, restoring: true, progress: { _ in }, completion: { result in
            if case .failure(let error) = result { XCTFail(error.message) }
            restored.fulfill()
        })
        wait(for: [restored], timeout: 5)
        XCTAssertTrue(try inventory.reconcile(disabled: []).missing.isEmpty)
        XCTAssertTrue(try inventory.reconcile(disabled: []).disabled.contains(entry.id))
        try inventory.uninstall(id: entry.id, folder: installed)
        XCTAssertFalse(inventory.hasBackup(entry))
        XCTAssertTrue(try inventory.reconcile(disabled: []).missing.isEmpty)
    }

    func testDirectoryFailureIsNotAnEmptyScan() throws {
        let file = root.appendingPathComponent("not-directory")
        try Data().write(to: file)
        XCTAssertThrowsError(try PluginScanner.scanChecked(directory: file))
        XCTAssertNotNil(PluginScanner.scan(directory: file).first?.failure)
        XCTAssertNotEqual(PluginScanner.defaultDirectory(appName: "RideCPP"),
                          PluginScanner.defaultDirectory(appName: "RideCpp-Test"))
    }

    func testLegacyInstallRebuildsReceiptAndRejectsCorruptArchive() throws {
        let directory = root.appendingPathComponent("Plugins")
        let inventory = PluginInventory(directory: directory)
        let entry = PluginIndexEntry(id: "com.example.old", name: "Old", version: "1.0", author: "test",
                                     summary: "", entry: "example", downloadURL: URL(string: "https://example.invalid/x")!,
                                     sha256: String(repeating: "a", count: 64), capabilities: [.command], homepage: nil)
        let folder = directory.appendingPathComponent(entry.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PluginInstaller.writeInstalledManifest(entry, into: folder)
        try Data("library".utf8).write(to: folder.appendingPathComponent("example.dylib"))
        XCTAssertTrue(try inventory.reconcile(disabled: [entry.id]).disabled.contains(entry.id))
        try Data("{".utf8).write(to: folder.appendingPathComponent("plugin.json"))
        let broken = try inventory.reconcile(disabled: [])
        XCTAssertNotNil(broken.entries.first?.failure)
        XCTAssertNil(broken.missing.first?.source)
        let snapshot = try inventory.reconcile(disabled: [], catalogue: [entry])
        XCTAssertEqual(snapshot.missing.first?.source, entry)
        try Data("corrupt".utf8).write(to: inventory.archive(entry))
        XCTAssertFalse(inventory.hasBackup(entry))
        XCTAssertTrue(snapshot.disabled.contains(entry.id))
    }
}
