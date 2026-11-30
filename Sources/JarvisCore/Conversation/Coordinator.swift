import Foundation
import Observation

public enum JarvisState: Equatable, Sendable { case idle, listening, thinking, speaking }

public struct PendingConfirmation: Equatable, Sendable {
    public let request: PermissionRequest
    public let summary: String

    public init(request: PermissionRequest, summary: String) {
        self.request = request
        self.summary = summary
    }
}

/// Ties push-to-talk input, the Claude brain, speech output and the chat UI together.
///
/// A turn starts when a message is sent and ends at `.turnFinished` / `.processExited`. Sends made
/// while a turn is running pass straight to the brain (Claude Code queues them); their voice flag
/// is queued and picked up when the next turn's first event arrives. `state` is always derived
/// from the facts (recording, speaker busy, turn running) so it can never get stuck.
@MainActor @Observable
public final class Coordinator {
    public private(set) var state: JarvisState = .idle
    public private(set) var messages: [ChatMessage]
    public private(set) var partialTranscript = ""
    public private(set) var pending: PendingConfirmation?

    static let setupLine = "Claude Code isn't set up, sir. Install it and sign in. See README."
    static let signInLine = "Claude Code isn't signed in, sir. Run claude in Terminal and log in."
    static let droppedLine = "Connection to Claude dropped, sir. I'll reconnect on your next request."
    static let deniedLine = "I can't hear you, sir. Allow Microphone and Speech Recognition for Jarvis in System Settings › Privacy & Security."
    static let unavailableLine = "Speech recognition isn't available on this Mac, sir."
    static let reaskLine = "I didn't catch that, sir. Yes or no?"
    static let errorLine = "Claude reported an error, sir. Details are in the chat."
    private static let authMarkers = [
        "/login", "not logged in", "log in", "invalid api key", "authentication_error", "authentication failed",
    ]

    /// True while push-to-talk is held or the current (or just-finished, still speaking) turn is a
    /// voice turn. The HUD shows only for these.
    public var isVoiceTurn: Bool { recording || turnIsVoice }

    @ObservationIgnored private var brain: Brain?
    @ObservationIgnored private var speaker: Speaker
    private let listener: Listener
    private let store: ChatStore

    private var recording = false
    @ObservationIgnored private var listenID = 0
    @ObservationIgnored private var turnActive = false
    private var turnIsVoice = false
    /// Settings changes made mid-turn, applied when the next turn starts.
    @ObservationIgnored private var nextBrain: Brain??
    @ObservationIgnored private var nextSpeaker: Speaker?
    /// Bumped on every brain swap; events from a replaced brain's stream are ignored.
    @ObservationIgnored private var brainGeneration = 0
    @ObservationIgnored private var queuedVoice: [Bool] = []
    @ObservationIgnored private var splitter = SentenceSplitter()
    @ObservationIgnored private var replyID: UUID?
    @ObservationIgnored private var afterTool = false

    /// `brain == nil` means Claude Code is not installed.
    public init(brain: Brain?, speaker: Speaker, listener: Listener, store: ChatStore) {
        self.brain = brain
        self.speaker = speaker
        self.listener = listener
        self.store = store
        messages = store.load()
        attach(speaker)
        consumeEvents(of: brain)
        if brain == nil && messages.last?.text != Self.setupLine {
            systemMessage(Self.setupLine, speak: false)  // shown at launch, once
        }
    }

    // MARK: Settings

    /// Replaces the voice. Applies now if idle, otherwise once Jarvis is idle again or at the start of
    /// the next turn, whichever comes first, and never while the current voice is still speaking.
    public func setSpeaker(_ newSpeaker: Speaker) {
        if state == .idle {
            nextSpeaker = nil
            swapSpeaker(newSpeaker)
        } else {
            nextSpeaker = newSpeaker
        }
    }

    /// Replaces the brain (e.g. a different model). Applies now if idle, otherwise when the next turn starts.
    public func setBrain(_ newBrain: Brain?) {
        if state == .idle && queuedVoice.isEmpty {
            nextBrain = nil
            swapBrain(newBrain)
        } else {
            nextBrain = .some(newBrain)
        }
    }

    private func attach(_ speaker: Speaker) {
        speaker.onIdle = { [weak self] in
            guard let self else { return }
            self.updateState()
            if self.state == .idle { self.applyDeferredSpeaker() }
        }
    }

    private func swapSpeaker(_ newSpeaker: Speaker) {
        speaker.stopAll()
        speaker.onIdle = nil
        speaker = newSpeaker
        attach(newSpeaker)
        updateState()
    }

    private func swapBrain(_ newBrain: Brain?) {
        brain = newBrain
        consumeEvents(of: newBrain)
    }

    /// Starts the one long-lived consumer of a brain's stream; never cancelled. It captures only the
    /// stream, so it ends when the brain is released and finishes its stream.
    private func consumeEvents(of brain: Brain?) {
        brainGeneration += 1
        guard let events = brain?.events else { return }
        let generation = brainGeneration
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if self.brainGeneration == generation { self.handle(event) }
            }
        }
    }

    /// Applies a deferred voice change, but only once the current speaker is silent, so a reply
    /// still playing is never cut off.
    private func applyDeferredSpeaker() {
        guard let newSpeaker = nextSpeaker, !speaker.isSpeaking else { return }
        nextSpeaker = nil
        swapSpeaker(newSpeaker)
    }

    /// Applies settings changes deferred while a turn was running.
    private func applyDeferredSettings() {
        applyDeferredSpeaker()
        if let newBrain = nextBrain {
            nextBrain = nil
            swapBrain(newBrain)
        }
    }

    // MARK: Input

    /// Chat input: the reply is shown but not spoken.
    public func sendText(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        append(.user, text)
        send(text, voice: false)
    }

    /// Stops any speech and starts listening.
    public func hotkeyDown() async {
        guard !recording else { return }
        if speaker.isSpeaking { speaker.stopAll() }  // stopAll does not fire onIdle; updateState below
        // Talking over the reply mutes the rest of it, unless this press answers a confirmation.
        if pending == nil { turnIsVoice = false }
        recording = true
        listenID += 1
        let id = listenID
        partialTranscript = ""
        updateState()
        do {
            try await listener.start { [weak self] partial in
                guard let self, self.recording, self.listenID == id else { return }
                self.partialTranscript = partial
            }
        } catch {
            // May arrive after hotkeyUp already stopped the listener (released during a permission prompt).
            if listenID == id { recording = false }
            systemMessage(Self.line(for: error), speak: false)
        }
        updateState()
    }

    /// Stops listening and routes the transcript: to the pending confirmation if any, else to the brain.
    public func hotkeyUp() async {
        guard recording else { return }
        recording = false
        updateState()
        let text = await listener.stop().trimmingCharacters(in: .whitespacesAndNewlines)
        partialTranscript = ""
        if pending != nil {
            guard !text.isEmpty else { return updateState() }  // nothing heard: keep waiting
            append(.user, text)
            switch ConfirmationParser.parse(text) {
            case .yes: resolvePending(true)
            case .no: resolvePending(false)
            case .unclear: speaker.enqueue(Self.reaskLine)
            }
        } else if !text.isEmpty {
            append(.user, text)
            send(text, voice: true)
        }
        updateState()
    }

    /// Answers the pending permission request (from the confirm card or a spoken yes/no).
    public func resolvePending(_ approve: Bool) {
        guard let request = pending?.request else { return }
        pending = nil
        brain?.respond(to: request.requestID, with: approve
            ? .allow(updatedInput: request.input)
            : .deny(message: "User declined."))
        updateState()
    }

    public func newConversation() {
        brain?.newConversation()  // drops queued sends without emitting events
        speaker.stopAll()
        turnActive = false
        queuedVoice = []
        pending = nil
        splitter = SentenceSplitter()
        replyID = nil
        messages = []
        store.save(messages)
        updateState()
    }

    // MARK: Turns

    private func send(_ text: String, voice: Bool) {
        if !turnActive && queuedVoice.isEmpty { applyDeferredSettings() }
        guard let brain else { return systemMessage(Self.setupLine, speak: voice) }
        do {
            try brain.send(text)
        } catch {
            return systemMessage(Self.setupLine, speak: voice)
        }
        if turnActive { queuedVoice.append(voice) } else { beginTurn(voice: voice) }
        updateState()
    }

    private func beginTurn(voice: Bool) {
        turnActive = true
        turnIsVoice = voice
        splitter = SentenceSplitter()
        replyID = nil
        afterTool = false
    }

    /// Events of a queued send start its turn implicitly.
    private func ensureTurn() {
        guard !turnActive else { return }
        beginTurn(voice: queuedVoice.isEmpty ? false : queuedVoice.removeFirst())
    }

    private func handle(_ event: ClaudeEvent) {
        switch event {
        case .sessionStarted:
            break  // re-sent every turn
        case .textDelta(let text):
            ensureTurn()
            appendReply(text)
            if turnIsVoice {
                splitter.feed(afterTool ? " " + text : text).forEach(speaker.enqueue)
            }
            afterTool = false
        case .toolUse(_, let name, _):
            ensureTurn()
            append(.tool, "Using \(name)…")
            replyID = nil
            afterTool = true
        case .permissionRequest(let request):
            ensureTurn()
            if !PermissionPolicy.needsConfirmation(request) {
                brain?.respond(to: request.requestID, with: .allow(updatedInput: request.input))
            } else {
                let summary = PermissionPolicy.summary(request)
                pending = PendingConfirmation(request: request, summary: summary)
                if turnIsVoice { speaker.enqueue("\(summary). Shall I proceed, sir?") }
            }
        case .turnFinished(let isError, let result):
            finishTurn(isError: isError, result: result)
        case .processExited:
            if turnActive { systemMessage(Self.droppedLine, speak: turnIsVoice) }
            turnActive = false
            queuedVoice = []
            pending = nil
            replyID = nil
        }
        updateState()
    }

    private func finishTurn(isError: Bool, result: String?) {
        if !turnActive && !queuedVoice.isEmpty { ensureTurn() }  // a queued send that failed before any output
        let voice = turnActive && turnIsVoice
        if voice { splitter.finish().forEach(speaker.enqueue) }
        turnActive = false
        pending = nil
        replyID = nil
        if isError, let result {  // isError with no result = interrupt or dropped queued send: silent
            let lower = result.lowercased()
            let auth = Self.authMarkers.contains { lower.contains($0) }
            if auth {
                systemMessage(Self.signInLine, speak: voice)
            } else {
                systemMessage(result, speak: false)
                if voice { speaker.enqueue(Self.errorLine) }
            }
        } else {
            store.save(messages)
        }
    }

    // MARK: Helpers

    private func updateState() {
        state = recording ? .listening
            : speaker.isSpeaking ? .speaking
            : turnActive ? .thinking
            : .idle
    }

    private func append(_ role: ChatMessage.Role, _ text: String) {
        messages.append(ChatMessage(role: role, text: text))
    }

    private func appendReply(_ text: String) {
        if let id = replyID, let i = messages.lastIndex(where: { $0.id == id }) {
            messages[i].text += text
        } else {
            append(.jarvis, text)
            replyID = messages.last?.id
        }
    }

    private func systemMessage(_ text: String, speak: Bool) {
        append(.system, text)
        if speak { speaker.enqueue(text) }
        store.save(messages)
        updateState()
    }

    private static func line(for error: Error) -> String {
        switch error as? ListenerError {
        case .micDenied?, .speechDenied?: deniedLine
        default: unavailableLine
        }
    }
}
