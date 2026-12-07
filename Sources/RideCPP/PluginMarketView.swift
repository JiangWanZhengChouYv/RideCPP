import SwiftUI
import AppKit
import EditorCore
import PluginCore
import PluginUI
import EditorWindow

/// The plugin marketplace, as its own window.
///
/// Separate from the settings page because it answers a different question. Settings is
/// about what is already installed — its switch, whether it loaded, how to remove it.
/// The marketplace is about what *could* be installed, and it is a browsing surface: a
/// list to scroll, with a refresh to pull a new catalogue.
struct PluginMarketView: View {
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject var center: PluginCenter
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            catalogue
        }
        .frame(minWidth: 560, minHeight: 420)
        .task {
            // Fetched when the window opens: the catalogue is only useful in here.
            center.loadIndex()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(L10n.t("plugins.market.title"))
                .font(.headline)
            if let source = center.indexSource, !center.isLoadingIndex {
                Text(source)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if center.isLoadingIndex {
                ProgressView().controlSize(.small)
            } else {
                Button(L10n.t("plugins.refreshIndex")) { center.loadIndex() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var catalogue: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let message = center.indexError {
                    Text(L10n.t("plugins.market.unavailable", message))
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                } else if center.catalogue.isEmpty {
                    Text(center.isLoadingIndex
                         ? L10n.t("plugins.loading")
                         : L10n.t("plugins.market.empty"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                } else {
                    rows
                }
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        // All three states are listed, including what is already installed — an empty
        // space where a plugin used to be reads as "it was removed". Only the actions
        // differ: switching on, reloading and uninstalling belong to the settings page,
        // where the plugin's own state lives.
        let updates = center.updates()
        let current = center.installedAndCurrent()
        let fresh = center.installable
        if updates.isEmpty, fresh.isEmpty, current.isEmpty {
            Text(L10n.t("plugins.market.empty"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        ForEach(updates, id: \.id) { entry in
            marketRow(entry, state: .update)
            Divider().padding(.leading, 16)
        }
        ForEach(current, id: \.id) { entry in
            marketRow(entry, state: .installed)
            Divider().padding(.leading, 16)
        }
        ForEach(fresh, id: \.id) { entry in
            marketRow(entry, state: .available)
            Divider().padding(.leading, 16)
        }
    }

    /// What a marketplace row offers to do.
    private enum RowState {
        case update
        case installed
        case available
    }

    private func marketRow(_ entry: PluginIndexEntry, state: RowState) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.system(size: 13, weight: .medium))
                    Text(entry.version)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if !entry.author.isEmpty {
                        Text(entry.author)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                if !entry.summary.isEmpty {
                    Text(entry.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let failure = center.installErrors[entry.id] {
                    Text(failure)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if center.installing.contains(entry.id) {
                ProgressView().controlSize(.small)
            } else {
                switch state {
                case .update:
                    Button(L10n.t("plugins.update", entry.version)) {
                        center.install(entry, settings: settings)
                    }
                    .controlSize(.small)
                case .installed:
                    // State only: the actions live on the settings page.
                    Text(L10n.t("plugins.installed"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                case .available:
                    Button(L10n.t("plugins.install")) {
                        center.install(entry, settings: settings)
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// Opens a marketplace window.
    ///
    /// A real window rather than a sheet: browsing plugins is not a modal step in
    /// installing one, and a sheet would block the editor behind it.
    @MainActor
    static func show(center: PluginCenter, settings: SettingsStore, state: AppState,
                     frame: NSRect? = nil) {
        let window = NSWindow(
            contentRect: frame ?? NSRect(x: 0, y: 0, width: 600, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = L10n.t("plugins.market.title")
        window.isReleasedWhenClosed = false
        // A rebuild keeps the size the user had chosen; only a first open centres it.
        if frame == nil { window.center() }
        let view = PluginMarketView(center: center)
            .environmentObject(settings)
            .environmentObject(state)
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        // Held by the app so the window is not released while it is open.
        PluginMarketWindow.shared = window
        PluginMarketWindow.remember { frame in
            show(center: center, settings: settings, state: state, frame: frame)
        }
    }
}

/// Keeps the marketplace window alive, and rebuilds it when its contents go stale.
///
/// The list did not always refresh after an install: the row kept its spinner over a
/// plugin that was already on disk, and the only way out was closing and reopening the
/// window. Rebuilding the window is what closing and reopening does — a fresh hosting
/// view reads the centre's state from scratch — so the install does it directly instead
/// of asking the user to.
@MainActor
enum PluginMarketWindow {
    static var shared: NSWindow?

    /// How to open a fresh window, captured when one was opened.
    ///
    /// The rebuild needs the objects the window was opened with, and the completion that
    /// triggers it knows only the plugin centre.
    private static var opener: ((NSRect?) -> Void)?

    static func remember(_ opener: @escaping (NSRect?) -> Void) {
        self.opener = opener
    }

    /// Closes the open window and opens a new one in its place.
    ///
    /// The list did not reliably refresh after an install — the row kept its spinner over
    /// a plugin already on disk — and closing and reopening the window fixed it. This is
    /// that, done for the user: a fresh hosting view reads the centre's state from
    /// scratch, where an `NSHostingView` reused in place keeps its own copy.
    static func rebuild() {
        guard let opener, let window = shared, window.isVisible else { return }
        let frame = window.frame
        window.close()
        shared = nil
        opener(frame)
    }

    static func forget() {
        shared = nil
        opener = nil
    }
}
