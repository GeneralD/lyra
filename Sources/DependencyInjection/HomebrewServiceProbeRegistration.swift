import Dependencies
import Domain
import HomebrewServiceProbe

extension HomebrewServiceProbeKey: DependencyKey {
    public static let liveValue: any HomebrewServiceProbe = HomebrewServiceProbeImpl()
}
