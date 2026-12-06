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

    /// Text colours are opaque; backgrounds are translucent so the text on top stays
    /// readable whatever the plugin chose.
    func testBackgroundsAreTranslucent() {
        let text = EditorTheme.color(forPlugin: red, isBackground: false)
        let background = EditorTheme.color(forPlugin: red, isBackground: true)
        XCTAssertEqual(text.alphaComponent, 1, accuracy: 0.01)
        XCTAssertLessThan(background.alphaComponent, 1)
        XCTAssertGreaterThan(background.alphaComponent, 0.3, "still visible")
    }

    /// `#RRGGBB` maps to the components a plugin author expects.
    func testHexBecomesExpectedColour() throws {
        let colour = try XCTUnwrap(PluginTheme.parseHex("#1E90FF"))
        let ns = EditorTheme.color(forPlugin: colour, isBackground: false)
        XCTAssertEqual(ns.redComponent, 0x1E / 255.0, accuracy: 0.01)
        XCTAssertEqual(ns.greenComponent, 0x90 / 255.0, accuracy: 0.01)
        XCTAssertEqual(ns.blueComponent, 0xFF / 255.0, accuracy: 0.01)
    }

    /// Every name a plugin may set must resolve to something the editor draws, or the
    /// colour would be accepted and silently never appear.
    func testEveryNameMapsToAColour() throws {
        for name in PluginTheme.ColorName.allCases {
            let colour = EditorTheme.color(forPlugin: red, isBackground: name.isBackground)
            XCTAssertNotNil(colour, "\(name.rawValue) must produce a colour")
        }
    }

    private var redNSColor: NSColor {
        EditorTheme.color(forPlugin: red, isBackground: false)
    }
}
