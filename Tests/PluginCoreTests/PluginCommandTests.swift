import XCTest
@testable import PluginCore

/// Running a plugin's commands: the JSON in, the JSON out, and every refusal.
final class PluginCommandTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ridecpp-cmd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Compiles a plugin with the given descriptor and command bodies.
    private func makePlugin(name: String, descriptor: String, commandBody: String?) throws {
        let source = root.appendingPathComponent("\(name).swift")
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
        }
        let commandFunction = commandBody.map { body in
            """
            @_cdecl("ridecpp_plugin_command")
            public func runCommand(_ input: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
                \(body)
            }
            """
        } ?? ""
        let code = """
        import Foundation

        private func copyOut(_ text: String) -> UnsafePointer<CChar>? {
            let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
            _ = text.withCString { strcpy(buffer, $0) }
            return UnsafePointer(buffer)
        }

        @_cdecl("ridecpp_plugin_entry")
        public func entry() -> UnsafePointer<CChar>? {
            copyOut("\(escaped(descriptor))")
        }

        \(commandFunction)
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
        XCTAssertEqual(process.terminationStatus, 0, "fixture must compile")
    }

    private let descriptor = #"{"abi":1,"commands":[{"id":"up","title":"Upper"}]}"#

    private func invocation(_ text: String) -> PluginABI.Invocation {
        PluginABI.Invocation(commandID: "up", text: text, caret: 0,
                             selectionLength: 0, fileName: "a.cpp")
    }

    // MARK: - Parsing

    func testParsesReplace() throws {
        guard case .success(.replaceDocument(let text)) = PluginABI.parseOutcome(
            #"{"action":"replace","text":"B"}"#) else {
            return XCTFail("expected a replace outcome")
        }
        XCTAssertEqual(text, "B")
    }

    func testParsesNoChange() {
        XCTAssertEqual(PluginABI.parseOutcome(#"{"action":"none"}"#), .success(.noChange))
    }

    func testParsesMessage() {
        XCTAssertEqual(PluginABI.parseOutcome(#"{"action":"message","text":"hi"}"#),
                       .success(.message("hi")))
    }

    func testReplaceWithoutTextIsRefused() {
        guard case .failure(.missingText) = PluginABI.parseOutcome(#"{"action":"replace"}"#) else {
            return XCTFail("a replace with no text must be refused")
        }
    }

    /// An action this build does not know must not silently do nothing.
    func testUnknownActionIsRefused() {
        guard case .failure(.unknownAction(let action)) = PluginABI.parseOutcome(
            #"{"action":"teleport"}"#) else {
            return XCTFail("expected an unknown action failure")
        }
        XCTAssertEqual(action, "teleport")
    }

    func testNonJSONIsRefused() {
        guard case .failure(.notJSON) = PluginABI.parseOutcome("nope") else {
            return XCTFail("expected a parse failure")
        }
    }

    // MARK: - Round trip

    func testEncodesInvocation() throws {
        let json = PluginABI.encode(PluginABI.Invocation(commandID: "up", text: "hello",
                                                         caret: 2, selectionLength: 3,
                                                         fileName: "x.cpp"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["command"] as? String, "up")
        XCTAssertEqual(object["text"] as? String, "hello")
        XCTAssertEqual(object["caret"] as? Int, 2)
        XCTAssertEqual(object["selectionLength"] as? Int, 3)
        XCTAssertEqual(object["fileName"] as? String, "x.cpp")
    }

    // MARK: - Running

    /// A real command that reads its input and answers.
    func testRunsCommandAgainstRealDylib() throws {
        try makePlugin(name: "upper", descriptor: descriptor, commandBody: """
        guard let input = input,
              let data = String(cString: input).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else { return copyOut(#"{"action":"none"}"#) }
        let reply: [String: Any] = ["action": "replace", "text": text.uppercased()]
        let json = (try? JSONSerialization.data(withJSONObject: reply)).flatMap {
            String(data: $0, encoding: .utf8)
        } ?? "{}"
        return copyOut(json)
        """)
        let result = try XCTUnwrap(PluginLoader().load(id: "up", directory: root, entry: "upper").get())
        switch result.run(commandID: "up", invocation: invocation("hello")) {
        case .success(.replaceDocument(let text)):
            XCTAssertEqual(text, "HELLO")
        default:
            XCTFail("expected the command to uppercase its input")
        }
    }

    /// A plugin that offers commands but exports no way to run them must fail at
    /// load, not when the user picks the command.
    func testCommandsWithoutRunnerFailAtLoad() throws {
        try makePlugin(name: "norum", descriptor: descriptor, commandBody: nil)
        switch PluginLoader().load(id: "norum", directory: root, entry: "norum") {
        case .failure(.rejected(let detail)):
            XCTAssertFalse(detail.isEmpty)
        default:
            XCTFail("a plugin with commands but no runner must not load")
        }
    }

    /// A plugin with no commands needs no runner, and must still load.
    func testNoCommandsNeedsNoRunner() throws {
        try makePlugin(name: "empty", descriptor: #"{"abi":1}"#, commandBody: nil)
        XCTAssertNoThrow(try PluginLoader().load(id: "empty", directory: root, entry: "empty").get())
    }
}
