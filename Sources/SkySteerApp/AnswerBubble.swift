import AppKit
import Combine
import SwiftUI

/// Where the answer bubble goes. AppKit coordinates: origin at the bottom left, y grows upward.
enum BubbleLayout {
    static let width: CGFloat = 420
    static let maxTextHeight: CGFloat = 360
    /// Space between the point and the bubble's body; the tail fills most of it.
    static let gap: CGFloat = 14, tail: CGFloat = 10, margin: CGFloat = 8
    /// The tail's base and how close it may come to a corner.
    static let tailBase: CGFloat = 18, tailInset: CGFloat = 22

    /// The side of the body the tail comes out of.
    enum Side: Equatable { case left, right, top, bottom }

    struct Placement: Equatable {
        /// The whole window: the body plus room for the tail.
        var frame: CGRect
        var tail: Side?
        /// Where the tail meets its side, measured from the body's top (left and right sides) or left edge (top and bottom).
        var offset: CGFloat = 0
    }

    /// Beside the point, on the first side where the whole bubble fits: right, left, below, above.
    /// Where none does, it stays on screen without a tail.
    static func place(_ body: CGSize, pointingAt point: CGPoint, in visible: CGRect) -> Placement {
        let area = visible.insetBy(dx: margin, dy: margin)
        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }
        let midY = clamp(point.y - body.height / 2, area.minY, area.maxY - body.height)
        let midX = clamp(point.x - body.width / 2, area.minX, area.maxX - body.width)
        let candidates: [(CGRect, Side)] = [
            (CGRect(x: point.x + gap, y: midY, width: body.width, height: body.height), .left),
            (CGRect(x: point.x - gap - body.width, y: midY, width: body.width, height: body.height), .right),
            (CGRect(x: midX, y: point.y - gap - body.height, width: body.width, height: body.height), .top),
            (CGRect(x: midX, y: point.y + gap, width: body.width, height: body.height), .bottom),
        ]
        for (rect, side) in candidates where area.contains(rect) {
            switch side {
            case .left, .right:
                let offset = clamp(rect.maxY - point.y, tailInset, body.height - tailInset)
                let frame = side == .left ? CGRect(x: rect.minX - tail, y: rect.minY, width: rect.width + tail, height: rect.height)
                    : CGRect(x: rect.minX, y: rect.minY, width: rect.width + tail, height: rect.height)
                return Placement(frame: frame, tail: side, offset: offset)
            case .top, .bottom:
                let offset = clamp(point.x - rect.minX, tailInset, body.width - tailInset)
                let frame = side == .top ? CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + tail)
                    : CGRect(x: rect.minX, y: rect.minY - tail, width: rect.width, height: rect.height + tail)
                return Placement(frame: frame, tail: side, offset: offset)
            }
        }
        return Placement(frame: CGRect(x: midX, y: midY, width: body.width, height: body.height), tail: nil)
    }

    /// Under the capsule, for an answer about nothing on the screen.
    static func place(_ body: CGSize, below capsule: CGRect, in visible: CGRect) -> Placement {
        let area = visible.insetBy(dx: margin, dy: margin)
        let x = min(max(capsule.midX - body.width / 2, area.minX), max(area.minX, area.maxX - body.width))
        let y = max(area.minY, capsule.minY - margin - body.height)
        return Placement(frame: CGRect(x: x, y: y, width: body.width, height: body.height), tail: nil)
    }

    /// A point from the brain, origin at the top left of the main display, in AppKit's coordinates.
    static func appKitPoint(_ point: CGPoint, mainHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: mainHeight - point.y) }
}

/// A rounded body with a tail on one side, as one outline so the border has no seam.
struct BubbleShape: Shape {
    let tail: BubbleLayout.Side?
    let offset: CGFloat
    var radius: CGFloat = 14

    func path(in rect: CGRect) -> Path {
        let length = BubbleLayout.tail, half = BubbleLayout.tailBase / 2
        var body = rect
        switch tail {
        case .left: body.origin.x += length; body.size.width -= length
        case .right: body.size.width -= length
        case .top: body.origin.y += length; body.size.height -= length
        case .bottom: body.size.height -= length
        case nil: break
        }
        let r = min(radius, body.width / 2, body.height / 2)
        var path = Path()
        // Clockwise from the top left corner, in SwiftUI's coordinates (y grows downward).
        path.move(to: CGPoint(x: body.minX + r, y: body.minY))
        if tail == .top {
            let x = body.minX + offset
            path.addLine(to: CGPoint(x: x - half, y: body.minY))
            path.addLine(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x + half, y: body.minY))
        }
        path.addLine(to: CGPoint(x: body.maxX - r, y: body.minY))
        path.addArc(center: CGPoint(x: body.maxX - r, y: body.minY + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        if tail == .right {
            let y = body.minY + offset
            path.addLine(to: CGPoint(x: body.maxX, y: y - half))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
            path.addLine(to: CGPoint(x: body.maxX, y: y + half))
        }
        path.addLine(to: CGPoint(x: body.maxX, y: body.maxY - r))
        path.addArc(center: CGPoint(x: body.maxX - r, y: body.maxY - r), radius: r, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        if tail == .bottom {
            let x = body.minX + offset
            path.addLine(to: CGPoint(x: x + half, y: body.maxY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x - half, y: body.maxY))
        }
        path.addLine(to: CGPoint(x: body.minX + r, y: body.maxY))
        path.addArc(center: CGPoint(x: body.minX + r, y: body.maxY - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        if tail == .left {
            let y = body.minY + offset
            path.addLine(to: CGPoint(x: body.minX, y: y + half))
            path.addLine(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: body.minX, y: y - half))
        }
        path.addLine(to: CGPoint(x: body.minX, y: body.minY + r))
        path.addArc(center: CGPoint(x: body.minX + r, y: body.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

@MainActor final class BubbleModel: ObservableObject {
    @Published var text = ""
    @Published var tail: BubbleLayout.Side?
    @Published var offset: CGFloat = 0
}

struct AnswerBubbleView: View {
    @ObservedObject var bubble: BubbleModel
    let copy: () -> Void
    let close: () -> Void

    /// Bold, italics, code and links from the model; anything else stays plain text.
    static func styled(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    var body: some View {
        content.padding(edge, bubble.tail == nil ? 0 : BubbleLayout.tail)
            .background(.regularMaterial, in: BubbleShape(tail: bubble.tail, offset: bubble.offset))
            .overlay(BubbleShape(tail: bubble.tail, offset: bubble.offset).stroke(.separator))
    }

    /// The part of the bubble that holds the answer, without its tail.
    var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble.fill").foregroundStyle(.green).accessibilityHidden(true)
                Text("Answer").font(.headline)
                Spacer(minLength: 4)
                Button("Copy", action: copy).buttonStyle(CapsuleButtonStyle())
                    .accessibilityHint("Copies the answer to the clipboard.")
                Button(action: close) { Image(systemName: "xmark") }.buttonStyle(CapsuleButtonStyle())
                    .accessibilityLabel("Close answer")
            }
            ScrollView {
                Text(Self.styled(bubble.text)).font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: BubbleLayout.maxTextHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: BubbleLayout.width)
    }

    private var edge: Edge.Set {
        switch bubble.tail {
        case .left: return .leading
        case .right: return .trailing
        case .top: return .top
        case .bottom: return .bottom
        case nil: return []
        }
    }
}

/// Never takes the keyboard: the next task must type into the user's app, not into this.
final class BubblePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows the model's answer next to what it is about, until the user closes it, the next task starts or the session ends.
/// SkySteer's own windows are left out of every screenshot, so the model never sees it.
@MainActor final class AnswerBubbleController {
    private let model: AppModel
    private let state: HUDController
    private let capsule: () -> CGRect
    private let bubble = BubbleModel()
    private let panel: BubblePanel
    private var watches: Set<AnyCancellable> = []
    /// The run whose answer the user closed. Reopening clears it.
    private var closedRun: Int?

    init(model: AppModel, state: HUDController, capsule: @escaping () -> CGRect) {
        (self.model, self.state, self.capsule) = (model, state, capsule)
        panel = BubblePanel(contentRect: CGRect(x: 0, y: 0, width: BubbleLayout.width, height: 120),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("SkySteer answer")
        let view = AnswerBubbleView(bubble: bubble, copy: { [weak self] in self?.copy() }, close: { [weak self] in self?.close() })
        panel.contentViewController = NSHostingController(rootView: view)
        model.$hud.combineLatest(model.$mode).receive(on: RunLoop.main)
            .sink { [weak self] hud, mode in self?.update(hud: hud, live: mode == .live) }
            .store(in: &watches)
    }

    func reopen() {
        closedRun = nil
        update(hud: model.hud, live: model.mode == .live)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bubble.text, forType: .string)
    }

    private func close() {
        closedRun = model.hud.run
        update(hud: model.hud, live: model.mode == .live)
    }

    private func update(hud: HUDState, live: Bool) {
        guard live, hud.phase == .answered, let text = hud.detail, closedRun != hud.run else {
            panel.orderOut(nil)
            state.answerOpen = false
            return
        }
        show(text, anchor: hud.anchor)
    }

    private func show(_ text: String, anchor: CGPoint?) {
        bubble.text = text
        let size = Self.bodySize(text)
        let main = NSScreen.screens.first
        let placement: BubbleLayout.Placement
        if let anchor, let main {
            let point = BubbleLayout.appKitPoint(anchor, mainHeight: main.frame.height)
            let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? main
            placement = BubbleLayout.place(size, pointingAt: point, in: screen.visibleFrame)
        } else {
            let visible = (NSScreen.main ?? main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            placement = BubbleLayout.place(size, below: capsule(), in: visible)
        }
        (bubble.tail, bubble.offset) = (placement.tail, placement.offset)
        panel.setFrame(placement.frame, display: true)
        panel.orderFrontRegardless()
        state.answerOpen = true
    }

    /// How big the answer's body is, without the tail.
    private static func bodySize(_ text: String) -> CGSize {
        let probe = BubbleModel()
        probe.text = text
        let host = NSHostingController(rootView: AnswerBubbleView(bubble: probe, copy: {}, close: {}).content)
        let size = host.sizeThatFits(in: CGSize(width: BubbleLayout.width, height: 10_000))
        return CGSize(width: BubbleLayout.width, height: ceil(size.height))
    }
}
