import Foundation
import Testing
@testable import JarvisCore

// MARK: - Fakes

@MainActor
final class FakeBrain: Brain {
    struct Response: Equatable {
        let id: String
        let decision: PermissionDecision
    }

    let events: AsyncStream<ClaudeEvent>
    private let continuation: AsyncStream<ClaudeEvent>.Continuation
    var sent: [String] = []
    var responses: [Response] = []
    var interruptCalls = 0
    var newConversationCalls = 0
    var sendError: BrainError?
    /// Like ClaudeBridge, `newConversation` marks the end of the old conversation's events.
    var emitsReset = true

    init() {
        (events, continuation) = AsyncStream.makeStream(of: ClaudeEvent.self)
    }

    func emit(_ events: ClaudeEvent...) { events.forEach { continuation.yield($0) } }

    func send(_ text: String) throws {
        if let sendError { throw sendError }
        sent.append(text)
    }
    func respond(to requestID: String, with decision: PermissionDecision) {
        responses.append(Response(id: requestID, decision: decision))
    }
    func interrupt() { interruptCalls += 1 }
    func newConversation() {
        newConversationCalls += 1
        if emitsReset { continuation.yield(.conversationReset) }
    }
}

@MainActor
final class FakeSpeaker: Speaker {
    var spoken: [String] = []
    var stopAllCalls = 0
    var isSpeaking = false
    var onIdle: (@MainActor () -> Void)?

    func enqueue(_ sentence: String) {
        spoken.append(sentence)
        isSpeaking = true
    }
    func stopAll() {
        stopAllCalls += 1
        isSpeaking = false
    }
    /// Simulates the queue draining.
    func drain() {
        isSpeaking = false
        onIdle?()
    }
}

@MainActor
final class FakeListener: Listener {
    var transcript = ""
    var startError: ListenerError?
    /// When set, `start` suspends until `releaseStart()`.
    var holdStart = false
    private var held: CheckedContinuation<Void, Never>?
    var startCalls = 0
    var stopCalls = 0

    func start(onPartial: @escaping @MainActor (String) -> Void) async throws {
        startCalls += 1
        if holdStart { await withCheckedContinuation { held = $0 } }
        if let startError { throw startError }
        onPartial(transcript)
    }
    func stop() async -> String {
        stopCalls += 1
        return transcript
    }
    var isStartPending: Bool { held != nil }
    func releaseStart() {
        held?.resume()
        held = nil
    }
}

// MARK: - Harness

@MainActor
private struct Harness {
    let brain: FakeBrain?
    let speaker = FakeSpeaker()
    let listener = FakeListener()
    let url: URL
    let store: ChatStore
    let coordinator: Coordinator

    init(installed: Bool = true, queuedSendGrace: Duration = .seconds(5)) {
        brain = installed ? FakeBrain() : nil
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-coord-\(UUID().uuidString)")
            .appendingPathComponent("chat.json")
        store = ChatStore(fileURL: url)
        coordinator = Coordinator(brain: brain, speaker: speaker, listener: listener, store: store,
                                  queuedSendGrace: queuedSendGrace)
    }

    var b: FakeBrain { brain! }

    func voice(_ text: String) async {
        listener.transcript = text
        await coordinator.hotkeyDown()
        await coordinator.hotkeyUp()
    }

    func cleanup() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}


private let writeRequest = PermissionRequest(
    requestID: "req-w", toolName: "Write",
    input: .object(["file_path": .string("/tmp/notes.txt"), "content": .string("x")]))

// MARK: - Tests

@MainActor
@Suite struct CoordinatorTests {
    @Test func textTurnShowsReplyWithoutSpeaking() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        #expect(h.b.sent == ["hi"])
        #expect(h.coordinator.state == .thinking)
        h.b.emit(.sessionStarted(sessionID: "s"), .textDelta("Hello, "), .textDelta("sir."),
                 .turnFinished(isError: false, result: "Hello, sir."))
        #expect(await eventually { h.coordinator.state == .idle })
        #expect(h.coordinator.messages.last?.role == .jarvis)
        #expect(h.coordinator.messages.last?.text == "Hello, sir.")
        #expect(h.coordinator.messages.first?.role == .user)
        #expect(h.speaker.spoken == [])
    }

    @Test func voiceTurnSpeaksSpokenPartOnly() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        #expect(h.b.sent == ["status"])
        h.b.emit(.textDelta("All systems nominal, sir.\n\nDetail: x."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.store.load().count == 2 })  // turnFinished processed (it saves)
        #expect(h.speaker.spoken == ["All systems nominal, sir."])
        #expect(h.coordinator.state == .speaking)
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
    }

    @Test func idleOnlyAfterTurnFinishedAndSpeakerIdle() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        h.b.emit(.textDelta("First, sir. "))
        #expect(await eventually { h.speaker.spoken == ["First, sir."] })
        h.speaker.drain()  // queue drained mid-stream
        #expect(h.coordinator.state == .thinking)
        h.b.emit(.textDelta("Second."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.store.load().count == 2 })  // turnFinished processed (it saves)
        #expect(h.speaker.spoken == ["First, sir.", "Second."])
        #expect(h.coordinator.state == .speaking)
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
    }

    @Test func emptyTranscriptNotSent() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("  ")
        #expect(h.b.sent == [])
        #expect(h.coordinator.state == .idle)
        #expect(h.coordinator.messages.isEmpty)
    }

    @Test func micDeniedShowsMessage() async {
        let h = Harness(); defer { h.cleanup() }
        h.listener.startError = .micDenied
        await h.coordinator.hotkeyDown()
        await h.coordinator.hotkeyUp()
        #expect(h.coordinator.messages.last?.role == .system)
        #expect(h.coordinator.messages.last?.text.contains("System Settings") == true)
        #expect(h.speaker.spoken == [Coordinator.deniedLine])  // a voice user may not be looking
        #expect(h.coordinator.hudNotice?.text == Coordinator.deniedLine)
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
        #expect(h.b.sent == [])
        h.listener.startError = nil
        await h.voice("hello")  // the next press clears the notice
        #expect(h.coordinator.hudNotice == nil)
    }

    @Test func lateStartThrowAfterStopEndsIdleWithMessage() async {
        let h = Harness(); defer { h.cleanup() }
        h.listener.holdStart = true
        h.listener.startError = .speechDenied
        let down = Task { await h.coordinator.hotkeyDown() }
        #expect(await eventually { h.listener.isStartPending })
        #expect(h.coordinator.state == .listening)
        await h.coordinator.hotkeyUp()  // released during the permission prompt; must not deadlock
        #expect(h.listener.stopCalls == 1)
        h.listener.releaseStart()
        await down.value
        #expect(h.coordinator.messages.last?.role == .system)
        #expect(h.coordinator.messages.last?.text.contains("System Settings") == true)
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
        #expect(h.b.sent == [])
    }

    @Test func startReturningAfterStopEndsIdle() async {
        let h = Harness(); defer { h.cleanup() }
        h.listener.holdStart = true
        let down = Task { await h.coordinator.hotkeyDown() }
        #expect(await eventually { h.listener.isStartPending })
        await h.coordinator.hotkeyUp()
        h.listener.releaseStart()
        await down.value
        #expect(h.coordinator.state == .idle)
        #expect(h.coordinator.partialTranscript == "")
    }

    @Test func notInstalledShowsSetup() async {
        let h = Harness(installed: false); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        #expect(h.coordinator.messages.last?.role == .system)
        #expect(h.coordinator.messages.last?.text.contains("isn't set up") == true)
        #expect(h.coordinator.state == .idle)
        #expect(h.speaker.spoken == [])
    }

    @Test func notInstalledVoiceTurnSpeaksSetup() async {
        let h = Harness(installed: false); defer { h.cleanup() }
        await h.voice("hello")
        #expect(h.coordinator.messages.last?.text.contains("isn't set up") == true)
        #expect(h.speaker.spoken.count == 1)
        #expect(h.speaker.spoken.first?.contains("isn't set up") == true)
        #expect(h.coordinator.hudNotice?.text.contains("isn't set up") == true)
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
    }

    @Test func sendThrowingNotInstalledShowsSetup() async {
        let h = Harness(); defer { h.cleanup() }
        h.b.sendError = .notInstalled
        h.coordinator.sendText("hi")
        #expect(h.coordinator.messages.last?.text.contains("isn't set up") == true)
        #expect(h.coordinator.state == .idle)
    }

    @Test func processExitResetsState() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        h.b.emit(.textDelta("Working on"), .processExited(code: 1))
        #expect(await eventually { h.coordinator.messages.last?.text.contains("dropped") == true })
        #expect(h.coordinator.messages.last?.role == .system)
        #expect(h.coordinator.state == .idle)
    }

    @Test func processExitWhenIdleIsSilent() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        h.b.emit(.textDelta("Hi."), .turnFinished(isError: false, result: nil), .processExited(code: 0))
        // Events are handled in order: once this marker shows up, the exit has been handled.
        h.b.emit(.turnFinished(isError: true, result: "marker"))
        #expect(await eventually { h.coordinator.messages.last?.text == "marker" })
        #expect(h.coordinator.messages.map(\.role) == [.user, .jarvis, .system])
        #expect(h.coordinator.state == .idle)
    }

    @Test func errorResultShowsSystemMessage() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        h.b.emit(.turnFinished(isError: true, result: "Overloaded"))
        #expect(await eventually { h.coordinator.state == .idle })
        #expect(h.coordinator.messages.last?.role == .system)
        #expect(h.coordinator.messages.last?.text == "Overloaded")
    }

    @Test func authErrorShowsSignInMessage() async {
        for r in ["Invalid API key · Please run /login", "Not logged in", "Authentication failed", "Please log in"] {
            let h = Harness(); defer { h.cleanup() }
            h.coordinator.sendText("hi")
            h.b.emit(.turnFinished(isError: true, result: r))
            #expect(await eventually { h.coordinator.state == .idle })
            #expect(h.coordinator.messages.last?.role == .system)
            #expect(h.coordinator.messages.last?.text == "Claude Code isn't signed in, sir. Run claude in Terminal and log in.")
        }
    }

    @Test func nonAuthErrorsMentioningLoginAreShownVerbatim() async {
        for r in ["error in login.swift", "authentication module crashed", "Failed to log in to calendar"] {
            let h = Harness(); defer { h.cleanup() }
            h.coordinator.sendText("hi")
            h.b.emit(.turnFinished(isError: true, result: r))
            #expect(await eventually { h.coordinator.state == .idle })
            #expect(h.coordinator.messages.last?.role == .system)
            #expect(h.coordinator.messages.last?.text == r)
        }
    }

    @Test func authErrorMarkers() async {
        for r in ["authentication_error: bad key", "Invalid API key"] {
            let h = Harness(); defer { h.cleanup() }
            h.coordinator.sendText("hi")
            h.b.emit(.turnFinished(isError: true, result: r))
            #expect(await eventually { h.coordinator.state == .idle })
            #expect(h.coordinator.messages.last?.text == "Claude Code isn't signed in, sir. Run claude in Terminal and log in.")
        }
    }

    @Test func voiceTurnErrorSpeaksGenericLine() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        h.b.emit(.turnFinished(isError: true, result: "API Error: 529 overloaded_error {\"type\":\"error\"}"))
        #expect(await eventually { !h.speaker.spoken.isEmpty })
        #expect(h.speaker.spoken == ["Claude reported an error, sir. Details are in the chat."])
        #expect(h.coordinator.messages.last?.text.hasPrefix("API Error: 529") == true)
    }

    @Test func voiceTurnSignInErrorSpoken() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        h.b.emit(.turnFinished(isError: true, result: "Not logged in · Please run /login"))
        #expect(await eventually { !h.speaker.spoken.isEmpty })
        #expect(h.speaker.spoken == ["Claude Code isn't signed in, sir. Run claude in Terminal and log in."])
    }

    @Test func voiceApprovalKeepsReplySpoken() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        await h.voice("go ahead")
        h.b.emit(.textDelta("Done, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.speaker.spoken.last == "Done, sir." })
    }

    @Test func emptyTranscriptWhilePendingIsIgnored() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        let before = h.coordinator.messages
        await h.voice("   ")
        #expect(h.coordinator.pending != nil)
        #expect(h.speaker.spoken == [])
        #expect(h.b.responses == [])
        #expect(h.b.sent == ["write a note"])
        #expect(h.coordinator.messages == before)
        #expect(h.coordinator.state == .thinking)  // the turn is still waiting on the answer
    }

    @Test func spokenAnswerAppearsInChat() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        await h.voice("yes please")
        #expect(h.coordinator.messages.last?.role == .user)
        #expect(h.coordinator.messages.last?.text == "yes please")
    }

    @Test func interruptResultIsSilent() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        h.b.emit(.textDelta("Hel"), .turnFinished(isError: true, result: nil))
        #expect(await eventually { h.coordinator.state == .idle })
        #expect(h.coordinator.messages.map(\.role) == [.user, .jarvis])
    }

    @Test func readOnlyRequestAutoAllowed() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("read it")
        let input = JSONValue.object(["file_path": .string("/tmp/a.txt")])
        h.b.emit(.permissionRequest(PermissionRequest(requestID: "req-r", toolName: "Read", input: input)))
        #expect(await eventually { !h.b.responses.isEmpty })
        #expect(h.b.responses == [.init(id: "req-r", decision: .allow(updatedInput: input))])
        #expect(h.coordinator.pending == nil)
    }

    @Test func toolUseAddsToolMessage() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("look")
        h.b.emit(.toolUse(id: "t1", name: "Grep", input: .object([:])))
        #expect(await eventually { h.coordinator.messages.last?.role == .tool })
        #expect(h.coordinator.messages.last?.text == "Using Grep…")
    }

    @Test func voiceConfirmYes() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        #expect(h.coordinator.pending?.request == writeRequest)
        #expect(h.speaker.spoken.contains { $0.contains("Shall I proceed, sir?") })
        await h.voice("go ahead")
        #expect(h.b.responses == [.init(id: "req-w", decision: .allow(updatedInput: writeRequest.input))])
        #expect(h.coordinator.pending == nil)
        #expect(!h.b.sent.contains("go ahead"))
        #expect(h.b.sent == ["write a note"])
    }

    @Test func voiceConfirmUnclearKeepsPending() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        await h.voice("hmm")
        #expect(h.b.responses == [])
        #expect(h.coordinator.pending != nil)
        #expect(h.speaker.spoken.last == "I didn't catch that, sir. Yes or no?")
        #expect(h.b.sent == ["write a note"])
    }

    @Test func voiceConfirmNo() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        await h.voice("no")
        #expect(h.b.responses == [.init(id: "req-w", decision: .deny(message: "User declined."))])
        #expect(h.coordinator.pending == nil)
    }

    @Test func textTurnConfirmationNotSpoken() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        #expect(h.speaker.spoken == [])
    }

    @Test func cardDeny() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        h.coordinator.resolvePending(false)
        #expect(h.b.responses == [.init(id: "req-w", decision: .deny(message: "User declined."))])
        #expect(h.coordinator.pending == nil)
    }

    @Test func hotkeyInterruptsSpeech() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        h.b.emit(.textDelta("All good, sir. "))
        #expect(await eventually { h.coordinator.state == .speaking })
        await h.coordinator.hotkeyDown()
        #expect(h.speaker.stopAllCalls == 1)
        #expect(h.coordinator.state == .listening)
    }

    @Test func newConversationResetsEverything() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        h.b.emit(.textDelta("On it, sir. "), .permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        h.coordinator.newConversation()
        #expect(h.b.newConversationCalls == 1)
        #expect(h.speaker.stopAllCalls >= 1)
        #expect(h.coordinator.pending == nil)
        #expect(h.coordinator.messages.isEmpty)
        #expect(h.coordinator.state == .idle)
        #expect(h.store.load().isEmpty)
    }

    @Test func messagesPersistedAfterTurn() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("hi")
        h.b.emit(.textDelta("Hello, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.state == .idle })
        #expect(h.store.load().map(\.text) == ["hi", "Hello, sir."])
        let reopened = Coordinator(brain: FakeBrain(), speaker: FakeSpeaker(), listener: FakeListener(), store: h.store)
        #expect(reopened.messages.map(\.text) == ["hi", "Hello, sir."])
    }

    @Test func sendDuringActiveTurnPassesThrough() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("one")
        h.coordinator.sendText("two")
        #expect(h.b.sent == ["one", "two"])
    }

    // MARK: HUD / settings

    @Test func isVoiceTurnTracksVoiceInput() async {
        let h = Harness(); defer { h.cleanup() }
        #expect(!h.coordinator.isVoiceTurn)
        h.listener.holdStart = true
        let down = Task { await h.coordinator.hotkeyDown() }
        #expect(await eventually { h.listener.isStartPending })
        #expect(h.coordinator.isVoiceTurn)  // listening counts as a voice turn
        h.listener.releaseStart()
        await down.value
        h.listener.transcript = "status"
        await h.coordinator.hotkeyUp()
        #expect(h.coordinator.state == .thinking)
        #expect(h.coordinator.isVoiceTurn)
        h.b.emit(.textDelta("Fine, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.state == .speaking })
        #expect(h.coordinator.isVoiceTurn)
        h.speaker.drain()
        h.coordinator.sendText("hi")
        #expect(h.coordinator.state == .thinking)
        #expect(!h.coordinator.isVoiceTurn)
    }

    @Test func setSpeakerWhenIdleAppliesNow() async {
        let h = Harness(); defer { h.cleanup() }
        let next = FakeSpeaker()
        h.coordinator.setSpeaker(next)
        #expect(h.speaker.onIdle == nil)
        await h.voice("status")
        h.b.emit(.textDelta("Fine, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { next.spoken == ["Fine, sir."] })
        #expect(h.speaker.spoken == [])
        #expect(h.coordinator.state == .speaking)
        next.drain()
        #expect(h.coordinator.state == .idle)
    }

    @Test func setSpeakerMidTurnAppliesAtNextTurn() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("one")
        let next = FakeSpeaker()
        h.coordinator.setSpeaker(next)
        h.b.emit(.textDelta("First, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.speaker.spoken == ["First, sir."] })
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
        await h.voice("two")
        h.b.emit(.textDelta("Second, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { next.spoken == ["Second, sir."] })
        #expect(h.speaker.spoken == ["First, sir."])
    }

    @Test func setBrainWhenIdleAppliesNowAndIgnoresOldBrain() async {
        let h = Harness(); defer { h.cleanup() }
        let next = FakeBrain()
        h.coordinator.setBrain(next)
        h.coordinator.sendText("hi")
        #expect(next.sent == ["hi"])
        #expect(h.b.sent == [])
        h.b.emit(.textDelta("stale"))  // the old brain's stream is no longer listened to
        next.emit(.textDelta("Hello, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.state == .idle })
        #expect(h.coordinator.messages.map(\.text) == ["hi", "Hello, sir."])  // handled exactly once
    }

    @Test func setBrainMidTurnAppliesAtNextTurn() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("write a note")
        let next = FakeBrain()
        h.coordinator.setBrain(next)
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        h.coordinator.resolvePending(true)
        #expect(h.b.responses.count == 1)  // the running turn keeps its brain
        h.coordinator.sendText("and another")  // queued during the turn: same brain
        #expect(h.b.sent == ["write a note", "and another"])
        h.b.emit(.textDelta("Done."), .turnFinished(isError: false, result: nil),
                 .textDelta("Again."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.messages.last?.text == "Again." && h.coordinator.state == .idle })
        h.coordinator.sendText("next")
        #expect(next.sent == ["next"])
        #expect(h.b.sent == ["write a note", "and another"])
    }

    @Test func replacedBrainIsReleased() async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-coord-\(UUID().uuidString)").appendingPathComponent("chat.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var old: FakeBrain? = FakeBrain()
        weak let weakOld = old
        let coordinator = Coordinator(brain: old, speaker: FakeSpeaker(), listener: FakeListener(),
                                      store: ChatStore(fileURL: url))
        old = nil
        #expect(weakOld != nil)
        coordinator.setBrain(FakeBrain())
        #expect(weakOld == nil)
    }

    @Test func setBrainNilShowsSetup() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.setBrain(nil)
        h.coordinator.sendText("hi")
        #expect(h.coordinator.messages.last?.text.contains("isn't set up") == true)
        #expect(h.b.sent == [])
    }

    @Test func deferredSpeakerWaitsForSpeechToFinish() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        h.b.emit(.textDelta("Still talking, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.state == .speaking && h.store.load().count == 2 })
        let next = FakeSpeaker()
        h.coordinator.setSpeaker(next)  // deferred: speech is playing
        h.coordinator.sendText("hi")  // a typed turn starts while the reply still plays
        #expect(h.speaker.stopAllCalls == 0)  // not cut off
        #expect(h.speaker.onIdle != nil)
        h.speaker.drain()  // mid-turn: still no swap
        #expect(h.speaker.onIdle != nil)
        h.b.emit(.textDelta("Hello."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.state == .idle && h.coordinator.messages.last?.text == "Hello." })
        await h.voice("again")
        h.b.emit(.textDelta("New voice, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { next.spoken == ["New voice, sir."] })
        #expect(h.speaker.spoken == ["Still talking, sir."])
        #expect(h.speaker.stopAllCalls == 1)  // only the swap at the next turn, on a silent speaker
    }

    @Test func deferredSpeakerAppliesWhenSpeechEnds() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("status")
        h.b.emit(.textDelta("Talking, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.state == .speaking && h.store.load().count == 2 })
        let next = FakeSpeaker()
        h.coordinator.setSpeaker(next)
        #expect(h.speaker.onIdle != nil)
        h.speaker.drain()
        #expect(h.coordinator.state == .idle)
        #expect(h.speaker.onIdle == nil)  // swapped as soon as Jarvis went idle
        #expect(next.onIdle != nil)
        #expect(h.speaker.stopAllCalls == 1)  // the swap's stopAll on an already silent speaker
    }

    @Test func notInstalledShowsSetupAtLaunchOnce() async {
        let h = Harness(installed: false); defer { h.cleanup() }
        #expect(h.coordinator.messages.map(\.text) == ["Claude Code isn't set up, sir. Install it and sign in. See README."])
        #expect(h.coordinator.messages.last?.role == .system)
        #expect(h.speaker.spoken == [])
        let relaunched = Coordinator(brain: nil, speaker: FakeSpeaker(), listener: FakeListener(), store: h.store)
        #expect(relaunched.messages.count == 1)  // not duplicated on the next launch
        let installed = Coordinator(brain: FakeBrain(), speaker: FakeSpeaker(), listener: FakeListener(), store: h.store)
        #expect(installed.messages.count == 1)
    }

    // MARK: Final review fixes

    private static let bashRequest = PermissionRequest(
        requestID: "req-b", toolName: "Bash", input: .object(["command": .string("rm -rf /tmp/x")]))

    @Test func staleEventsBufferedBeforeNewConversationAreDropped() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("write a note")
        // Already in the stream when "New conversation" is clicked.
        h.b.emit(.textDelta("On it, sir. "), .permissionRequest(writeRequest))
        h.coordinator.newConversation()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.coordinator.state == .idle)
        #expect(h.coordinator.messages.isEmpty)
        #expect(h.coordinator.pending == nil)
        await h.voice("hello")
        h.b.emit(.textDelta("Hello, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.speaker.spoken.contains("Hello, sir.") })
        #expect(h.coordinator.messages.map(\.text) == ["hello", "Hello, sir."])
    }

    @Test func staleEventsBeforeResetMarkerAreDropped() async {
        let h = Harness(); defer { h.cleanup() }
        h.b.emitsReset = false
        await h.voice("write a note")
        h.coordinator.newConversation()
        h.b.emit(.textDelta("stale"), .permissionRequest(writeRequest), .toolUse(id: "t", name: "Grep", input: .null))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.coordinator.state == .idle)
        #expect(h.coordinator.messages.isEmpty)
        #expect(h.coordinator.pending == nil)
        h.b.emit(.conversationReset)
        await h.voice("hello")
        #expect(h.coordinator.state == .thinking)  // a fresh turn, not a queued one
        h.b.emit(.textDelta("Hello, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.speaker.spoken == ["Hello, sir."] })
        #expect(h.coordinator.messages.map(\.text) == ["hello", "Hello, sir."])
    }

    @Test func secondPermissionRequestWaitsForTheFirst() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("do two things")
        h.b.emit(.permissionRequest(writeRequest), .permissionRequest(Self.bashRequest))
        #expect(await eventually { h.coordinator.confirmations.count == 2 })
        #expect(h.coordinator.pending?.request == writeRequest)
        #expect(h.speaker.spoken.filter { $0.contains("Shall I proceed") }.count == 1)
        await h.voice("yes")
        #expect(h.b.responses == [.init(id: "req-w", decision: .allow(updatedInput: writeRequest.input))])
        #expect(h.coordinator.pending?.request == Self.bashRequest)
        #expect(h.speaker.spoken.last == "run the command rm -rf /tmp/x. Shall I proceed, sir?")
        await h.voice("no")
        #expect(h.b.responses.last == .init(id: "req-b", decision: .deny(message: "User declined.")))
        #expect(h.coordinator.pending == nil)
        #expect(h.coordinator.confirmations.isEmpty)
    }

    @Test func cardQueueAdvancesSilentlyInTextTurns() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("do two things")
        h.b.emit(.permissionRequest(writeRequest), .permissionRequest(Self.bashRequest))
        #expect(await eventually { h.coordinator.confirmations.count == 2 })
        h.coordinator.resolvePending(true)
        #expect(h.coordinator.pending?.request == Self.bashRequest)
        #expect(h.speaker.spoken == [])
    }

    @Test func turnEndClearsAllConfirmations() async {
        for end in [ClaudeEvent.turnFinished(isError: false, result: nil), .processExited(code: 1)] {
            let h = Harness(); defer { h.cleanup() }
            h.coordinator.sendText("do two things")
            h.b.emit(.permissionRequest(writeRequest), .permissionRequest(Self.bashRequest), end)
            #expect(await eventually { h.coordinator.state == .idle })
            #expect(h.coordinator.confirmations.isEmpty)
        }
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("do two things")
        h.b.emit(.permissionRequest(writeRequest), .permissionRequest(Self.bashRequest))
        #expect(await eventually { h.coordinator.confirmations.count == 2 })
        h.coordinator.newConversation()
        #expect(h.coordinator.confirmations.isEmpty)
    }

    @Test func pendingCarriesFullDetail() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("write a note")
        h.b.emit(.permissionRequest(writeRequest))
        #expect(await eventually { h.coordinator.pending != nil })
        #expect(h.coordinator.pending?.summary == "write to notes.txt")
        #expect(h.coordinator.pending?.detail == "/tmp/notes.txt")
    }

    @Test func answerAfterToolIsSpokenEvenIfNarrationHadBlankLine() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("calendar")
        h.b.emit(.textDelta("Let me check, sir.\n\nLooking at the calendar."),
                 .toolUse(id: "t1", name: "mcp__cal__list_events", input: .null),
                 .textDelta("You have two meetings, sir.\n\n- 10:00 Standup"),
                 .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.store.load().count >= 2 })
        #expect(h.speaker.spoken == ["Let me check, sir.", "You have two meetings, sir."])
    }

    @Test func unfinishedNarrationIsSpokenBeforeTool() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("calendar")
        h.b.emit(.textDelta("Checking your calendar"),
                 .toolUse(id: "t1", name: "Grep", input: .null),
                 .textDelta("Nothing today, sir."),
                 .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.store.load().count >= 2 })
        #expect(h.speaker.spoken == ["Checking your calendar", "Nothing today, sir."])
    }

    @Test func queuedVoiceSendIsSpokenAfterFirstResult() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("one")
        await h.voice("two")
        h.b.emit(.textDelta("First."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.messages.contains { $0.text == "First." } })
        #expect(h.coordinator.state == .thinking)  // "two" is being answered
        h.b.emit(.textDelta("Second, sir."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.speaker.spoken == ["Second, sir."] })
    }

    @Test func queuedSendFoldedIntoEarlierTurnDoesNotBlockSettings() async {
        let h = Harness(queuedSendGrace: .milliseconds(100)); defer { h.cleanup() }
        h.coordinator.sendText("one")
        h.coordinator.sendText("two")
        let next = FakeBrain()
        h.coordinator.setBrain(next)  // deferred: a turn is running
        h.b.emit(.textDelta("Both."), .turnFinished(isError: false, result: nil))  // only one result
        #expect(await eventually { h.coordinator.state == .idle })
        h.coordinator.sendText("three")
        #expect(next.sent == ["three"])
    }

    @Test func processExitClearsQueuedSends() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("one")
        h.coordinator.sendText("two")
        h.b.emit(.processExited(code: 1))
        #expect(await eventually { h.coordinator.state == .idle })
        let next = FakeBrain()
        h.coordinator.setBrain(next)
        h.coordinator.sendText("three")
        #expect(next.sent == ["three"])
    }

    @Test func newConversationAppliesDeferredBrain() async {
        let h = Harness(); defer { h.cleanup() }
        h.coordinator.sendText("one")
        h.coordinator.sendText("two")
        let next = FakeBrain()
        h.coordinator.setBrain(next)
        h.coordinator.newConversation()
        #expect(h.coordinator.state == .idle)
        h.coordinator.sendText("three")
        #expect(next.sent == ["three"])
        next.emit(.textDelta("Hi."), .turnFinished(isError: false, result: nil))
        #expect(await eventually { h.coordinator.messages.last?.text == "Hi." })
    }

    @Test func voiceSignInErrorShowsOnHUD() async {
        let h = Harness(); defer { h.cleanup() }
        await h.voice("hi")
        h.b.emit(.turnFinished(isError: true, result: "Not logged in · Please run /login"))
        #expect(await eventually { h.coordinator.hudNotice?.text == Coordinator.signInLine })
        let t = Harness(); defer { t.cleanup() }
        t.coordinator.sendText("hi")
        t.b.emit(.turnFinished(isError: true, result: "Not logged in · Please run /login"))
        #expect(await eventually { t.coordinator.state == .idle })
        #expect(t.coordinator.hudNotice == nil)  // typed turns don't use the HUD
    }
}
