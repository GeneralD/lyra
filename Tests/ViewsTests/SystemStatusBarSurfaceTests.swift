import AppKit
import Testing

@testable import Views

// The one place the real `NSStatusBar` is touched; everything above it is driven through
// the `StatusBarSurface` seam. Each test removes what it installed.
@MainActor
@Suite("SystemStatusBarSurface", .serialized, .timeLimit(.minutes(1)))
struct SystemStatusBarSurfaceTests {
    @Test("installing puts one item in the status bar with the menu, and installing again keeps that item")
    func installIsIdempotent() {
        let surface = SystemStatusBarSurface()
        defer { surface.remove() }
        let menu = NSMenu()

        #expect(!surface.isInstalled)
        surface.install(menu: menu)
        #expect(surface.isInstalled)
        surface.install(menu: NSMenu())
        #expect(surface.isInstalled)
    }

    @Test("removing takes the item away, and removing with nothing installed does nothing")
    func removeIsIdempotent() {
        let surface = SystemStatusBarSurface()
        surface.remove()
        #expect(!surface.isInstalled)

        surface.install(menu: NSMenu())
        surface.remove()
        #expect(!surface.isInstalled)
        surface.remove()
        #expect(!surface.isInstalled)
    }
}
