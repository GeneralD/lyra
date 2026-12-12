import Domain
import SwiftUI

/// The static outline one ripple ring strokes: a circle or a regular polygon,
/// drawn once at the ring's final size. Expansion is the view's `scaleEffect`,
/// never a redraw, so this shape carries no animatable data (#421).
public struct RippleRingShape: Shape {
    public let shape: RippleShape

    public init(shape: RippleShape) {
        self.shape = shape
    }

    public func path(in rect: CGRect) -> Path {
        switch shape {
        case .circle:
            return Path(ellipseIn: rect)
        case .polygon(let rawSides, let angle):
            // Defense in depth: enum case is publicly constructable, so a non-decoder
            // caller could pass sides outside the valid range. Fall back to a circle
            // rather than crashing on `0..<negative`.
            guard rawSides >= RippleShape.minimumPolygonSides else {
                return Path(ellipseIn: rect)
            }
            let sides = min(rawSides, RippleShape.maximumPolygonSides)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius = min(rect.width, rect.height) / 2
            let startTheta = angle * .pi / 180 - .pi / 2
            let step = 2 * .pi / Double(sides)
            let points = (0..<sides).map { i -> CGPoint in
                let theta = startTheta + Double(i) * step
                return CGPoint(
                    x: center.x + radius * cos(theta),
                    y: center.y + radius * sin(theta))
            }
            return Path { path in
                path.addLines(points)
                path.closeSubpath()
            }
        }
    }
}
