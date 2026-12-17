import AppKit

/// The live status bar: one `NSStatusItem` while installed.
@MainActor
final class SystemStatusBarSurface: StatusBarSurface {
    private var item: NSStatusItem?

    /// Whether a status item is in the system status bar right now.
    var isInstalled: Bool { item != nil }

    func install(menu: NSMenu) {
        guard item == nil else { return }
        let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        created.button?.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: "Lyrics")
        created.menu = menu
        item = created
    }

    func remove() {
        item.map { NSStatusBar.system.removeStatusItem($0) }
        item = nil
    }
}
