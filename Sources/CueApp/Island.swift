import AppKit
import SwiftUI

/// The camera of a MacBook, which the island grows out of. A wide notch is part of the top edge, so the island hangs from
/// the edge with it. The camera of newer screens is a small pill below the edge, so there the island is a pill around it.
struct Notch: Equatable {
    var width: CGFloat, height: CGFloat

    /// Nil on a screen without one.
    @MainActor init?(screen: NSScreen?) {
        guard let screen, screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return nil }
        self.init(width: screen.frame.width - left.width - right.width, height: screen.safeAreaInsets.top)
    }

    init(width: CGFloat, height: CGFloat) { (self.width, self.height) = (width, height) }

    /// The closed island is as small as it can be. During a session macOS says beside a pill camera that the screen is
    /// recorded, in an island of its own over this one, so what Cue shows moves just outside of that.
    func compactWidth(live: Bool) -> CGFloat { (isPill && live ? max(width, 152) : width) + 2 * ear }
    var ear: CGFloat { isPill ? 25 : HUDStyle.ear }

    /// A notch is about 185 points wide, the pill about 60.
    var isPill: Bool { width < 120 }
    /// From the top of the screen to the island. macOS gives the lower end of the camera, which lies as far from the edge of
    /// the pill as its upper end does.
    var gap: CGFloat { isPill ? 5 : 0 }
    /// The height of the closed island, and of the row beside the camera.
    var strip: CGFloat { isPill ? height - gap + 1 : height }
    var radius: CGFloat { isPill ? strip / 2 : HUDStyle.notchRadius }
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
    /// Opening has a little life at the end. Closing has none: it goes back into the notch.
    static let open = Animation.spring(response: 0.40, dampingFraction: 0.80)
    static let close = Animation.spring(response: 0.34, dampingFraction: 1)
    /// Words come once there is room for them, and leave before the room does.
    static let words = AnyTransition.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.08)),
                                                removal: .opacity.animation(.easeOut(duration: 0.1)))
    /// Until everything is at rest. The window keeps still this long.
    static let settle: TimeInterval = 0.75
    /// How long it shows the words it heard, and how to begin.
    static let peek: TimeInterval = 2.2
    /// A pointer that only passes the edge does not close it.
    static let leave: TimeInterval = 0.25
}

/// What the island shows now. It changes only after the window has made room for the movement.
struct IslandLook: Equatable {
    var presentation: HUDPresentation, size: IslandSize, typing: Bool
}

extension IslandLook {
    @MainActor static func of(_ model: AppModel, _ hud: HUDController) -> IslandLook {
        let shown = HUDPresentation.make(
            hud: model.hud, mode: model.mode, starting: model.starting, talking: model.talking, holding: model.holding,
            talkPending: model.talkPending, microphoneRefused: model.wasRefused(.microphone), voiceAvailable: model.supportsVoice,
            voiceActivity: model.voiceActivity, isRecording: model.isRecording, notice: model.notice, talkHint: model.talkHint,
            talkKeyName: model.talkKey.name, typing: hud.typing, answerOpen: hud.answerOpen, doneDismissed: hud.doneDismissed,
            canContinue: model.canContinue, hovered: hud.hoveredControl)
        let busy = [.planning, .checking, .blocked].contains(model.hud.phase)
        return IslandLook(presentation: shown, size: .of(shown, busy: busy, typing: hud.typing, peeking: hud.peeking, reached: hud.reached),
                          typing: hud.typing)
    }
}
