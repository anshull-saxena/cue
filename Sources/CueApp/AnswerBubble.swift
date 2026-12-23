import AppKit
import Combine
import LiveBrain
import SwiftUI

/// Where the answer bubble goes. AppKit coordinates: origin at the bottom left, y grows upward.
enum BubbleLayout {
    static let width: CGFloat = 440
    static let maxTextHeight: CGFloat = 360
    /// Widths to try, so that a short answer gets a small cloud.
    static let widths: [CGFloat] = [170, 230, 300, 370, width]
    /// Space between the point and the card, for the trail of small puffs, and between the card and the screen's edge.
    static let gap: CGFloat = 46, margin: CGFloat = 28
    /// Transparent room around the card in its window, for the puffs, the trail and the shadow.
    static let insets = NSEdgeInsets(top: 58, left: 58, bottom: 58, right: 58)

    struct Placement: Equatable {
        /// The card itself.
        var card: CGRect
        /// The window: the card with room for its shadow and close button.
        var frame: CGRect { CGRect(x: card.minX - insets.left, y: card.minY - insets.bottom,
                                   width: card.width + insets.left + insets.right, height: card.height + insets.top + insets.bottom) }
    }

    /// Beside the point, on the first side where the whole card fits: right, left, below, above.
    /// Where none does, it stays on screen as close to the point as it can.
    /// `taken` is what is marked on the screen: the side that covers least of it is the best one.
    static func place(_ card: CGSize, near point: CGPoint, in visible: CGRect, avoiding taken: [CGRect] = []) -> Placement {
        let area = visible.insetBy(dx: margin, dy: margin)
        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }
        let midY = clamp(point.y - card.height / 2, area.minY, area.maxY - card.height)
        let midX = clamp(point.x - card.width / 2, area.minX, area.maxX - card.width)
        let candidates = [
            CGRect(x: point.x + gap, y: midY, width: card.width, height: card.height),
            CGRect(x: point.x - gap - card.width, y: midY, width: card.width, height: card.height),
            CGRect(x: midX, y: point.y - gap - card.height, width: card.width, height: card.height),
            CGRect(x: midX, y: point.y + gap, width: card.width, height: card.height),
        ]
        func covered(_ rect: CGRect) -> CGFloat {
            let cloud = rect.insetBy(dx: -Cloud.reach, dy: -Cloud.reach)
            return taken.reduce(0) { $0 + { $0.isNull ? 0 : $0.width * $0.height }(cloud.intersection($1)) }
        }
        let fitting = candidates.filter { area.contains($0) }
        let rect = fitting.first { covered($0) == 0 } ?? fitting.min { covered($0) < covered($1) } ?? CGRect(x: midX, y: midY, width: card.width, height: card.height)
        return Placement(card: rect)
    }

    /// Under the capsule, for an answer about nothing on the screen.
    static func place(_ card: CGSize, below capsule: CGRect, in visible: CGRect) -> Placement {
        let area = visible.insetBy(dx: margin, dy: margin)
        let x = min(max(capsule.midX - card.width / 2, area.minX), max(area.minX, area.maxX - card.width))
        var y = capsule.minY - gap - card.height
        // A capsule that moved to the bottom has its answer above it.
        if y < area.minY { y = max(area.minY, min(capsule.maxY + gap, area.maxY - card.height)) }
        return Placement(card: CGRect(x: x, y: y, width: card.width, height: card.height))
    }

    /// A point from the brain, origin at the top left of the main display, in AppKit's coordinates.
    static func appKitPoint(_ point: CGPoint, mainHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: mainHeight - point.y) }
}

/// The same ink card as the capsule, with room to read.
enum BubbleStyle {
    static let fontSize: CGFloat = 14
    /// 1.5 line height at 14 points.
    static let lineSpacing: CGFloat = 4.5
    static let paragraphSpacing: CGFloat = 8
    static let radius: CGFloat = 10
    static let padding = EdgeInsets(top: 16, leading: 20, bottom: 18, trailing: 20)
    /// The line with the cost, under the text.
    static let footer: CGFloat = 30
    static let close: CGFloat = 24, closeOffset: CGFloat = 10

}

@MainActor final class BubbleModel: ObservableObject {
    @Published var text = ""
    /// What the task used, when it was counted.
    @Published var cost: String?
    /// The pointer is over the card or its close button.
    @Published var hovering = false
    @Published var width = BubbleLayout.width
    /// What the answer is about, in the window's own coordinates from its top left. The small puffs lead there.
    @Published var tail: CGPoint?
    /// When it came up. Nil stands still.
    @Published var born: Date?
}

/// The answer, paragraph by paragraph, on ink. Only the cost is below it: no title, no buttons until the pointer is over it.
struct AnswerCard: View {
    let text: String
    var width = BubbleLayout.width

    /// Blank lines part paragraphs; a single line break stays inside one.
    static func paragraphs(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
    }

    /// Bold, italics, code and links from the model; bold is semibold, as in the design. Anything else stays plain text.
    static func styled(_ text: String) -> AttributedString {
        var styled = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        let strong = styled.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map(\.range)
        for range in strong { styled[range].font = Theme.font(BubbleStyle.fontSize, .semibold) }
        return styled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BubbleStyle.paragraphSpacing) {
            ForEach(Array(Self.paragraphs(text).enumerated()), id: \.offset) { _, paragraph in
                Text(Self.styled(paragraph))
                    .font(Theme.font(BubbleStyle.fontSize))
                    .lineSpacing(BubbleStyle.lineSpacing)
                    .foregroundStyle(HUDStyle.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(BubbleStyle.padding)
        .frame(width: width)
    }
}

struct AnswerBubbleView: View {
    @ObservedObject var bubble: BubbleModel
    let copy: () -> Void
    let close: () -> Void
    var history: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var closeHovered = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            card.padding(.top, BubbleStyle.closeOffset).padding(.leading, BubbleStyle.closeOffset)
            closeButton
        }
        // The close button sits outside the card, so both count as the card for hovering.
        .background(HoverTracker { bubble.hovering = $0 })
        .padding(EdgeInsets(top: BubbleLayout.insets.top - BubbleStyle.closeOffset, leading: BubbleLayout.insets.left - BubbleStyle.closeOffset,
                            bottom: BubbleLayout.insets.bottom, trailing: BubbleLayout.insets.right))
        .background(CloudBackground(bubble: bubble, isStill: reduceMotion))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                AnswerCard(text: bubble.text, width: bubble.width)
            }
            .frame(width: bubble.width)
            .frame(maxHeight: BubbleLayout.maxTextHeight + BubbleStyle.padding.top + BubbleStyle.padding.bottom)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Answer")
            .accessibilityValue(bubble.text)
            .accessibilityAction(named: "Copy", copy)
            if let cost = bubble.cost {
                CostButton(text: cost, open: history)
                    .padding(.leading, BubbleStyle.padding.leading)
                    .frame(height: BubbleStyle.footer, alignment: .top)
            }
        }
        .contentShape(Rectangle())
        .modifier(AppearsInCloud(born: reduceMotion ? nil : bubble.born))
        .contextMenu { Button("Copy", action: copy) }
        .environment(\.colorScheme, .light)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(HUDStyle.glyph)
                .frame(width: BubbleStyle.close, height: BubbleStyle.close)
                .background(closeHovered ? HUDStyle.rule : HUDStyle.ink, in: Circle())
                .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { closeHovered = $0 }
        .opacity(bubble.hovering ? 1 : 0)
        .scaleEffect(bubble.hovering || reduceMotion ? 1 : 0.85)
        .animation(.easeInOut(duration: 0.15), value: bubble.hovering)
        .accessibilityLabel("Close answer")
    }
}

/// The cloud behind the answer. Small puffs come first, then the cloud swells up out of them and goes on breathing for a while.
struct CloudBackground: View {
    @ObservedObject var bubble: BubbleModel
    let isStill: Bool
    /// After that nothing moves and nothing is drawn again, so a long answer costs no power.
    static let livesFor = 9.0

    var body: some View {
        if let born = bubble.born, !isStill {
            Moving(bubble: bubble, born: born).id(born)
        } else { drawing(nil) }
    }

    private struct Moving: View {
        @ObservedObject var bubble: BubbleModel
        let born: Date
        @State private var isOver = false

        var body: some View {
            TimelineView(.animation(minimumInterval: 1 / 60, paused: isOver)) { time in
                CloudBackground(bubble: bubble, isStill: true).drawing(isOver ? nil : time.date.timeIntervalSince(born))
            }
            .task {
                guard (try? await Task.sleep(nanoseconds: UInt64(CloudBackground.livesFor * 1e9))) != nil else { return }
                isOver = true
            }
        }
    }

    /// `age` in seconds; nil is the cloud at rest.
    func drawing(_ age: Double?) -> some View {
        Canvas { context, size in
            let card = CGRect(x: BubbleLayout.insets.left, y: BubbleLayout.insets.top, width: size.width - BubbleLayout.insets.left - BubbleLayout.insets.right,
                              height: size.height - BubbleLayout.insets.top - BubbleLayout.insets.bottom)
            var shape = Path()
            for (index, puff) in (bubble.tail.map { Cloud.trail(from: $0, to: card) } ?? []).enumerated() {
                var (radius, center) = (puff.radius, puff.center)
                if let age {
                    radius *= Cloud.spring(age - Double(index) * 0.06)
                    center.y += CGFloat(sin(age * 2 + Double(index)) * 1.6 * Self.calm(age))
                }
                shape.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            }
            shape.addPath(Path(Cloud.path(around: card, middle: age.map { $0 <= 0.14 ? 0 : 0.3 + 0.7 * Cloud.spring($0 - 0.14) } ?? 1) { puff in
                guard let age else { return 1 }
                let grown = Cloud.spring(age - 0.12 - 0.05 * abs(puff.turn - 0.5) * 2)
                return grown * CGFloat(1 + 0.07 * sin(age * 2.2 + puff.turn * 25) * Self.calm(age))
            }))
            var under = context
            under.addFilter(.shadow(color: .black.opacity(0.3), radius: 10, y: 5))
            under.fill(shape, with: .linearGradient(Gradient(colors: [.white, Color(.sRGB, red: 0.92, green: 0.945, blue: 0.98)]),
                                                    startPoint: CGPoint(x: card.midX, y: card.minY), endPoint: CGPoint(x: card.midX, y: card.maxY + 14)))
        }
        .allowsHitTesting(false)
    }

    /// Fades the breathing out, so that it never stops with a jerk.
    private static func calm(_ age: Double) -> Double { max(0, min(1, (livesFor - age) / 3)) }
}

/// The words come when there is a cloud to stand on.
private struct AppearsInCloud: ViewModifier {
    let born: Date?
    @State private var isThere = false

    func body(content: Content) -> some View {
        content
            .opacity(born == nil || isThere ? 1 : 0)
            .scaleEffect(born == nil || isThere ? 1 : 0.94)
            .task(id: born) {
                isThere = false
                try? await Task.sleep(nanoseconds: 200_000_000)
                withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { isThere = true }
            }
    }
}

/// Mouse enter and exit for a window that is never key: SwiftUI's own hover follows the key window only.
struct HoverTracker: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) { view.changed = changed }

    final class TrackingView: NSView {
        var changed: ((Bool) -> Void)?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
        // Clicks belong to the card and its button above this view.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Never takes the keyboard: the next task must type into the user's app, not into this.
final class BubblePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows the model's answer next to what it is about, until the user closes it, the next task starts or the session ends.
/// Cue's own windows are left out of every screenshot, so the model never sees it.
@MainActor final class AnswerBubbleController {
    private let model: AppModel
    private let state: HUDController
    private let capsule: () -> CGRect
    private let bubble = BubbleModel()
    private let panel: BubblePanel
    private var watches: Set<AnyCancellable> = []
    /// The run whose answer the user closed. It is not shown again.
    private var closedRun: Int?

    init(model: AppModel, state: HUDController, history: @escaping () -> Void, capsule: @escaping () -> CGRect) {
        (self.model, self.state, self.capsule) = (model, state, capsule)
        panel = BubblePanel(contentRect: CGRect(x: 0, y: 0, width: BubbleLayout.width, height: 120),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The card draws its own shadow, as the design has it.
        panel.hasShadow = false
        // Over the marks, never behind them.
        panel.level = NSWindow.Level(rawValue: ScreenMarks.level.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("Cue answer")
        let view = AnswerBubbleView(bubble: bubble, copy: { [weak self] in self?.copy() }, close: { [weak self] in self?.close() },
                                    history: history)
        panel.contentViewController = NSHostingController(rootView: view)
        model.$hud.combineLatest(model.$mode).receive(on: RunLoop.main)
            .sink { [weak self] hud, mode in self?.update(hud: hud, live: mode == .live) }
            .store(in: &watches)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bubble.text, forType: .string)
    }

    private func close() {
        closedRun = model.hud.run
        ScreenMarks.clearHints()
        update(hud: model.hud, live: model.mode == .live)
    }

    private func update(hud: HUDState, live: Bool) {
        guard live, hud.phase == .answered, let text = hud.detail, closedRun != hud.run else {
            panel.orderOut(nil)
            (bubble.hovering, bubble.born) = (false, nil)
            state.answerOpen = false
            return
        }
        show(text, cost: hud.usage.map(TraceText.short), anchor: hud.anchor)
    }

    private func show(_ text: String, cost: String?, anchor: CGPoint?) {
        (bubble.text, bubble.cost) = (text, cost)
        var size = Self.cardSize(text)
        bubble.width = size.width
        let from: CGPoint
        if cost != nil { size.height += BubbleStyle.footer }
        let main = NSScreen.screens.first
        let placement: BubbleLayout.Placement
        if let anchor, let main {
            let point = BubbleLayout.appKitPoint(anchor, mainHeight: main.frame.height)
            let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? main
            placement = BubbleLayout.place(size, near: point, in: screen.visibleFrame,
                                           avoiding: ScreenMarks.taken.map { CGRect(x: $0.minX, y: main.frame.height - $0.maxY, width: $0.width, height: $0.height) })
            from = point
        } else {
            let visible = (NSScreen.main ?? main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            placement = BubbleLayout.place(size, below: capsule(), in: visible)
            from = CGPoint(x: capsule().midX, y: placement.card.midY < capsule().midY ? capsule().minY : capsule().maxY)
        }
        bubble.tail = CGPoint(x: from.x - placement.frame.minX, y: placement.frame.maxY - from.y)
        if !panel.isVisible { bubble.born = Date() }
        panel.setFrame(placement.frame, display: true)
        panel.orderFrontRegardless()
        state.answerOpen = true
    }

    /// How big the text part of the card is, without the room around it. Long answers stop at the height where they start to scroll.
    static func cardSize(_ text: String) -> CGSize {
        var (width, height) = (BubbleLayout.width, CGFloat(0))
        for next in BubbleLayout.widths {
            let host = NSHostingController(rootView: AnswerCard(text: text, width: next))
            (width, height) = (next, host.sizeThatFits(in: CGSize(width: next, height: 10_000)).height)
            if height < next * 0.42 { break }
        }
        let most = BubbleLayout.maxTextHeight + BubbleStyle.padding.top + BubbleStyle.padding.bottom
        return CGSize(width: width, height: ceil(min(height, most)))
    }
}
