import XCTest
@testable import PluginCore

/// Startup health checking: broken plugins get switched off, good ones stay on.
final class PluginHealthTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-health-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes a plugin folder, compiling `dylib` from a reply when given.
    @discardableResult
    private func makePlugin(id: String, name: String, reply: String?) throws -> PluginEntry {
        let directory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = """
        { "id": "\(id)", "name": "\(name)", "version": "1.0.0", "entry": "main" }
        """
        try manifest.write(to: directory.appendingPathComponent(PluginManifest.manifestFileName),
                           atomically: true, encoding: .utf8)
        if let reply {
            try compile(named: "main", returning: reply, into: directory)
        }
        // Return the scanned form so the test exercises the same path the app uses.
        return PluginScanner.scan(directory: root).first { $0.manifest?.id == id }!
    }

    private func compile(named name: String, returning reply: String, into directory: URL) throws {
        let source = directory.appendingPathComponent("\(name).swift")
        let escaped = reply.replacingOccurrences(of: "\"", with: "\\\"")
        let code = """
        import Foundation

        private func copyOut(_ text: String) -> UnsafePointer<CChar>? {
            let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
            _ = text.withCString { strcpy(buffer, $0) }
            return UnsafePointer(buffer)
        }

        @_cdecl("ridecpp_plugin_entry")
        public func entry() -> UnsafePointer<CChar>? {
            copyOut("\(escaped)")
        }

        // The fixture declares a command, so it must also export a runner.
        @_cdecl("ridecpp_plugin_command")
        public func runCommand(_ input: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
            copyOut(#"{"action":"none"}"#)
        }
        """
        try code.write(to: source, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swiftc", "-emit-library", "-module-name", name,
                             "-o", directory.appendingPathComponent("\(name).dylib").path,
                             source.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "fixture must compile")
    }

    // MARK: - Checking

    func testHealthyPluginIsKept() throws {
        let entry = try makePlugin(id: "good", name: "Good",
                                   reply: #"{"abi":1,"commands":[{"id":"x","title":"X"}]}"#)
        var disabled: [String] = []
        let outcome = PluginHealth().check(entries: [entry],
                                           isEnabled: { _ in true },
                                           setEnabled: { _, enabled in
                                               if !enabled { disabled.append("good") }
                                           })
        XCTAssertTrue(outcome.allHealthy)
        XCTAssertEqual(outcome.loaded.count, 1)
        XCTAssertEqual(outcome.loaded.first?.commands.map(\.id), ["x"])
        XCTAssertTrue(disabled.isEmpty)
    }

    /// A plugin that will not load is switched off so the next launch is clean.
    func testBrokenPluginIsDisabled() throws {
        let entry = try makePlugin(id: "broken", name: "Broken", reply: nil)
        var disabled: [String] = []
        let outcome = PluginHealth().check(entries: [entry],
                                           isEnabled: { _ in true },
                                           setEnabled: { _, enabled in
                                               if !enabled { disabled.append("broken") }
                                           })
        XCTAssertFalse(outcome.allHealthy)
        XCTAssertEqual(outcome.failed.count, 1)
        XCTAssertEqual(disabled, ["broken"], "a failing plugin must be switched off")
    }

    /// A plugin the user turned off must not be loaded at all — loading it "to
    /// check" would defeat the reason it was disabled.
    func testDisabledPluginIsNotLoaded() throws {
        let entry = try makePlugin(id: "off", name: "Off", reply: nil)
        var disabled: [String] = []
        let outcome = PluginHealth().check(entries: [entry],
                                           isEnabled: { _ in false },
                                           setEnabled: { _, enabled in
                                               if !enabled { disabled.append("off") }
                                           })
        XCTAssertTrue(outcome.loaded.isEmpty)
        XCTAssertTrue(outcome.failed.isEmpty, "a disabled plugin is not a failure")
        XCTAssertTrue(disabled.isEmpty)
    }

    /// A folder with no manifest was already reported by the scanner; health checks
    /// must not report it a second time.
    func testUnreadableFolderIsSkipped() throws {
        let directory = root.appendingPathComponent("nomanifest", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entries = PluginScanner.scan(directory: root)
        let outcome = PluginHealth().check(entries: entries,
                                           isEnabled: { _ in true },
                                           setEnabled: { _, _ in })
        XCTAssertTrue(outcome.failed.isEmpty)
    }
}
