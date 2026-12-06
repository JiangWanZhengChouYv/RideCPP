import XCTest
@testable import PluginCore

/// The plugin ABI: what a plugin may say, and what the host refuses.
final class PluginABITests: XCTestCase {

    func testReadsCommands() throws {
        let reply = """
        {
          "abi": 1,
          "commands": [
            { "id": "format", "title": "Format Selection", "shortcut": "cmd+shift+f" },
            { "id": "count", "title": "Count Words" }
          ]
        }
        """
        guard case .success(let descriptor) = PluginABI.parse(reply) else {
            return XCTFail("expected a descriptor")
        }
        XCTAssertEqual(descriptor.versions.entry, 1)
        XCTAssertEqual(descriptor.commands.count, 2)
        XCTAssertEqual(descriptor.commands[0].shortcut, "cmd+shift+f")
        XCTAssertNil(descriptor.commands[1].shortcut, "absent shortcut stays nil")
    }

    /// A plugin may contribute no commands — a theme plugin has none — so a missing
    /// list is empty, not an error.
    func testMissingCommandListIsEmpty() throws {
        guard case .success(let descriptor) = PluginABI.parse(#"{ "abi": 1 }"#) else {
            return XCTFail("expected a descriptor")
        }
        XCTAssertTrue(descriptor.commands.isEmpty)
    }

    func testNonJSONIsRejected() {
        guard case .failure(.notJSON) = PluginABI.parse("not json at all") else {
            return XCTFail("expected a parse failure")
        }
    }

    func testMissingVersionIsRejected() {
        guard case .failure(.missingVersion) = PluginABI.parse(#"{ "commands": [] }"#) else {
            return XCTFail("expected a version failure")
        }
    }

    /// One version per interface: declaring a future UI interface does not stop the
    /// commands from working, and the report names only what is unsupported.
    func testPerInterfaceVersions() throws {
        let reply = #"{ "abi": { "entry": 1, "command": 1 }, "commands": [ { "id": "a", "title": "A" } ] }"#
        guard case .success(let descriptor) = PluginABI.parse(reply) else {
            return XCTFail("expected a descriptor")
        }
        XCTAssertEqual(descriptor.versions.command, 1)
        XCTAssertNil(descriptor.versions.ui)
        XCTAssertFalse(descriptor.providesUI)
    }

    /// A future version of one interface is refused, naming that interface.
    func testFutureInterfaceIsNamed() {
        let reply = #"{ "abi": { "entry": 1, "ui": 9 } }"#
        guard case .failure(.unsupportedVersion(let detail)) = PluginABI.parse(reply) else {
            return XCTFail("expected an unsupported version failure")
        }
        XCTAssertTrue(detail.contains("ui"), detail)
        XCTAssertTrue(detail.contains("9"), detail)
    }

    /// The old flat form still means every interface at that version.
    func testFlatVersionStillAccepted() throws {
        guard case .success(let descriptor) = PluginABI.parse(#"{ "abi": 1 }"#) else {
            return XCTFail("the flat form must keep working")
        }
        XCTAssertEqual(descriptor.versions.entry, 1)
        XCTAssertNil(descriptor.versions.ui, "the flat form does not declare the UI interface")
    }

    /// A plugin built against a newer ABI is refused rather than guessed at.
    func testNewerVersionIsRejected() {
        guard case .failure(.unsupportedVersion(let detail)) = PluginABI.parse(#"{ "abi": 7 }"#) else {
            return XCTFail("expected an unsupported version failure")
        }
        XCTAssertTrue(detail.contains("7"), detail)
    }

    func testMalformedCommandIsRejected() {
        let reply = #"{ "abi": 1, "commands": [ { "id": "x" } ] }"#
        guard case .failure(.malformedCommand) = PluginABI.parse(reply) else {
            return XCTFail("a command without a title must be refused")
        }
    }

    func testDuplicateCommandIsRejected() {
        let reply = """
        { "abi": 1, "commands": [
            { "id": "a", "title": "A" },
            { "id": "a", "title": "Another A" }
        ] }
        """
        guard case .failure(.malformedCommand(let detail)) = PluginABI.parse(reply) else {
            return XCTFail("duplicate ids must be refused")
        }
        XCTAssertTrue(detail.contains("duplicate"), detail)
    }

    /// An empty shortcut is treated as no shortcut, not as an empty binding.
    func testBlankShortcutBecomesNil() throws {
        let reply = #"{ "abi": 1, "commands": [ { "id": "a", "title": "A", "shortcut": "  " } ] }"#
        guard case .success(let descriptor) = PluginABI.parse(reply) else {
            return XCTFail("expected a descriptor")
        }
        XCTAssertNil(descriptor.commands[0].shortcut)
    }
}
