import AppKit
import SwiftUI

/// Settings, unfolded from the island at the top of the screen. It folds back into it when it is closed, and also when the
/// user turns to another app, so it is never in the way of what macOS asks. What was typed stays.
final class SettingsWindow: NSWindow {
    @MainActor final class Fold: ObservableObject {
        @Published var isOpen = false
        @Published var notch: Notch?
        /// The closed island is wider during a session.
        var isLive = false
        @Published var room: CGFloat = 800
        var close: () -> Void = {}
    }

    let fold = Fold()
    /// The island is needed again: the movement back into it starts.
    var onFold: () -> Void = {}
    /// Folded because the user went elsewhere, not because it was closed.
    private(set) var isAway = false
    private var folding: DispatchWorkItem?

    static let unfold = Animation.spring(response: 0.46, dampingFraction: 0.84)
    static let foldUp = Animation.spring(response: 0.36, dampingFraction: 1)
    static let foldTime: TimeInterval = 0.42

    init(_ view: (Fold) -> some View) {
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        fold.close = { [weak self] in self?.close() }
        let host = NSHostingController(rootView: view(fold))
        host.sizingOptions = []
        host.safeAreaRegions = []
        contentViewController = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Its frame has room for all of Settings from the start and never changes while it moves.
    private func place() {
        guard let screen = NSScreen.screens.first else { return }
        fold.notch = Notch(screen: screen)
        let top = fold.notch == nil ? screen.visibleFrame.maxY - HUDLayout.margin : screen.frame.maxY
        let height = top - screen.visibleFrame.minY - HUDLayout.margin
        fold.room = height - HUDLayout.shadowInsets.bottom
        let width = ConnectView.width + 2 * IslandShape.flare + HUDLayout.shadowInsets.leading + HUDLayout.shadowInsets.trailing
        setFrame(CGRect(x: (screen.visibleFrame.midX - width / 2).rounded(), y: top - height, width: width, height: height), display: true)
        contentView?.layoutSubtreeIfNeeded()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        folding?.cancel()
        folding = nil
        isAway = false
        if !isVisible { place() }
        super.makeKeyAndOrderFront(sender)
        guard !fold.isOpen else { return }
        withAnimation(Self.still ? nil : Self.unfold) { fold.isOpen = true }
    }

    override func close() { foldUp { [weak self] in self?.finishClosing() } }
    private func finishClosing() { super.close() }

    override func resignKey() {
        super.resignKey()
        // A sheet of its own takes the keyboard too.
        guard isVisible, folding == nil, attachedSheet == nil else { return }
        isAway = true
        foldUp { [weak self] in self?.orderOut(nil) }
    }

    private func foldUp(then done: @escaping () -> Void) {
        folding?.cancel()
        guard isVisible, fold.isOpen, !Self.still else {
            fold.isOpen = false
            folding = nil
            onFold()
            return done()
        }
        withAnimation(Self.foldUp) { fold.isOpen = false }
        let work = DispatchWorkItem { [weak self] in
            self?.folding = nil
            done()
        }
        folding = work
        onFold()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.foldTime, execute: work)
    }

    private static var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override func cancelOperation(_ sender: Any?) { close() }

    /// There is no File menu to find Command-W in.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The page has its final layout from the first moment. Only the black shape over it grows and shrinks.
struct SettingsIsland<Page: View>: View {
    @ObservedObject var fold: SettingsWindow.Fold
    @ViewBuilder let page: () -> Page
    @State private var height: CGFloat = 0

    private var isAttached: Bool { fold.notch.map { !$0.isPill } ?? false }
    private var closed: CGSize { CGSize(width: fold.notch?.compactWidth(live: fold.isLive) ?? 150, height: fold.notch?.strip ?? HUDStyle.compactHeight) }

    var body: some View {
        let isOpen = fold.isOpen && height > 0, size = isOpen ? CGSize(width: ConnectView.width, height: height) : closed
        let shape = IslandShape(attached: isAttached, radius: isOpen ? 28 : fold.notch?.radius ?? HUDStyle.compactHeight / 2)
        page()
            .frame(width: ConnectView.width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { new in
                // A step that opens or folds takes the island with it.
                if height == 0 { height = new } else { withAnimation(IslandMotion.open) { height = new } }
            }
            .opacity(isOpen ? 1 : 0)
            .animation(isOpen ? .easeOut(duration: 0.24).delay(0.1) : .easeOut(duration: 0.12), value: isOpen)
            .frame(width: size.width, height: size.height, alignment: .top)
            .padding(.horizontal, isAttached ? IslandShape.flare : 0)
            .clipShape(shape)
            .background { shape.fill(.black).shadow(color: .black.opacity(isOpen ? 0.4 : 0), radius: 12, y: 6) }
            .overlay { if !isAttached { shape.stroke(HUDStyle.rule, lineWidth: 1) } }
            .padding(.top, fold.notch?.gap ?? 0)
            .allowsHitTesting(isOpen)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.colorScheme, .dark)
    }
}

/// Header, page and footer below each other. When they do not fit, the page in the middle is the one that scrolls.
struct ScrollingMiddle: Layout {
    var room: CGFloat

    private func heights(_ views: Subviews, _ width: CGFloat?) -> [CGFloat] {
        var heights = views.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let over = heights.reduce(0, +) - room
        if over > 0, heights.count == 3 { heights[1] = max(120, heights[1] - over) }
        return heights
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? ConnectView.width, height: heights(subviews, proposal.width).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (view, height) in zip(subviews, heights(subviews, bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
        }
    }
}
