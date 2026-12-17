public struct MenuBarStyle {
    public let enabled: Bool

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }
}

extension MenuBarStyle: Sendable {}
extension MenuBarStyle: Equatable {}
