import AppKit

/// The system status bar as the controller uses it. A test stands in for it, so no real status
/// item is created.
@MainActor
protocol StatusBarSurface: AnyObject {
    func install(menu: NSMenu)
    func remove()
}
