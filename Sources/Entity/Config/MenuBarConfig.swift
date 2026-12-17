public struct MenuBarConfig {
    public let enabled: Bool
}

extension MenuBarConfig: Sendable {}

extension MenuBarConfig {
    static let defaults = MenuBarConfig(enabled: true)
}

extension MenuBarConfig: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? Self.defaults.enabled
    }
}
