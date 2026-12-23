import AppKit
import SwiftUI

/// The camera housing of a MacBook, which the capsule grows out of.
struct Notch: Equatable {
    var width: CGFloat, height: CGFloat

    /// Nil on a screen without one.
    @MainActor init?(screen: NSScreen?) {
        guard let screen, screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return nil }
        self.init(width: screen.frame.width - left.width - right.width, height: screen.safeAreaInsets.top)
    }

    init(width: CGFloat, height: CGFloat) { (self.width, self.height) = (width, height) }
}

/// How much of itself the island shows. Pure, so every state can be tested.
enum IslandSize: Equatable {
    /// The mark, and whether something is going on.
    case compact
    /// Words, controls and what the task has to say.
    case open

    static func of(_ presentation: HUDPresentation, busy: Bool, typing: Bool, peeking: Bool, reached: Bool) -> IslandSize {
        if typing || peeking || reached { return .open }
        guard case .status(_, let detail, let tone, let action, let cost) = presentation.bubble else { return .compact }
        if action != nil || cost != nil || tone == .danger { return .open }
        // While a task runs it stays out of the way of what the task looks at.
        return !busy && detail?.isEmpty == false ? .open : .compact
    }
}

/// Black from the top edge of the screen, with corners that flow into the edge as those of the notch do, or a
/// rounded pill when it floats. Both ends are one shape, so opening is one movement.
struct IslandShape: Shape {
    var attached: Bool
    var radius: CGFloat
    static let flare: CGFloat = 7

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let corner = max(0, min(radius, rect.height / 2, rect.width / 2))
        guard attached else { return Path(roundedRect: rect, cornerRadius: corner, style: .continuous) }
        let flare = Self.flare, body = rect.insetBy(dx: flare, dy: 0)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: body.minX, y: rect.minY + flare), control: CGPoint(x: body.minX, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: body.minX, y: rect.maxY), tangent2End: CGPoint(x: body.midX, y: rect.maxY), radius: corner)
        path.addArc(tangent1End: CGPoint(x: body.maxX, y: rect.maxY), tangent2End: CGPoint(x: body.maxX, y: rect.minY), radius: corner)
        path.addLine(to: CGPoint(x: body.maxX, y: rect.minY + flare))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: body.maxX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

enum IslandMotion {
    /// Quick to answer, with a little life at the end.
    static let spring = Animation.spring(response: 0.34, dampingFraction: 0.78)
    /// The window keeps its larger size this long, so closing is not cut off.
    static let settle: TimeInterval = 0.45
    /// How long it shows the words it heard, and how to begin.
    static let peek: TimeInterval = 2.2
    /// A pointer that only passes the edge does not close it.
    static let leave: TimeInterval = 0.25
}
