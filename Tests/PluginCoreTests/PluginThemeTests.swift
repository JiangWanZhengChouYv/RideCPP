import XCTest
@testable import PluginCore

/// Reading a plugin's colours: what is accepted, what is refused, and what an older
/// plugin that declares none gets.
final class PluginThemeTests: XCTestCase {

    private func descriptor(_ json: String) -> Result<PluginABI.Descriptor, PluginABI.ParseFailure> {
        PluginABI.parse(json)
    }

    // MARK: - Parsing

    func testReadsColours() throws {
        let reply = """
        { "abi": 1, "theme": { "background": "#1E1E1E", "keyword": "#C586C0" } }
        """
        guard case .success(let parsed) = descriptor(reply) else {
            return XCTFail("expected a descriptor")
        }
        let theme = try XCTUnwrap(parsed.theme)
        XCTAssertEqual(theme.colors.count, 2)
        let background = try XCTUnwrap(theme.colors[.background])
        XCTAssertEqual(background.red, 0x1E / 255.0, accuracy: 0.001)
        XCTAssertEqual(background.green, 0x1E / 255.0, accuracy: 0.001)
        XCTAssertEqual(background.blue, 0x1E / 255.0, accuracy: 0.001)
        let keyword = try XCTUnwrap(theme.colors[.keyword])
        XCTAssertEqual(keyword.red, 0xC5 / 255.0, accuracy: 0.001)
    }

    /// `#RRGGBB` only. Shorthand and alpha would be silently reinterpreted otherwise,
    /// and a plugin author would see a colour they did not ask for.
    func testRejectsMalformedColours() {
        for bad in ["#FFF", "1E1E1E", "#GGGGGG", "#1E1E1EFF", "", "#12345"] {
            let reply = "{ \"abi\": 1, \"theme\": { \"keyword\": \"\(bad)\" } }"
            guard case .failure(.malformedTheme) = descriptor(reply) else {
                return XCTFail("expected \(bad.debugDescription) to be refused")
            }
        }
    }

    /// A partial palette would leave the editor mixing the plugin's colours with the
    /// built-in ones, with no way to tell which part the plugin got wrong.
    func testOneBadColourRejectsTheWholeTheme() {
        let reply = """
        { "abi": 1, "theme": { "background": "#1E1E1E", "keyword": "not-a-colour" } }
        """
        guard case .failure(.malformedTheme) = descriptor(reply) else {
            return XCTFail("the whole theme must be refused")
        }
    }

    /// A newer host may know a colour this build does not; the rest still applies.
    func testUnknownColourNameIsIgnored() throws {
        let reply = """
        { "abi": 1, "theme": { "keyword": "#112233", "someFutureColour": "#445566" } }
        """
        guard case .success(let parsed) = descriptor(reply) else {
            return XCTFail("an unknown name must not fail the theme")
        }
        let theme = try XCTUnwrap(parsed.theme)
        XCTAssertEqual(theme.colors.count, 1)
        XCTAssertNotNil(theme.colors[.keyword])
    }

    func testThemeThatIsNotAnObjectIsRefused() {
        let reply = "{ \"abi\": 1, \"theme\": \"#112233\" }"
        guard case .failure(.malformedTheme) = descriptor(reply) else {
            return XCTFail("a non-object theme must be refused")
        }
    }

    // MARK: - Backwards compatibility

    /// Every plugin written before themes existed omits the key entirely.
    func testPluginWithoutThemeIsUnchanged() throws {
        let reply = """
        { "abi": 1, "commands": [ { "id": "go", "title": "Go" } ] }
        """
        guard case .success(let parsed) = descriptor(reply) else {
            return XCTFail("expected a descriptor")
        }
        XCTAssertNil(parsed.theme, "no theme declared means no theme applied")
        XCTAssertEqual(parsed.commands.map(\.id), ["go"], "commands still work")
        XCTAssertEqual(parsed.versions.entry, 1, "the ABI version did not change")
    }

    func testPluginWithThemeAndNoCommands() throws {
        let reply = "{ \"abi\": 1, \"theme\": { \"background\": \"#000000\" } }"
        guard case .success(let parsed) = descriptor(reply) else {
            return XCTFail("a theme-only plugin is valid")
        }
        XCTAssertNil(parsed.theme?.colors[.keyword], "only declared colours are present")
        XCTAssertNotNil(parsed.theme?.colors[.background])
        XCTAssertTrue(parsed.commands.isEmpty)
    }

    func testEmptyThemeIsAccepted() throws {
        guard case .success(let parsed) = descriptor("{ \"abi\": 1, \"theme\": {} }") else {
            return XCTFail("an empty theme object is harmless")
        }
        XCTAssertEqual(parsed.theme?.colors.count, 0)
    }

    // MARK: - Names

    /// Every name the parser accepts must be one the editor actually draws with.
    func testEveryColourNameIsUsable() {
        XCTAssertEqual(PluginTheme.ColorName.allCases.count, 21)
        // Spot-check the spellings that differ from the Swift property names, since
        // those are what a plugin author types.
        XCTAssertEqual(PluginTheme.ColorName(rawValue: "plain"), .plainText)
        XCTAssertEqual(PluginTheme.ColorName(rawValue: "lineNumber"), .lineNumberText)
        XCTAssertEqual(PluginTheme.ColorName(rawValue: "lineNumberActive"), .lineNumberActiveText)
        XCTAssertNil(PluginTheme.ColorName(rawValue: "lineNumberText"),
                     "the documented name is the one EditorTheme passes to theme()")
    }
}
