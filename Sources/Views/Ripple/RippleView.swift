import Domain
import Foundation
import Presenters
import SwiftUI

@MainActor
public struct RippleView: View {
    @ObservedObject var presenter: RipplePresenter

    public init(presenter: RipplePresenter) {
        self.presenter = presenter
    }

    public var body: some View {
        if presenter.isEnabled, presenter.rippleState != nil {
            // One small ring view per ripple instead of the retired full-screen
            // Canvas (#421): the per-frame surface allocation that cost ~30% of
            // a core is gone, and insertion/removal are the only commits left.
            GeometryReader { geo in
                ZStack {
                    ForEach(presenter.rippleViewModels(canvasHeight: geo.size.height)) { model in
                        RippleRingView(model: model)
                    }
                }
            }
            .accessibilityIdentifier("ripple-view")
        }
    }
}

#if DEBUG
    #Preview("Ripple") {
        RippleView(presenter: RipplePresenter())
            .frame(width: 400, height: 300)
            .background(.black)
    }
#endif
