import Foundation

/// The key to hold for talking. Pressed twice it turns hands-free on or off.
public enum TalkKey {
    /// Right Command, as `kVK_RightCommand`.
    public static let keyCode: Int64 = 54
    public static let name = "Right Command"
    /// Let go sooner, it was a tap and nothing was said.
    public static let holdAfter: TimeInterval = 0.2
    /// The longest time from the end of one tap to the start of the next that makes them two taps in a row.
    public static let doubleWithin: TimeInterval = 0.3
}
