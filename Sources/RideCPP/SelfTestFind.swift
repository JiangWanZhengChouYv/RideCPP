import AppKit

/// The find bar must actually become visible when the menu asks for it.
///
/// Reported as "Cmd-F does nothing": the menu item exists and is enabled, so the failure
/// is either the model not changing or nothing observing the change.
@MainActor
func checkFindBarOpens() -> (ok: Bool, detail: String) {
    let state = AppState.shared
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("ridecpp-find-\(UUID().uuidString).cpp")
    try? "int main() { return 0; }\n".write(to: scratch, atomically: true, encoding: .utf8)
    defer {
        if let doc = state.selectedDocument { state.close(document: doc) }
        try? FileManager.default.removeItem(at: scratch)
    }

    state.open(urls: [scratch])
    guard state.selectedDocument != nil else { return (false, "document did not open") }

    let before = state.find.isVisible
    state.showFind(replacing: false)
    let after = state.find.isVisible
    state.find.dismiss()
    return (before == false && after,
            "visible before=\(before) after=\(after) provider=\(state.find.documentProvider != nil)")
}
