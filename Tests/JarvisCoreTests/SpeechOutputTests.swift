import Foundation
import Synchronization
import Testing
@testable import JarvisCore

private struct FailingSynth: Synth {
    struct Boom: Error {}
    func synthesize(_ text: String) async throws -> Data { throw Boom() }
}

private struct DelayedSynth: Synth {
    let delay: Duration
    func synthesize(_ text: String) async throws -> Data {
        try await Task.sleep(for: delay)
        return Data(text.utf8)
    }
}

@MainActor
private final class RecordingFallback: FallbackVoice {
    var spoken: [String] = []
    var stopCount = 0
    func speak(_ text: String) async { spoken.append(text) }
    func stop() { stopCount += 1 }
}

/// Records which sentences started synthesis.
private final class StartRecordingSynth: Synth {
    private let started = Mutex<[String]>([])
    var startedTexts: [String] { started.withLock { $0 } }
    func synthesize(_ text: String) async throws -> Data {
        started.withLock { $0.append(text) }
        return Data(text.utf8)
    }
}

@MainActor
private final class RecordingPlayer: AudioPlayer {
    var played: [String] = []
    var stopCount = 0
    /// Sentences whose audio "cannot be decoded".
    var undecodable: Set<String> = []
    /// When set, playback blocks until `release()`.
    var holdPlayback = false
    var isPlaying = false
    private var held: CheckedContinuation<Void, Never>?

    func play(_ data: Data) async -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        if undecodable.contains(text) { return false }
        played.append(text)
        if holdPlayback {
            isPlaying = true
            await withCheckedContinuation { held = $0 }
            isPlaying = false
        }
        return true
    }

    func release() {
        held?.resume()
        held = nil
    }

    func stop() {
        stopCount += 1
        release()
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() {
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private func waitForIdle(_ output: SpeechOutput) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        output.onIdle = { cont.resume() }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SpeechOutputTests {
    @Test func fallsBackWhenPrimaryFails() async {
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        let output = SpeechOutput(primary: FailingSynth(), fallback: fallback, player: player)
        output.enqueue("Hello.")
        #expect(output.isSpeaking)
        await waitForIdle(output)
        #expect(fallback.spoken == ["Hello."])
        #expect(player.played.isEmpty)
        #expect(!output.isSpeaking)
    }

    @Test func playsPrimaryAudioInOrder() async {
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        let output = SpeechOutput(primary: DelayedSynth(delay: .milliseconds(10)), fallback: fallback, player: player)
        output.enqueue("One.")
        output.enqueue("Two.")
        output.enqueue("Three.")
        await waitForIdle(output)
        #expect(player.played == ["One.", "Two.", "Three."])
        #expect(fallback.spoken.isEmpty)
    }

    @Test func slowPrimaryFallsBackForRestOfTurn() async {
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        let output = SpeechOutput(
            primary: DelayedSynth(delay: .seconds(5)), fallback: fallback, player: player,
            synthTimeout: .milliseconds(50))
        output.enqueue("First.")
        output.enqueue("Second.")
        await waitForIdle(output)
        #expect(fallback.spoken == ["First.", "Second."])
        #expect(player.played.isEmpty)
    }

    @Test func stopAllClearsQueue() async throws {
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        let output = SpeechOutput(primary: DelayedSynth(delay: .milliseconds(200)), fallback: fallback, player: player)
        var idleFired = false
        output.onIdle = { idleFired = true }
        output.enqueue("One.")
        output.enqueue("Two.")
        output.enqueue("Three.")
        output.stopAll()
        #expect(!output.isSpeaking)
        try await Task.sleep(for: .milliseconds(500))
        #expect(player.played.isEmpty)
        #expect(fallback.spoken.isEmpty)
        #expect(player.stopCount >= 1)
        #expect(!output.isSpeaking)
        #expect(!idleFired)
    }

    @Test func speaksAgainAfterStopAll() async {
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        let output = SpeechOutput(primary: DelayedSynth(delay: .milliseconds(10)), fallback: fallback, player: player)
        output.enqueue("Old.")
        output.stopAll()
        output.enqueue("New.")
        await waitForIdle(output)
        #expect(player.played == ["New."])
    }

    @Test func prefetchesSentenceEnqueuedDuringPlayback() async throws {
        let synth = StartRecordingSynth()
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        player.holdPlayback = true
        let output = SpeechOutput(primary: synth, fallback: fallback, player: player)
        output.enqueue("One.")
        try await waitUntil { player.isPlaying }
        #expect(player.isPlaying)

        output.enqueue("Two.")
        try await waitUntil { synth.startedTexts.contains("Two.") }
        // Synthesis of "Two." started while "One." is still playing.
        #expect(player.isPlaying)
        #expect(player.played == ["One."])
        #expect(synth.startedTexts == ["One.", "Two."])

        player.holdPlayback = false
        player.release()
        await waitForIdle(output)
        #expect(player.played == ["One.", "Two."])
        #expect(synth.startedTexts == ["One.", "Two."])
    }

    @Test func undecodableAudioIsSpokenByFallback() async {
        let fallback = RecordingFallback()
        let player = RecordingPlayer()
        player.undecodable = ["Bad."]
        let output = SpeechOutput(primary: DelayedSynth(delay: .milliseconds(1)), fallback: fallback, player: player)
        output.enqueue("Bad.")
        output.enqueue("Good.")
        await waitForIdle(output)
        #expect(fallback.spoken == ["Bad."])
        #expect(player.played == ["Good."])
    }
}
