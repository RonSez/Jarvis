import AVFoundation
import Foundation

/// Offline voice used when the primary synth fails or is too slow.
@MainActor
public protocol FallbackVoice: AnyObject {
    /// Returns when the utterance finishes or is stopped.
    func speak(_ text: String) async
    func stop()
}

/// Plays mp3 data. Internal seam so tests never produce real audio.
@MainActor
protocol AudioPlayer: AnyObject {
    /// Returns when playback finishes or is stopped: true, or false if the audio could not be decoded or started.
    func play(_ data: Data) async -> Bool
    func stop()
}

/// Serial sentence queue: plays primary-synth audio, prefetching the next sentence while one plays.
/// If the primary throws or exceeds the timeout, that sentence and the rest of the turn use the fallback.
/// Audio that cannot be decoded or played is spoken by the fallback for that sentence only.
@MainActor
public final class SpeechOutput: Speaker {
    public var onIdle: (@MainActor () -> Void)?
    public private(set) var isSpeaking = false

    private struct Item {
        let text: String
        var synthesis: Task<Data, Error>?
    }

    private let primary: Synth
    private let fallback: FallbackVoice
    private let player: AudioPlayer
    private let synthTimeout: Duration

    private var queue: [Item] = []
    private var inFlight: Task<Data, Error>?
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var useFallbackForTurn = false
    private var isPlaying = false

    public convenience init(primary: Synth, fallback: FallbackVoice) {
        self.init(primary: primary, fallback: fallback, player: SystemAudioPlayer())
    }

    init(primary: Synth, fallback: FallbackVoice, player: AudioPlayer, synthTimeout: Duration = .seconds(4)) {
        self.primary = primary
        self.fallback = fallback
        self.player = player
        self.synthTimeout = synthTimeout
    }

    public func enqueue(_ sentence: String) {
        queue.append(Item(text: sentence))
        isSpeaking = true
        if isPlaying { prefetchNext() }
        if worker == nil {
            let generation = generation
            worker = Task { await self.run(generation: generation) }
        }
    }

    public func stopAll() {
        generation += 1
        worker?.cancel()
        worker = nil
        inFlight?.cancel()
        inFlight = nil
        for item in queue { item.synthesis?.cancel() }
        queue.removeAll()
        useFallbackForTurn = false
        isSpeaking = false
        isPlaying = false
        player.stop()
        fallback.stop()
    }

    private func run(generation: Int) async {
        while generation == self.generation, !queue.isEmpty {
            let item = queue.removeFirst()
            if useFallbackForTurn {
                await fallback.speak(item.text)
                continue
            }
            let synthesis = item.synthesis ?? startSynthesis(item.text)
            inFlight = synthesis
            let audio = await firstOf(synthesis, timeout: synthTimeout)
            guard generation == self.generation else { return }
            inFlight = nil
            guard let audio else {
                useFallbackForTurn = true
                for pending in queue { pending.synthesis?.cancel() }
                await fallback.speak(item.text)
                continue
            }
            prefetchNext()
            isPlaying = true
            let played = await player.play(audio)
            isPlaying = false
            guard generation == self.generation else { return }
            if !played { await fallback.speak(item.text) }
        }
        guard generation == self.generation else { return }
        worker = nil
        useFallbackForTurn = false
        isSpeaking = false
        onIdle?()
    }

    /// Starts synthesis of the next queued sentence (unless the turn is on the fallback voice).
    private func prefetchNext() {
        guard !useFallbackForTurn, !queue.isEmpty, queue[0].synthesis == nil else { return }
        queue[0].synthesis = startSynthesis(queue[0].text)
    }

    private func startSynthesis(_ text: String) -> Task<Data, Error> {
        let primary = primary
        return Task.detached { try await primary.synthesize(text) }
    }

    /// The synthesized audio, or nil if synthesis failed or did not finish within `timeout`.
    private func firstOf(_ synthesis: Task<Data, Error>, timeout: Duration) async -> Data? {
        final class Race {
            var continuation: CheckedContinuation<Data?, Never>?
            var timer: Task<Void, Never>?
            func finish(_ value: Data?) {
                continuation?.resume(returning: value)
                continuation = nil
                timer?.cancel()
            }
        }
        let race = Race()
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            race.timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                synthesis.cancel()
                race.finish(nil)
            }
            Task { @MainActor in
                race.finish(try? await synthesis.value)
            }
        }
    }
}

/// AVAudioPlayer-backed playback of mp3 data.
@MainActor
final class SystemAudioPlayer: NSObject, AudioPlayer, AVAudioPlayerDelegate {
    private var current: AVAudioPlayer?
    private var continuation: CheckedContinuation<Void, Never>?

    func play(_ data: Data) async -> Bool {
        stop()
        guard let player = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue) else { return false }
        player.delegate = self
        current = player
        guard player.play() else {
            current = nil
            return false
        }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        return true
    }

    func stop() {
        current?.stop()
        finish()
    }

    private func finish() {
        current = nil
        continuation?.resume()
        continuation = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.current, ObjectIdentifier(current) == id { self.finish() }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }
}

/// AVSpeechSynthesizer with the best available en-GB male voice (Daniel by preference).
@MainActor
public final class SystemFallbackVoice: NSObject, FallbackVoice, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private let voice: AVSpeechSynthesisVoice?
    private var continuation: CheckedContinuation<Void, Never>?
    private var currentUtterance: ObjectIdentifier?

    override public init() {
        voice = Self.bestBritishVoice()
        super.init()
        synthesizer.delegate = self
    }

    static func bestBritishVoice() -> AVSpeechSynthesisVoice? {
        let british = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-GB" }
        let best = british.max { lhs, rhs in
            func rank(_ v: AVSpeechSynthesisVoice) -> (Int, Int, Int) {
                (v.name.contains("Daniel") ? 1 : 0, v.gender == .male ? 1 : 0, v.quality.rawValue)
            }
            return rank(lhs) < rank(rhs)
        }
        return best ?? AVSpeechSynthesisVoice(language: "en-GB")
    }

    public func speak(_ text: String) async {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            currentUtterance = ObjectIdentifier(utterance)
            synthesizer.speak(utterance)
        }
    }

    public func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        finish()
    }

    private func finish() {
        currentUtterance = nil
        continuation?.resume()
        continuation = nil
    }

    private func utteranceEnded(_ id: ObjectIdentifier) {
        if id == currentUtterance { finish() }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.utteranceEnded(id) }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.utteranceEnded(id) }
    }
}
