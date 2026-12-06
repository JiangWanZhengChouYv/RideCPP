import Foundation

/// Midnight — a complete dark palette for RideCPP.
///
/// Every colour the editor reads is provided so nothing falls back to the built-in
/// light palette and leaves a half-themed editor. The values are written out rather
/// than computed: the host rejects the *whole* theme when one colour is malformed, and
/// a typo in a computed string would be far harder to see.
private let palette: [(String, String)] = [
    // Backgrounds
    ("background", "#1A1B26"),
    ("selection", "#33467C"),
    ("currentLine", "#232433"),
    // Text
    ("plain", "#C0CAF5"),
    ("cursor", "#C0CAF5"),
    // Syntax
    ("keyword", "#BB9AF7"),
    ("type", "#2AC3DE"),
    ("number", "#FF9E64"),
    ("string", "#9ECE6A"),
    ("comment", "#565F89"),
    ("preprocessor", "#7AA2F7"),
    ("punctuation", "#A9B1D6"),
    // Editor chrome
    ("inlayHint", "#737AA2"),
    ("findMatch", "#3D59A1"),
    ("findCurrentMatch", "#E0AF68"),
    // Diagnostics
    ("errorText", "#F7768E"),
    ("warningText", "#E0AF68"),
    // Gutter
    ("lineNumber", "#3B4261"),
    ("lineNumberActive", "#7AA2F7"),
    ("lineNumberBackground", "#16161E"),
    ("lineNumberSeparator", "#1F2335"),
]

/// Copies a Swift string out as a C string the host reads immediately.
///
/// Never freed: the plugin cannot know when the host is done with it, and leaking a
/// few hundred bytes once is cheaper than a dangling read.
private func copyOut(_ text: String) -> UnsafePointer<CChar>? {
    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
    _ = text.withCString { strcpy(buffer, $0) }
    return UnsafePointer(buffer)
}

/// Describes the plugin. No commands: this only provides colours, so it declares the
/// entry interface alone and exports no command symbol.
@_cdecl("ridecpp_plugin_entry")
public func ridecppPluginEntry() -> UnsafePointer<CChar>? {
    let colours = palette
        .map { "\"\($0.0)\":\"\($0.1)\"" }
        .joined(separator: ",")
    return copyOut(#"{"abi":{"entry":1},"theme":{\#(colours)}}"#)
}
