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

public enum ListenerError: Error, Equatable {
    case micDenied, speechDenied, unavailable
}

/// Push-to-talk speech recognizer.
@MainActor
public protocol Listener: AnyObject {
    /// Starts recording and transcribing. `onPartial` receives the running transcript.
    func start(onPartial: @escaping @MainActor (String) -> Void) async throws
    /// Stops recording and returns the final transcript ("" if nothing).
    func stop() async -> String
}
