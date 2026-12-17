import AppKit
import Combine
import Presenters

/// Draws the menu bar item for choosing lyrics. It holds no logic: every row, label and
/// check mark comes from `MenuBarPresenter`, and every click goes back to it.
@MainActor
public final class StatusItemController: NSObject {
    private let presenter: MenuBarPresenter
    private let menu = NSMenu()
    private var item: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []

    public init(presenter: MenuBarPresenter) {
        self.presenter = presenter
        super.init()
        menu.delegate = self
    }

    public func show() {
        guard cancellables.isEmpty else { return }
        presenter.$isVisible
            .removeDuplicates()
            .sink { [weak self] in self?.setVisible($0) }
            .store(in: &cancellables)
        presenter.$menu
            .sink { [weak self] in self?.rebuild(for: $0) }
            .store(in: &cancellables)
    }

    public func close() {
        cancellables.removeAll()
        setVisible(false)
    }

    private func setVisible(_ visible: Bool) {
        guard visible else {
            item.map { NSStatusBar.system.removeStatusItem($0) }
            item = nil
            return
        }
        guard item == nil else { return }
        let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        created.button?.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: "Lyrics")
        created.menu = menu
        item = created
    }

    private func rebuild(for state: LyricsMenu) {
        menu.removeAllItems()
        switch state {
        case .idle:
            menu.addItem(note("Nothing is playing"))
        case .loading:
            menu.addItem(note("Looking for lyrics…"))
        case .choices(let entries, let canReset):
            entries.forEach { menu.addItem(row(for: $0)) }
            guard canReset else { return }
            menu.addItem(.separator())
            menu.addItem(action("Reset to automatic", #selector(reset), tag: 0))
        }
    }

    private func note(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.tag = tag
        return item
    }

    private func row(for entry: LyricsMenuEntry) -> NSMenuItem {
        let item = action(entry.title, #selector(choose(_:)), tag: entry.index)
        item.state = entry.isSelected ? .on : .off
        item.attributedTitle = NSMutableAttributedString(string: entry.title, attributes: [.font: NSFont.menuFont(ofSize: 0)]).appending(
            "\n" + entry.detail,
            attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        return item
    }

    @objc private func choose(_ sender: NSMenuItem) {
        presenter.choose(sender.tag)
    }

    @objc private func reset() {
        presenter.reset()
    }
}

extension StatusItemController: NSMenuDelegate {
    public func menuWillOpen(_ menu: NSMenu) {
        presenter.menuWillOpen()
    }
}

extension NSMutableAttributedString {
    fileprivate func appending(_ text: String, attributes: [NSAttributedString.Key: Any]) -> NSMutableAttributedString {
        append(NSAttributedString(string: text, attributes: attributes))
        return self
    }
}
