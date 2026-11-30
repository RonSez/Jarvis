import Foundation
import Synchronization

/// Keeps one long-lived `claude` process speaking stream-json over stdin/stdout.
///
/// `events` is created once and survives process restarts. The process is started lazily on the
/// first `send`; if it exits, `.processExited(code:)` is yielded (after any remaining stdout) and
/// the next `send` respawns it with `--resume <session id>`.
@MainActor
public final class ClaudeBridge: Brain {
    public nonisolated static let sessionKey = "jarvis.sessionID"

    public nonisolated let events: AsyncStream<ClaudeEvent>
    private nonisolated let continuation: AsyncStream<ClaudeEvent>.Continuation

    private let executable: URL
    private let model: String
    private let workingDirectory: URL
    private let defaults: UserDefaults
    private var running: ClaudeProcess?

    public init(executable: URL, model: String, workingDirectory: URL, defaults: UserDefaults = .standard) {
        self.executable = executable
        self.model = model
        self.workingDirectory = workingDirectory
        self.defaults = defaults
        (events, continuation) = AsyncStream.makeStream(of: ClaudeEvent.self, bufferingPolicy: .unbounded)
        // Warm the login-shell PATH off the main thread so the first `send` doesn't wait on zsh.
        Task.detached(priority: .utility) { _ = ClaudeBridge.loginPath }
    }

    isolated deinit {
        running?.stop()
        continuation.finish()
    }

    // MARK: Brain

    public func send(_ text: String) throws {
        let line = ClaudeMessages.user(text)
        if let process = running, process.isAlive {
            if process.write(line) { return }
            // A failed write means the process is gone or going; let its reader report the exit.
            process.kill()
        }
        running = nil
        let process = try spawn()
        running = process
        _ = process.write(line)
    }

    public func respond(to requestID: String, with decision: PermissionDecision) {
        writeIfAlive(ClaudeMessages.controlResponse(requestID: requestID, decision: decision))
    }

    public func interrupt() {
        writeIfAlive(ClaudeMessages.interrupt(requestID: UUID().uuidString))
    }

    public func newConversation() {
        defaults.removeObject(forKey: Self.sessionKey)
        guard let process = running else { return }
        process.stop()
        running = nil
        running = try? spawn()
    }

    // MARK: Configuration

    public nonisolated static func arguments(model: String, resume: String?) -> [String] {
        var args = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--permission-prompt-tool", "stdio",
            "--model", model,
            "--append-system-prompt", Persona.systemPrompt,
            "--allowedTools", "Read,Glob,Grep,WebSearch,WebFetch",
        ]
        if let resume { args += ["--resume", resume] }
        return args
    }

    /// A minimal environment: login-shell PATH, HOME, and a few basics from `inherited`.
    /// Nothing else is passed on, so no `ANTHROPIC_API_KEY` and no parent Claude Code session vars.
    public nonisolated static func environment(inherited: [String: String], loginPath: String, home: URL) -> [String: String] {
        let keep: Set<String> = ["USER", "LOGNAME", "SHELL", "LANG", "TMPDIR", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"]
        var env = inherited.filter { keep.contains($0.key) || $0.key.hasPrefix("LC_") }
        env["PATH"] = loginPath
        env["HOME"] = home.path
        return env
    }

    /// The user's login-shell PATH, computed once.
    public nonisolated static let loginPath: String = {
        let fallback = "\(URL.homeDirectory.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "echo $PATH"]
        let out = Pipe()
        shell.standardOutput = out
        shell.standardError = FileHandle.nullDevice
        shell.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        shell.terminationHandler = { _ in done.signal() }
        do { try shell.run() } catch { return fallback }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        if done.wait(timeout: .now() + 10) == .timedOut { shell.terminate(); return fallback }
        let path = String(decoding: data, as: UTF8.self)
            .split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return path.isEmpty || shell.terminationStatus != 0 ? fallback : path
    }()

    // MARK: Private

    private func writeIfAlive(_ line: String) {
        guard let process = running, process.isAlive else { return }
        if !process.write(line) { process.kill() }
    }

    private func spawn() throws -> ClaudeProcess {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw BrainError.notInstalled }
        let resume = defaults.string(forKey: Self.sessionKey)
        nonisolated(unsafe) let defaults = defaults  // UserDefaults is thread-safe.
        do {
            return try ClaudeProcess.launch(
                executable: executable,
                arguments: Self.arguments(model: model, resume: resume),
                environment: Self.environment(
                    inherited: ProcessInfo.processInfo.environment,
                    loginPath: Self.loginPath, home: .homeDirectory),
                workingDirectory: workingDirectory,
                continuation: continuation,
                onSession: { id in defaults.set(id, forKey: ClaudeBridge.sessionKey) })
        } catch {
            throw BrainError.notInstalled
        }
    }
}

/// One `claude` child process and its stdout reader thread.
private final class ClaudeProcess: Sendable {
    private struct State {
        var stopped = false      // stopped on purpose: drop further output and the exit event
        var writeFailed = false
    }

    private let process: Process
    private let stdin: FileHandle
    private let state = Mutex(State())
    private let continuation: AsyncStream<ClaudeEvent>.Continuation
    private let onSession: @Sendable (String) -> Void

    private init(process: Process, stdin: FileHandle,
                 continuation: AsyncStream<ClaudeEvent>.Continuation,
                 onSession: @escaping @Sendable (String) -> Void) {
        self.process = process
        self.stdin = stdin
        self.continuation = continuation
        self.onSession = onSession
    }

    static func launch(executable: URL, arguments: [String], environment: [String: String],
                       workingDirectory: URL,
                       continuation: AsyncStream<ClaudeEvent>.Continuation,
                       onSession: @escaping @Sendable (String) -> Void) throws -> ClaudeProcess {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice  // never fills up, never blocks the child
        // Writing to a dead child must fail with EPIPE instead of raising SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            throw error
        }
        // The child owns its copies now; close ours so EOF is seen when it exits.
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()

        let child = ClaudeProcess(process: process, stdin: input.fileHandleForWriting,
                                  continuation: continuation, onSession: onSession)
        let reader = output.fileHandleForReading
        let thread = Thread { child.readLoop(reader, exited: exited) }
        thread.name = "ClaudeBridge.stdout"
        thread.start()
        return child
    }

    var isAlive: Bool {
        process.isRunning && !state.withLock { $0.stopped || $0.writeFailed }
    }

    /// Writes `line` plus a newline to stdin. Returns false if the pipe is broken.
    func write(_ line: String) -> Bool {
        do {
            try stdin.write(contentsOf: Data((line + "\n").utf8))
            return true
        } catch {
            state.withLock { $0.writeFailed = true }
            return false
        }
    }

    /// Ends the process on purpose; no further events (including the exit) are reported.
    func stop() {
        state.withLock { $0.stopped = true }
        terminate()
    }

    /// Ends the process as if it had died; its exit is still reported.
    func kill() { terminate() }

    private func terminate() {
        try? stdin.close()
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        let process = self.process
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { Darwin.kill(pid, SIGKILL) }
        }
    }

    private var isStopped: Bool { state.withLock { $0.stopped } }

    private func readLoop(_ handle: FileHandle, exited: DispatchSemaphore) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let fd = handle.fileDescriptor
        while true {
            // POSIX read returns as soon as any bytes are available (FileHandle.read(upToCount:)
            // would wait for the full count).
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                emit(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
            }
        }
        if !buffer.isEmpty { emit(buffer) }
        try? handle.close()
        exited.wait()  // reaped by Foundation; terminationStatus is now valid
        // stdin is closed only from the main actor (stop/kill) or on dealloc, never here, so a
        // concurrent write can't land on a reused file descriptor.
        if !isStopped {
            continuation.yield(.processExited(code: process.terminationStatus))
        }
    }

    private func emit(_ bytes: Data) {
        var line = String(decoding: bytes, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        guard !line.isEmpty, !isStopped else { return }
        for event in StreamParser.parse(line: line) {
            if case .sessionStarted(let id) = event { onSession(id) }
            continuation.yield(event)
        }
    }
}
