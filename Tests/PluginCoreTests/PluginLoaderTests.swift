import XCTest
@testable import PluginCore

/// Loading real compiled plugins.
///
/// Fixtures are compiled with `swiftc` at test time rather than checked in as
/// binaries: a committed `.dylib` would be an opaque blob in the repository, and it
/// would silently stop matching the ABI if the host changed.
final class PluginLoaderTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-loader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Compiles a plugin whose entry returns `reply`.
    @discardableResult
    private func makePlugin(named name: String, returning reply: String, exporting: Bool = true) throws -> URL {
        let source = root.appendingPathComponent("\(name).swift")
        let attribute = exporting ? "@_cdecl(\"ridecpp_plugin_entry\")" : ""
        // The reply is escaped into a Swift string literal.
        let escaped = reply.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let code = """
        import Foundation

        private func copyOut(_ text: String) -> UnsafePointer<CChar>? {
            let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
            _ = text.withCString { strcpy(buffer, $0) }
            return UnsafePointer(buffer)
        }

        \(attribute)
        public func entry() -> UnsafePointer<CChar>? {
            copyOut("\(escaped)")
        }

        // Declaring commands obliges a plugin to export the runner, so the fixture
        // provides one that does nothing.
        @_cdecl("ridecpp_plugin_command")
        public func runCommand(_ input: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
            copyOut(#"{"action":"none"}"#)
        }
        """
        try code.write(to: source, atomically: true, encoding: .utf8)
        let library = root.appendingPathComponent("\(name).dylib")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swiftc", "-emit-library", "-module-name", name,
                             "-o", library.path, source.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "fixture plugin must compile")
        return library
    }

    // MARK: - Loading

    func testLoadsAWorkingPlugin() throws {
        try makePlugin(named: "good", returning: #"{"abi":1,"commands":[{"id":"go","title":"Go"}]}"#)
        switch PluginLoader().load(id: "com.test.good", directory: root, entry: "good") {
        case .success(let plugin):
            XCTAssertEqual(plugin.id, "com.test.good")
            XCTAssertEqual(plugin.descriptor.commands.map(\.id), ["go"])
        case .failure(let failure):
            XCTFail("expected the plugin to load: \(failure.message)")
        }
    }

    func testMissingLibraryIsReported() {
        switch PluginLoader().load(id: "missing", directory: root, entry: "nope") {
        case .failure(.libraryMissing(let name)):
            XCTAssertEqual(name, "nope.dylib")
        default:
            XCTFail("expected a missing library failure")
        }
    }

    /// A dylib that exists but does not export the symbol must be refused, not
    /// crash on a bad dlsym.
    func testLibraryWithoutSymbolIsRefused() throws {
        try makePlugin(named: "nosym", returning: "{}", exporting: false)
        switch PluginLoader().load(id: "nosym", directory: root, entry: "nosym") {
        case .failure(.symbolMissing):
            break
        case .failure(let other):
            XCTFail("expected symbolMissing, got \(other.message)")
        case .success:
            XCTFail("a plugin without the entry symbol must not load")
        }
    }

    /// A plugin that returns nonsense is rejected with the parse reason.
    func testBadReplyIsRefused() throws {
        try makePlugin(named: "junk", returning: "this is not json")
        switch PluginLoader().load(id: "junk", directory: root, entry: "junk") {
        case .failure(.rejected(let detail)):
            XCTAssertFalse(detail.isEmpty)
        default:
            XCTFail("a junk reply must be refused")
        }
    }

    /// A plugin declaring a future ABI is not loaded.
    func testFutureABIIsRefused() throws {
        try makePlugin(named: "future", returning: #"{"abi":99}"#)
        switch PluginLoader().load(id: "future", directory: root, entry: "future") {
        case .failure(.rejected):
            break
        default:
            XCTFail("a future ABI must be refused")
        }
    }
}
