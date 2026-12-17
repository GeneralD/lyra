import AppKit
import Combine
import Presenters

/// Draws the menu bar item for choosing lyrics. It holds no logic of its own: every row, word
/// and check mark comes from `MenuBarPresenter`, and every click goes back to it.
@MainActor
public final class StatusItemController: NSObject {
    private let presenter: MenuBarPresenter
    private let surface: any StatusBarSurface
    let menu = NSMenu()
    private var cancellables: Set<AnyCancellable> = []

    public convenience init(presenter: MenuBarPresenter) {
        self.init(presenter: presenter, surface: SystemStatusBarSurface())
    }

    init(presenter: MenuBarPresenter, surface: any StatusBarSurface) {
        self.presenter = presenter
        self.surface = surface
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
        guard visible else { return surface.remove() }
        surface.install(menu: menu)
    }

    private func rebuild(for state: LyricsMenu) {
        menu.removeAllItems()
        guard case .choices(let entries, let canReset) = state else {
            menu.addItem(note(state.note ?? ""))
            return
        }
        for entry in entries { menu.addItem(row(for: entry)) }
        guard canReset else { return }
        menu.addItem(.separator())
        let reset = NSMenuItem(title: LyricsMenu.resetTitle, action: #selector(reset), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
    }

    private func note(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func row(for entry: LyricsMenuEntry) -> NSMenuItem {
        let item = NSMenuItem(title: entry.title, action: #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.tag = entry.index
        item.state = entry.isSelected ? .on : .off
        let title = NSMutableAttributedString(
            string: entry.title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        title.append(
            NSAttributedString(
                string: "\n" + entry.detail,
                attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        item.attributedTitle = title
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
    // AppKit lets a delegate change the menu here, before it is shown. The presenter
    // replaces the rows with the loading line the moment it is told, so this is where
    // that rebuild belongs; `menuWillOpen` is not a place to restructure a menu.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        presenter.menuWillOpen()
    }

    public func menuDidClose(_ menu: NSMenu) {
        presenter.menuDidClose()
    }
}
