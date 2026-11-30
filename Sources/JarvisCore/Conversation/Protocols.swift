import Foundation

/// Speaks reply sentences one after another.
@MainActor
public protocol Speaker: AnyObject {
    func enqueue(_ sentence: String)
    /// Clears the queue and stops playback immediately. Does not fire `onIdle`.
    func stopAll()
    var isSpeaking: Bool { get }
    /// Fires when the queue drains after speaking.
    var onIdle: (@MainActor () -> Void)? { get set }
}
