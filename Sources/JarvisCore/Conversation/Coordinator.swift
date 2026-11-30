import Foundation
import Observation

public enum JarvisState: Equatable, Sendable { case idle, listening, thinking, speaking }

public struct PendingConfirmation: Equatable, Sendable {
    public let request: PermissionRequest
    /// Short phrase for speech and the HUD.
    public let summary: String
    /// The exact command / path / input, for the confirmation card.
    public let detail: String

    public init(request: PermissionRequest, summary: String, detail: String) {
        self.request = request
        self.summary = summary
        self.detail = detail
    }

    public init(_ request: PermissionRequest) {
        self.init(request: request, summary: PermissionPolicy.summary(request),
                  detail: PermissionPolicy.detail(request))
    }
}

/// A system line (setup, sign-in, mic denied, …) produced during a voice interaction, for the HUD.
public struct HUDNotice: Equatable, Sendable {
    public let id = UUID()
    public let text: String
}

/// Ties push-to-talk input, the Claude brain, speech output and the chat UI together.
///
/// Every send is answered by exactly one `.turnFinished` (verified against the CLI, see
/// docs/superpowers/notes/claude-stream-protocol.md). Sends made while a turn is running pass
/// straight to the brain (Claude Code queues them) and wait in `outstanding`; the next one becomes
/// the current turn when the previous result arrives. If the CLI ever folds a queued send into the
/// running turn, no further events come: after `queuedSendGrace` of silence the leftover entries
/// are dropped, so settings changes waiting for idle can't be blocked forever.
/// `state` is always derived from the facts (recording, speaker busy, sends outstanding).
@MainActor @Observable
public final class Coordinator {
    public private(set) var state: JarvisState = .idle
    public private(set) var messages: [ChatMessage]
    public private(set) var partialTranscript = ""
    /// Permission requests waiting for an answer, oldest first. Claude may ask several at once.
    public private(set) var confirmations: [PendingConfirmation] = []
    /// The request being asked about now (the card and spoken yes/no answer this one).
    public var pending: PendingConfirmation? { confirmations.first }
    /// Latest system line of the current voice interaction, shown on the HUD.
    public private(set) var hudNotice: HUDNotice?

    static let setupLine = "Claude Code isn't set up, sir. Install it and sign in. See README."
    static let signInLine = "Claude Code isn't signed in, sir. Run claude in Terminal and log in."
    static let droppedLine = "Connection to Claude dropped, sir. I'll reconnect on your next request."
    static let deniedLine = "I can't hear you, sir. Allow Microphone and Speech Recognition for Jarvis in System Settings › Privacy & Security."
    static let unavailableLine = "Speech recognition isn't available on this Mac, sir."
    static let reaskLine = "I didn't catch that, sir. Yes or no?"
    static let errorLine = "Claude reported an error, sir. Details are in the chat."
    private static let authMarkers = [
        "/login", "not logged in", "please log in", "invalid api key", "authentication_error", "authentication failed",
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
    /// Voice flags of sends not yet answered by a result, oldest (the current turn) first.
    @ObservationIgnored private var outstanding: [Bool] = []
    private var turnActive: Bool { !outstanding.isEmpty }
    private var turnIsVoice = false
    /// Settings changes made mid-turn, applied when the next turn starts.
    @ObservationIgnored private var nextBrain: Brain??
    @ObservationIgnored private var nextSpeaker: Speaker?
    /// Bumped on every brain swap; events from a replaced brain's stream are ignored.
    @ObservationIgnored private var brainGeneration = 0
    /// `newConversation()` calls whose `.conversationReset` marker hasn't arrived yet; events
    /// are dropped meanwhile (they belong to the abandoned conversation).
    @ObservationIgnored private var resetsOutstanding = 0
    /// Counts handled events; lets the queued-send check see whether anything arrived.
    @ObservationIgnored private var eventCount = 0
    @ObservationIgnored private let queuedSendGrace: Duration
    @ObservationIgnored private var splitter = SentenceSplitter()
    @ObservationIgnored private var replyID: UUID?

    /// `brain == nil` means Claude Code is not installed.
    public init(brain: Brain?, speaker: Speaker, listener: Listener, store: ChatStore,
                queuedSendGrace: Duration = .seconds(5)) {
        self.brain = brain
        self.queuedSendGrace = queuedSendGrace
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
        if state == .idle && !turnActive {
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
        resetsOutstanding = 0  // the new brain's stream holds nothing stale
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
        hudNotice = nil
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
            systemMessage(Self.line(for: error), speak: true)  // a voice user may not be looking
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
    /// Answers the oldest pending permission request; the next one (if any) is asked next.
    public func resolvePending(_ approve: Bool) {
        guard let request = pending?.request else { return }
        confirmations.removeFirst()
        brain?.respond(to: request.requestID, with: approve
            ? .allow(updatedInput: request.input)
            : .deny(message: "User declined."))
        if let next = pending, turnIsVoice { ask(next) }
        updateState()
    }

    public func newConversation() {
        if let brain {
            brain.newConversation()  // drops queued sends; marks the end of stale events
            resetsOutstanding += 1
        }
        speaker.stopAll()
        outstanding = []
        confirmations = []
        hudNotice = nil
        splitter = SentenceSplitter()
        replyID = nil
        messages = []
        store.save(messages)
        updateState()
        if state == .idle { applyDeferredSettings() }
    }

    // MARK: Turns

    private func send(_ text: String, voice: Bool) {
        if !turnActive { applyDeferredSettings() }
        guard let brain else { return systemMessage(Self.setupLine, speak: voice) }
        do {
            try brain.send(text)
        } catch {
            return systemMessage(Self.setupLine, speak: voice)
        }
        outstanding.append(voice)
        if outstanding.count == 1 { beginTurn(voice: voice) }
        updateState()
    }

    private func beginTurn(voice: Bool) {
        turnIsVoice = voice
        if voice { hudNotice = nil }
        splitter = SentenceSplitter()
        replyID = nil
    }

    /// Output with no send outstanding (e.g. after the queued-send check gave up on one) still
    /// gets a turn, so its result ends it cleanly.
    private func ensureTurn() {
        guard !turnActive else { return }
        outstanding = [false]
        beginTurn(voice: false)
    }

    private func ask(_ confirmation: PendingConfirmation) {
        speaker.enqueue("\(confirmation.summary). Shall I proceed, sir?")
    }

    private func handle(_ event: ClaudeEvent) {
        if case .conversationReset = event {
            resetsOutstanding = max(0, resetsOutstanding - 1)
            return
        }
        guard resetsOutstanding == 0 else { return }  // from the conversation that was just cleared
        eventCount += 1
        switch event {
        case .sessionStarted, .conversationReset:
            break  // sessionStarted is re-sent every turn
        case .textDelta(let text):
            ensureTurn()
            appendReply(text)
            if turnIsVoice { splitter.feed(text).forEach(speaker.enqueue) }
        case .toolUse(_, let name, _):
            ensureTurn()
            append(.tool, "Using \(name)…")
            replyID = nil
            // Speak what was said before the tool, then give the next text block its own spoken
            // first paragraph (a blank line in the narration must not mute the answer).
            if turnIsVoice { splitter.finish().forEach(speaker.enqueue) }
            splitter = SentenceSplitter()
        case .permissionRequest(let request):
            ensureTurn()
            if !PermissionPolicy.needsConfirmation(request) {
                brain?.respond(to: request.requestID, with: .allow(updatedInput: request.input))
            } else {
                let confirmation = PendingConfirmation(request)
                confirmations.append(confirmation)
                if confirmations.count == 1 && turnIsVoice { ask(confirmation) }
            }
        case .turnFinished(let isError, let result):
            finishTurn(isError: isError, result: result)
        case .processExited:
            if turnActive { systemMessage(Self.droppedLine, speak: turnIsVoice) }
            outstanding = []
            confirmations = []
            replyID = nil
        }
        updateState()
    }

    private func finishTurn(isError: Bool, result: String?) {
        ensureTurn()
        let voice = turnIsVoice
        if voice { splitter.finish().forEach(speaker.enqueue) }
        outstanding.removeFirst()
        confirmations = []
        replyID = nil
        defer {
            if let next = outstanding.first {
                beginTurn(voice: next)
                checkQueuedSendsArrive()
            }
        }
        if isError, let result {  // isError with no result = interrupt or dropped queued send: silent
            let lower = result.lowercased()
            let auth = Self.authMarkers.contains { lower.contains($0) }
            if auth {
                systemMessage(Self.signInLine, speak: voice)
            } else {
                systemMessage(result, speak: false)
                if voice {
                    speaker.enqueue(Self.errorLine)
                    hudNotice = HUDNotice(text: Self.errorLine)
                }
            }
        } else {
            store.save(messages)
        }
    }

    /// Self-healing for the "one send, one result" bookkeeping: if nothing at all arrives for
    /// the next queued send within `queuedSendGrace`, assume the CLI answered it as part of the
    /// previous turn and stop waiting for it.
    private func checkQueuedSendsArrive() {
        let mark = eventCount
        let grace = queuedSendGrace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self, self.eventCount == mark, self.turnActive else { return }
            self.outstanding = []
            self.replyID = nil
            self.updateState()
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
        if speak {
            speaker.enqueue(text)
            hudNotice = HUDNotice(text: text)
        }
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
