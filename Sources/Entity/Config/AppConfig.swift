import Foundation

public struct AppConfig {
    public let text: TextConfig
    public let artwork: ArtworkConfig
    public let ripple: RippleConfig
    public let spectrum: SpectrumConfig
    public let screen: ScreenSelector
    public let screenDebounce: FlexibleDouble
    public let occlusionPause: OcclusionPauseConfig
    public let menubar: MenuBarConfig
    public let wallpaper: WallpaperConfig?
    public let ai: AIConfig?
    public let lyrics: LyricsConfig?
    public let developer: DeveloperConfig?
}

extension AppConfig: Sendable {}

extension AppConfig {
    public static let defaults = AppConfig(
        text: .defaults, artwork: .defaults, ripple: .defaults, spectrum: .defaults, screen: .main, screenDebounce: 5,
        occlusionPause: .defaults, menubar: .defaults, wallpaper: nil, ai: nil, lyrics: nil, developer: nil)
}

extension AppConfig: Codable {
    enum CodingKeys: String, CodingKey {
        case text, artwork, ripple, spectrum, screen
        case screenDebounce = "screen_debounce"
        case occlusionPause = "occlusion_pause"
        case menubar
        case wallpaper, ai, lyrics, developer
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(TextConfig.self, forKey: .text) ?? Self.defaults.text
        artwork = try c.decodeIfPresent(ArtworkConfig.self, forKey: .artwork) ?? Self.defaults.artwork
        ripple = try c.decodeIfPresent(RippleConfig.self, forKey: .ripple) ?? Self.defaults.ripple
        spectrum = try c.decodeIfPresent(SpectrumConfig.self, forKey: .spectrum) ?? Self.defaults.spectrum
        screen = try c.decodeIfPresent(ScreenSelector.self, forKey: .screen) ?? Self.defaults.screen
        screenDebounce = try c.decodeIfPresent(FlexibleDouble.self, forKey: .screenDebounce) ?? Self.defaults.screenDebounce
        occlusionPause =
            try c.decodeIfPresent(OcclusionPauseConfig.self, forKey: .occlusionPause) ?? Self.defaults.occlusionPause
        menubar = try c.decodeIfPresent(MenuBarConfig.self, forKey: .menubar) ?? Self.defaults.menubar
        wallpaper = try c.decodeIfPresent(WallpaperConfig.self, forKey: .wallpaper) ?? Self.defaults.wallpaper
        ai = try? c.decodeIfPresent(AIConfig.self, forKey: .ai) ?? Self.defaults.ai
        lyrics = try? c.decodeIfPresent(LyricsConfig.self, forKey: .lyrics) ?? Self.defaults.lyrics
        developer = try? c.decodeIfPresent(DeveloperConfig.self, forKey: .developer) ?? Self.defaults.developer
    }
}
