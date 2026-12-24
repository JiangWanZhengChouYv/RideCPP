import AppKit

/// Holds the panels of every plugin that wants one, one tab each.
///
/// Earlier each plugin added its view straight into the shared strip, so a second
/// panel plugin simply covered the first and only the last one loaded was reachable.
/// A plugin still receives a plain `NSView` to fill; the tab strip lives here.
@MainActor
final class PluginPanelTabsView: NSView {

    private let tabs = NSSegmentedControl(labels: [], trackingMode: .selectOne,
                                          target: nil, action: nil)
    private let content = NSView()
    private var order: [String] = []
    private var slots: [String: NSView] = [:]
    private var titles: [String: String] = [:]

    private static let selectedKey = "plugins.panel.selected"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.controlSize = .small
        tabs.segmentStyle = .texturedRounded
        addSubview(tabs)
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    var panelIDs: [String] { order }

    /// The view a plugin should fill for this id, creating it on first ask.
    func slot(for id: String, title: String) -> NSView {
        if let existing = slots[id] {
            titles[id] = title
            return existing
        }
        let slot = NSView()
        slots[id] = slot
        titles[id] = title
        order.append(id)
        content.addSubview(slot)
        slot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            slot.topAnchor.constraint(equalTo: content.topAnchor),
            slot.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            slot.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            slot.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])
        rebuildTabs()
        return slot
    }

    func remove(id: String) {
        guard let slot = slots.removeValue(forKey: id) else { return }
        slot.removeFromSuperview()
        titles.removeValue(forKey: id)
        order.removeAll { $0 == id }
        rebuildTabs()
    }

    /// Drops a slot the plugin never filled, so a plugin that declines to attach
    /// does not leave an empty tab behind.
    func dropIfEmpty(id: String) {
        guard let slot = slots[id], slot.subviews.isEmpty else { return }
        remove(id: id)
    }

    func select(id: String) {
        guard let index = order.firstIndex(of: id) else { return }
        tabs.selectedSegment = index
        SettingsStore.appDefaults.set(id, forKey: Self.selectedKey)
        applySelection()
    }

    private func rebuildTabs() {
        tabs.segmentCount = order.count
        for (index, id) in order.enumerated() {
            tabs.setLabel(titles[id] ?? id, forSegment: index)
        }
        let stored = SettingsStore.appDefaults.string(forKey: Self.selectedKey)
        if !order.isEmpty {
            let index = stored.flatMap { order.firstIndex(of: $0) } ?? 0
            tabs.selectedSegment = index
            if let id = order[safe: index] {
                SettingsStore.appDefaults.set(id, forKey: Self.selectedKey)
            }
        }
        applySelection()
    }

    @objc private func tabChanged() {
        if let id = order[safe: tabs.selectedSegment] {
            SettingsStore.appDefaults.set(id, forKey: Self.selectedKey)
        }
        applySelection()
    }

    private func applySelection() {
        let selected = order[safe: tabs.selectedSegment]
        for (id, slot) in slots {
            slot.isHidden = id != selected
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        let header: CGFloat = order.count > 1 ? 26 : 0
        tabs.isHidden = header == 0
        tabs.frame = NSRect(x: 6, y: 3, width: max(bounds.width - 12, 0), height: 20)
        content.frame = NSRect(x: 0, y: header, width: bounds.width,
                               height: max(bounds.height - header, 0))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
