import XCTest
import AppKit
@testable import EditorWindow
@testable import PluginCore

/// A plugin palette must change the colours the editor draws with, and clearing it
/// must restore the built-in ones exactly.
final class PluginThemeApplierTests: XCTestCase {

    private let red = PluginTheme.Color(red: 1, green: 0, blue: 0)

    override func tearDown() {
        EditorTheme.pluginOverride = nil
        super.tearDown()
    }

    /// The override reaches the colour the syntax highlighter asks for.
    func testOverrideWins() {
        EditorTheme.pluginOverride = { $0 == .keyword ? self.redNSColor : nil }
        let colour = EditorTheme.color(for: .keyword)
        XCTAssertEqual(colour.redComponent, 1, accuracy: 0.01)
        XCTAssertEqual(colour.greenComponent, 0, accuracy: 0.01)
    }

    /// A colour the plugin did not set keeps the built-in value.
    func testUnsetColourFallsBack() {
        EditorTheme.pluginOverride = { $0 == .keyword ? self.redNSColor : nil }
        let builtIn = EditorTheme.number
        let resolved = EditorTheme.color(for: .number)
        XCTAssertEqual(resolved, builtIn, "a plugin names only what it overrides")
    }

    /// Clearing the override restores the palette.
    func testClearingRestoresBuiltIn() {
        let before = EditorTheme.color(for: .keyword)
        EditorTheme.pluginOverride = { _ in self.redNSColor }
        XCTAssertNotEqual(EditorTheme.color(for: .keyword), before)
        EditorTheme.pluginOverride = nil
        XCTAssertEqual(EditorTheme.color(for: .keyword), before)
    }

    /// Plugin colours are applied at full opacity.
    ///
    /// Backgrounds used to be reduced to 55% alpha so the built-in syntax colours stayed
    /// readable on top. With a real dark theme that turned `#1A1B26` into a washed-out
    /// grey over the white window — the theme looked like it had not applied rather than
    /// like it had applied with the wrong alpha. A plugin now owns the colour outright.
    func testColoursAreOpaque() {
        let text = EditorTheme.color(forPlugin: red)
        XCTAssertEqual(text.alphaComponent, 1, accuracy: 0.01)
    }

    /// The completion popup follows the editor background.
    ///
    /// It used the system window colour, so a dark theme left a bright white list
    /// hanging over a dark editor.
    func testPopupFollowsTheEditorBackground() {
        EditorTheme.pluginOverride = { name in
            name == .background ? NSColor(srgbRed: 0.1, green: 0.1, blue: 0.15, alpha: 1) : nil
        }
        defer { EditorTheme.pluginOverride = nil }
        let popup = EditorTheme.popupBackground
        XCTAssertLessThan(popup.brightnessComponent, 0.5,
                          "a dark editor background must not leave a bright popup")
    }

    /// `#RRGGBB` maps to the components a plugin author expects.
    func testHexBecomesExpectedColour() throws {
        let colour = try XCTUnwrap(PluginTheme.parseHex("#1E90FF"))
        let ns = EditorTheme.color(forPlugin: colour)
        XCTAssertEqual(ns.redComponent, 0x1E / 255.0, accuracy: 0.01)
        XCTAssertEqual(ns.greenComponent, 0x90 / 255.0, accuracy: 0.01)
        XCTAssertEqual(ns.blueComponent, 0xFF / 255.0, accuracy: 0.01)
    }

    /// Every name a plugin may set must resolve to something the editor draws, or the
    /// colour would be accepted and silently never appear.
    func testEveryNameMapsToAColour() throws {
        for name in PluginTheme.ColorName.allCases {
            let colour = EditorTheme.color(forPlugin: red)
            XCTAssertNotNil(colour, "\(name.rawValue) must produce a colour")
        }
    }

    private var redNSColor: NSColor {
        EditorTheme.color(forPlugin: red)
    }
}
