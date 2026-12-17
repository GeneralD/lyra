import Foundation

public struct AppStyle {
    public let text: TextLayout
    public let artwork: ArtworkStyle
    public let ripple: RippleStyle
    public let spectrum: SpectrumStyle
    public let screen: ScreenSelector
    public let screenDebounce: Double
    public let occlusionPause: OcclusionPauseStyle
    public let menuBar: MenuBarStyle
    public let wallpaper: WallpaperStyle?
    public let configDir: String?
    public let ai: AIEndpoint?

    public init(
        text: TextLayout = .init(),
        artwork: ArtworkStyle = .init(),
        ripple: RippleStyle = .init(),
        spectrum: SpectrumStyle = .init(),
        screen: ScreenSelector = .main,
        screenDebounce: Double = 5,
        occlusionPause: OcclusionPauseStyle = .init(),
        menuBar: MenuBarStyle = .init(),
        wallpaper: WallpaperStyle? = nil,
        configDir: String? = nil,
        ai: AIEndpoint? = nil
    ) {
        self.text = text
        self.artwork = artwork
        self.ripple = ripple
        self.spectrum = spectrum
        self.screen = screen
        self.screenDebounce = screenDebounce
        self.occlusionPause = occlusionPause
        self.menuBar = menuBar
        self.wallpaper = wallpaper
        self.configDir = configDir
        self.ai = ai
    }
}

extension AppStyle: Sendable {}
