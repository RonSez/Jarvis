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

public enum BrainError: Error, Equatable {
    /// The `claude` executable could not be launched.
    case notInstalled
}

/// A conversational backend (the `claude` CLI). `events` is a single stream that lives as long
/// as the brain itself, across process restarts. Consume it from one long-lived task and do not
/// cancel that task: cancelling an `AsyncStream` consumer finishes the stream.
@MainActor
public protocol Brain: AnyObject {
    var events: AsyncStream<ClaudeEvent> { get }
    /// Sends a user turn, starting (or resuming) the backend process if needed.
    func send(_ text: String) throws
    func respond(to requestID: String, with decision: PermissionDecision)
    /// Aborts the current turn; the backend keeps running.
    func interrupt()
    /// Forgets the session and starts a fresh conversation.
    func newConversation()
}
