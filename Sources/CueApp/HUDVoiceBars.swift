import SwiftUI

/// Smooth exponential attack/release and per-bar organic envelope for the voice bars.
enum HUDWaveformMotion {
    static let attackTimeConstant: Double = 0.07
    static let releaseTimeConstant: Double = 0.18
    static let settleDurationNanoseconds: UInt64 = 800_000_000

    static func settle(from start: Double, to target: Double, elapsed: Double, timeConstant: Double) -> Double {
        guard elapsed > 0 else { return start }
        return target + (start - target) * exp(-elapsed / timeConstant)
    }

    /// 0...1 envelope for one bar. Two sines with golden-ratio frequency spread keep neighbors out of lockstep.
    static func envelope(bar: Int, time: Double) -> Double {
        let index = Double(bar)
        let slowFrequency = 0.8 + 0.45 * (index * 0.618_034).truncatingRemainder(dividingBy: 1)
        let fastFrequency = 1.7 + 0.8 * (index * 0.414_214).truncatingRemainder(dividingBy: 1)
        let slow = sin(2 * .pi * slowFrequency * time + index * 2.399_963)
        let fast = sin(2 * .pi * fastFrequency * time + index * 1.3)
        return 0.5 + 0.5 * (0.7 * slow + 0.3 * fast)
    }
}

/// Four animated voice bars driven by the microphone RMS level. While listening in silence they breathe
/// softly; while muted they rest as 2-point dots.
struct HUDVoiceBars: View {
    static let peaks: [CGFloat] = [12, 6, 8, 4]
    static let restHeight: CGFloat = 2
    static let minimumOpenHeight: CGFloat = 3
    static let breathingAmplitude: CGFloat = 0.8

    let level: Double
    var listening: Bool = true
    var tint: Color = Theme.accent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var riseStart: Double = 0
    @State private var riseTarget: Double = 0
    @State private var riseChangedAt: TimeInterval = 0
    @State private var presenceStart: Double = 0
    @State private var presenceTarget: Double = 0
    @State private var presenceChangedAt: TimeInterval = 0
    @State private var isSettling = false
    @State private var settleTask: Task<Void, Never>?

    /// Maps an RMS reading (0...1) into a 0...1 bar opening above the quiet floor.
    static func rise(_ level: Double) -> CGFloat {
        guard level.isFinite else { return 0 }
        return CGFloat(min(1, max(0, (level - 0.012) / 0.12)))
    }

    static func height(bar index: Int, rise: CGFloat, envelope: CGFloat, presence: CGFloat) -> CGFloat {
        let reach = peaks[index] * 1.5
        let breathing = presence * (1 - rise) * breathingAmplitude * envelope
        let open = (0.3 + 0.7 * envelope) * (reach - minimumOpenHeight)
        let speaking = rise * (minimumOpenHeight - restHeight + open)
        return restHeight + breathing + speaking
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !listening && !isSettling)) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            let phase = now.truncatingRemainder(dividingBy: 3_600)
            let rise = CGFloat(riseValue(at: now))
            let presence = CGFloat(presenceValue(at: now))
            HStack(spacing: 4) {
                ForEach(Self.peaks.indices, id: \.self) { index in
                    let envelope = reduceMotion ? 0.6 : HUDWaveformMotion.envelope(bar: index, time: phase)
                    Capsule()
                        .fill(listening ? tint : Color.primary.opacity(0.28))
                        .frame(
                            width: 2,
                            height: Self.height(
                                bar: index,
                                rise: rise,
                                envelope: CGFloat(envelope),
                                presence: reduceMotion ? 0 : presence
                            )
                        )
                }
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
        .onAppear {
            let now = Date().timeIntervalSinceReferenceDate
            let initialRise = listening ? Double(Self.rise(level)) : 0
            let initialPresence = listening ? 1.0 : 0.0
            riseStart = initialRise
            riseTarget = initialRise
            riseChangedAt = now
            presenceStart = initialPresence
            presenceTarget = initialPresence
            presenceChangedAt = now
        }
        .onChange(of: level) { _, value in
            let now = Date().timeIntervalSinceReferenceDate
            riseStart = riseValue(at: now)
            riseTarget = listening ? Double(Self.rise(value)) : 0
            riseChangedAt = now
        }
        .onChange(of: listening) { _, value in
            let now = Date().timeIntervalSinceReferenceDate
            settleTask?.cancel()
            if value {
                isSettling = false
                set(rise: Double(Self.rise(level)), presence: 1, at: now)
            } else {
                isSettling = true
                set(rise: 0, presence: 0, at: now)
                settleTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: HUDWaveformMotion.settleDurationNanoseconds)
                    guard !Task.isCancelled else { return }
                    isSettling = false
                }
            }
        }
        .onDisappear { settleTask?.cancel() }
    }

    private func riseValue(at time: TimeInterval) -> Double {
        let constant = riseTarget >= riseStart
            ? HUDWaveformMotion.attackTimeConstant : HUDWaveformMotion.releaseTimeConstant
        return HUDWaveformMotion.settle(from: riseStart, to: riseTarget, elapsed: time - riseChangedAt, timeConstant: constant)
    }

    private func presenceValue(at time: TimeInterval) -> Double {
        HUDWaveformMotion.settle(
            from: presenceStart,
            to: presenceTarget,
            elapsed: time - presenceChangedAt,
            timeConstant: HUDWaveformMotion.releaseTimeConstant
        )
    }

    private func set(rise: Double, presence: Double, at time: TimeInterval) {
        riseStart = riseValue(at: time)
        riseTarget = rise
        riseChangedAt = time
        presenceStart = presenceValue(at: time)
        presenceTarget = presence
        presenceChangedAt = time
    }
}

/// Four marquee dots in the voice bars' slot while the agent is starting, thinking, or working.
struct HUDLoadingDots: View {
    static let dotSize: CGFloat = 3
    var tint: Color = Theme.accent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func litDot(head: Double) -> Int {
        Int(head.rounded(.down)) % 4
    }

    var body: some View {
        Group {
            if reduceMotion {
                dots(lit: nil)
            } else {
                TimelineView(.periodic(from: Date(timeIntervalSinceReferenceDate: 0.01), by: 0.25)) { context in
                    let time = context.date.timeIntervalSinceReferenceDate
                    dots(lit: Self.litDot(head: time.truncatingRemainder(dividingBy: 1) * 4))
                }
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }

    private func dots(lit: Int?) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<4, id: \.self) { index in
                Circle()
                    .fill(index == lit ? tint : Color.primary.opacity(0.24))
                    .frame(width: Self.dotSize, height: Self.dotSize)
            }
        }
    }
}

/// The bars with the level of the microphone. The only view that is drawn again for each piece of sound.
struct MeteredBars: View {
    @ObservedObject var meter: AudioMeter
    let listening: Bool
    let tint: Color

    var body: some View { HUDVoiceBars(level: listening ? meter.level : 0, listening: listening, tint: tint) }
}
