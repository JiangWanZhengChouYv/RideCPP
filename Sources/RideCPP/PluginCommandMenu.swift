import SwiftUI

/// The "Plugins" menu.
///
/// Deliberately static: one entry that opens the plugin settings, and nothing that
/// depends on which plugins happen to be loaded.
///
/// Building this menu from the loaded plugins crashed the app consistently, at a
/// point unrelated to anything the user did:
///
///     -[NSMenu itemArray] assertion → abort
///     SwiftUI AppDelegate.makeMainMenu(commandsList:updateImmediately:)
///
/// Removing the menu entirely made the crash disappear; making the item *count*
/// fixed was not enough, so the content changing at all is what AppKit objects to
/// while the main menu rebuilds. Plugin commands are therefore reached from the
/// plugins page, which is a normal view and can change freely.
struct PluginCommandMenu: Commands {
    var body: some Commands {
        CommandMenu(L10n.t("menu.plugins")) {
            Button(L10n.t("plugins.menu.openSettings")) {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
            .keyboardShortcut(",", modifiers: [.command, .shift])
        }
    }
}
