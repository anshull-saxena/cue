import CoreGraphics
import Foundation
import SkySteerCore

public enum ProviderFactory {
    /// Builds the client for the provider the user chose. Throws before any network use when the
    /// configuration is incomplete or unsafe (missing key, plain HTTP to a remote host, ...).
    public static func make(_ config: ProviderConfig) throws -> any ModelClient {
        try make(config, transport: nil)
    }

    public static func make(_ config: ProviderConfig, transport: (any HTTPTransport)?) throws -> any ModelClient {
        switch config.kind {
        case .openai: return try OpenAIResponsesClient(config: config, transport: transport)
        case .gemini: return try GeminiClient(config: config, transport: transport)
        case .anthropic: return try AnthropicClient(config: config, transport: transport)
        case .compatible: return try OpenAICompatibleClient(config: config, transport: transport)
        }
    }

    /// Asks the model for one click on a synthetic picture with a marker at a random place and
    /// checks the syntax and coordinates of the answer. A model that cannot see fails here instead
    /// of clicking blindly later. This is a connection check, not a benchmark.
    public static func checkVision(_ config: ProviderConfig) async throws {
        try await checkVision(config, transport: nil)
    }

    public static func checkVision(_ config: ProviderConfig, transport: (any HTTPTransport)?,
                                   marker: VisionMarker = .random()) async throws {
        let client = try make(config, transport: transport)
        try await checkVision(client: client, marker: marker)
    }

    public static func checkVision(client: any ModelClient, marker: VisionMarker, timeout: TimeInterval = 60) async throws {
        let request = marker.request()
        let stream = client.stream(request)
        let reply = try await collectText(stream, timeout: timeout)
        guard let line = reply.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else {
            throw ProviderError.visionCheckFailed("the reply was empty")
        }
        switch CommandParser.parse(line) {
        case .failure:
            throw ProviderError.visionCheckFailed("the reply was not a valid command")
        case .success(let command):
            guard case let .click(point, count, _) = command, count == 1 else {
                throw ProviderError.visionCheckFailed("the reply was not a single click")
            }
            guard marker.accepts(point) else { throw ProviderError.visionCheckFailed("the click missed the marker") }
        }
    }

    /// Reads a whole reply as text. Truncation and stream errors fail the read.
    static func collectText(_ stream: ModelStream, timeout: TimeInterval) async throws -> String {
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0.01) * 1_000_000_000))
            if !Task.isCancelled { stream.cancel() }
        }
        defer { watchdog.cancel() }
        var text = ""
        do {
            for try await event in stream.events {
                switch event {
                case .delta(let d): text += d
                case .completed: return text
                case .truncated: throw ProviderError.visionCheckFailed("the reply was cut off")
                }
            }
        } catch ProviderError.cancelled where !Task.isCancelled {
            throw ProviderError.timeout
        }
        throw ProviderError.streamEnded
    }
}

/// A synthetic test picture: white background, one red square with a black border.
public struct VisionMarker: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let center: CGPoint
    public let side: Int

    public init(width: Int = 640, height: Int = 400, center: CGPoint, side: Int = 36) {
        self.width = width
        self.height = height
        self.center = center
        self.side = side
    }

    public static func random(width: Int = 640, height: Int = 400, side: Int = 36) -> VisionMarker {
        let margin = side
        let x = Int.random(in: margin...(width - margin))
        let y = Int.random(in: margin...(height - margin))
        return VisionMarker(width: width, height: height, center: CGPoint(x: x, y: y), side: side)
    }

    public static let task = "Click the center of the red square."

    /// Clicks within the square plus a small margin pass.
    public func accepts(_ point: CGPoint) -> Bool {
        let reach = CGFloat(side) / 2 + 8
        return abs(point.x - center.x) <= reach && abs(point.y - center.y) <= reach
    }

    public func frame(id: Int = 1) -> Frame {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let half = side / 2
        let x0 = Int(center.x) - half, y0 = Int(center.y) - half
        for y in max(0, y0)..<min(height, y0 + side) {
            for x in max(0, x0)..<min(width, x0 + side) {
                let border = x - x0 < 3 || y - y0 < 3 || x0 + side - 1 - x < 3 || y0 + side - 1 - y < 3
                let i = (y * width + x) * 4
                // BGRA
                pixels[i] = 0
                pixels[i + 1] = 0
                pixels[i + 2] = border ? 0 : 230
                pixels[i + 3] = 255
            }
        }
        return Frame(id: id, width: width, height: height, pixels: pixels, capturedAt: labNow())
    }

    public func request() -> TurnRequest {
        let scene = DesktopScene(windows: [], focus: Focus(app: "dev.skysteer.visioncheck", windowID: nil))
        return TurnRequest(turn: 1, instructions: [Self.task], results: [],
                           observation: Observation(frame: frame(), scene: scene))
    }
}
