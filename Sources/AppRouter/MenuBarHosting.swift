import Presenters
import Views

/// The part of the menu bar item the router drives; a test stands in for it so no real
/// status item is created.
@MainActor
protocol MenuBarHosting: AnyObject {
    func show()
    func close()
}

extension StatusItemController: MenuBarHosting {}
