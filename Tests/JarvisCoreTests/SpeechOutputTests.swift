import Foundation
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

@MainActor
private final class RecordingPlayer: AudioPlayer {
    var played: [String] = []
    var stopCount = 0
    func play(_ data: Data) async { played.append(String(decoding: data, as: UTF8.self)) }
    func stop() { stopCount += 1 }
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
}
