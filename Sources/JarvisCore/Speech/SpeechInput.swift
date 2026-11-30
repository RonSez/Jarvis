import AVFoundation
import Foundation
import Speech

/// On-device push-to-talk transcription.
///
/// Primary path: `SpeechTranscriber` inside a `SpeechAnalyzer`, fed from an `AVAudioEngine` input tap.
/// Fallback: `SFSpeechAudioBufferRecognitionRequest` with on-device recognition required.
@MainActor
public final class SpeechInput: Listener {
    private let locale: Locale
    private let finalTimeout: Duration
    private var session: Session?
    /// Bumped by every `start` and `stop`, so an in-flight `start` can tell it was superseded.
    private var generation = 0

    public init(locale: Locale = .current) {
        self.locale = locale
        self.finalTimeout = .milliseconds(1500)
    }

    public func start(onPartial: @escaping @MainActor (String) -> Void) async throws {
        // Starting while running discards the previous recording.
        session?.cancel()
        session = nil
        generation += 1
        let gen = generation

        guard await Self.requestMicPermission() else { throw ListenerError.micDenied }
        guard await Self.requestSpeechPermission() == .authorized else { throw ListenerError.speechDenied }
        guard gen == generation else { return }

        let s = Session(onPartial: onPartial)
        session = s

        if SpeechTranscriber.isAvailable {
            do {
                try await s.startAnalyzer(locale: locale)
                if gen != generation { s.cancel() }
                return
            } catch {
                s.releaseResources()
            }
        }
        guard gen == generation, session === s else {
            s.cancel()
            return
        }
        do {
            try s.startRecognizer(locale: locale)
        } catch {
            s.cancel()
            session = nil
            throw ListenerError.unavailable
        }
    }

    public func stop() async -> String {
        generation += 1
        guard let s = session else { return "" }
        session = nil
        return await s.finish(timeout: finalTimeout)
    }

    // MARK: - Permissions

    @concurrent
    private nonisolated static func requestMicPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    @concurrent
    private nonisolated static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard status == .notDetermined else { return status }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }
}

/// One recording, from `start` to `stop`. All state lives on the main actor; audio and
/// recognizer callbacks are built in nonisolated factories and hop back explicitly.
@MainActor
private final class Session {
    private let onPartial: @MainActor (String) -> Void

    private var engine: AVAudioEngine?
    private var tapInstalled = false

    // SpeechAnalyzer path
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?

    // SFSpeechRecognizer path
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private var finalized = ""
    private var volatile = ""
    private var isCapturing = false
    private var resultsDone = false
    private var isFinishing = false
    private(set) var isCancelled = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(onPartial: @escaping @MainActor (String) -> Void) {
        self.onPartial = onPartial
    }

    private var transcript: String {
        Self.join(finalized, volatile).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Start

    func startAnalyzer(locale requested: Locale) async throws {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw ListenerError.unavailable
        }
        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        if await AssetInventory.status(forModules: [transcriber]) != .installed,
           let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        try checkNotCancelled()

        let engine = AVAudioEngine()
        self.engine = engine
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else { throw ListenerError.unavailable }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: inputFormat) else { throw ListenerError.unavailable }
        try checkNotCancelled()

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        try await analyzer.prepareToAnalyze(in: analyzerFormat)
        try checkNotCancelled()

        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        inputContinuation = continuation
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.handleAnalyzer(text: String(result.text.characters), isFinal: result.isFinal)
                }
            } catch {}
            self?.markResultsDone()
        }
        try await analyzer.start(inputSequence: stream)
        try checkNotCancelled()

        let converter = try AnalyzerFeed(from: inputFormat, to: analyzerFormat, continuation: continuation)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat, block: Self.tap(converter))
        tapInstalled = true
        engine.prepare()
        try engine.start()
        isCapturing = true
    }

    func startRecognizer(locale: Locale) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { throw ListenerError.unavailable }
        let engine = AVAudioEngine()
        self.engine = engine
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else { throw ListenerError.unavailable }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        self.request = request
        recognitionTask = recognizer.recognitionTask(with: request, resultHandler: Self.recognizerHandler(self))

        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat, block: Self.tap(request))
        tapInstalled = true
        engine.prepare()
        try engine.start()
        isCapturing = true
    }

    private func checkNotCancelled() throws {
        if isCancelled { throw CancellationError() }
    }

    // MARK: Results

    private func handleAnalyzer(text: String, isFinal: Bool) {
        if isFinal {
            finalized = Self.join(finalized, text)
            volatile = ""
        } else {
            volatile = text
        }
        deliverPartial()
    }

    fileprivate func handleRecognizer(text: String?, isFinal: Bool, failed: Bool) {
        if let text { volatile = text }
        deliverPartial()
        if isFinal || failed { markResultsDone() }
    }

    private func deliverPartial() {
        guard !isCancelled, !isFinishing else { return }
        onPartial(transcript)
    }

    private func markResultsDone() {
        resultsDone = true
        resumeWaiter()
    }

    private func resumeWaiter() {
        timeoutTask?.cancel()
        timeoutTask = nil
        waiter?.resume()
        waiter = nil
    }

    // MARK: Stop

    /// Ends audio, waits at most `timeout` for the final result, then releases everything.
    func finish(timeout: Duration) async -> String {
        isFinishing = true
        stopAudio()
        inputContinuation?.finish()
        inputContinuation = nil
        request?.endAudio()
        if let analyzer {
            Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
        }

        if isCapturing, !resultsDone {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
                timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.resumeWaiter()
                }
            }
        }
        let text = transcript
        cancel()
        return text
    }

    /// Tears everything down immediately; idempotent. No callbacks are delivered afterwards.
    func cancel() {
        isCancelled = true
        releaseResources()
        resumeWaiter()
    }

    /// Stops audio and recognition and clears the transcript, leaving the session reusable.
    func releaseResources() {
        stopAudio()
        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        resultsTask = nil
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
        analyzer = nil
        request?.endAudio()
        request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        finalized = ""
        volatile = ""
        isCapturing = false
        resultsDone = false
    }

    private func stopAudio() {
        guard let engine else { return }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        self.engine = nil
    }

    // MARK: Nonisolated callback factories (run on audio / recognizer threads)

    private nonisolated static func tap(_ feed: AnalyzerFeed) -> AVAudioNodeTapBlock {
        { buffer, _ in feed.feed(buffer) }
    }

    private nonisolated static func tap(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        nonisolated(unsafe) let request = request
        return { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func recognizerHandler(
        _ session: Session
    ) -> @Sendable (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { [weak session] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    session?.handleRecognizer(text: text, isFinal: isFinal, failed: failed)
                }
            }
        }
    }

    private static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        return last.isWhitespace || first.isWhitespace ? a + b : a + " " + b
    }
}

/// Converts input-tap buffers to the analyzer format and yields them. Used only from the audio thread.
private final class AnalyzerFeed: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let outputFormat: AVAudioFormat
    private let continuation: AsyncStream<AnalyzerInput>.Continuation

    init(from input: AVAudioFormat, to output: AVAudioFormat,
         continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        outputFormat = output
        self.continuation = continuation
        if input == output {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: input, to: output) else { throw ListenerError.unavailable }
            self.converter = converter
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let converter else {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return }
        continuation.yield(AnalyzerInput(buffer: output))
    }
}
