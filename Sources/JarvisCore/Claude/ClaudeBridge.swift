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
    /// The login-shell PATH once resolved; until then, sends are queued in `pending`.
    private var loginPath: String?
    private var pending: [String] = []

    public convenience init(executable: URL, model: String, workingDirectory: URL, defaults: UserDefaults = .standard) {
        self.init(executable: executable, model: model, workingDirectory: workingDirectory, defaults: defaults,
                  loginPath: { await ClaudeBridge.sharedLoginPath() })
    }

    /// `loginPath` is resolved once, asynchronously, so the main actor never waits on the shell.
    init(executable: URL, model: String, workingDirectory: URL, defaults: UserDefaults,
         loginPath resolve: @escaping @Sendable () async -> String) {
        self.executable = executable
        self.model = model
        self.workingDirectory = workingDirectory
        self.defaults = defaults
        (events, continuation) = AsyncStream.makeStream(of: ClaudeEvent.self, bufferingPolicy: .unbounded)
        Task { [weak self] in
            let path = await resolve()
            self?.loginPathResolved(path)
        }
    }

    isolated deinit {
        running?.stop()
        continuation.finish()
    }

    // MARK: Brain

    public func send(_ text: String) throws {
        let line = ClaudeMessages.user(text)
        if let process = running {
            if process.isAlive, process.write(line) { return }
            // It's dead or its stdin is broken: replace it. Its exit, if not yet reported, would
            // land after the new turn started and look like that turn's process dying, so drop it.
            process.supersede()
        }
        running = nil
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw BrainError.notInstalled }
        guard loginPath != nil else {
            pending.append(line)  // flushed by loginPathResolved
            return
        }
        let process = try spawn()
        running = process
        _ = process.write(line)
    }

    public func respond(to requestID: String, with decision: PermissionDecision) {
        if !pending.isEmpty {
            pending.append(ClaudeMessages.controlResponse(requestID: requestID, decision: decision))
            return
        }
        writeIfAlive(ClaudeMessages.controlResponse(requestID: requestID, decision: decision))
    }

    public func interrupt() {
        if !pending.isEmpty {
            // The turn never reached claude; end it the way a real interrupt would.
            pending.removeAll()
            continuation.yield(.turnFinished(isError: true, result: nil))
            return
        }
        writeIfAlive(ClaudeMessages.interrupt(requestID: UUID().uuidString))
    }

    public func newConversation() {
        pending.removeAll()
        running?.stop()  // after this returns the old process can't yield or store a session id
        // Cleared only now, so the old process can't store its id again in between.
        defaults.removeObject(forKey: Self.sessionKey)
        if running != nil {
            running = nil
            running = try? spawn()
        }
        // Events already buffered in `events` came from the old conversation; this marks where
        // they end so the consumer can drop them.
        continuation.yield(.conversationReset)
    }

    // MARK: Configuration

    public nonisolated static func arguments(model: String, resume: String?) -> [String] {
        var args = [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--permission-prompt-tool", "stdio",
            // Pinned so a `defaultMode` in the user's Claude Code settings (acceptEdits,
            // bypassPermissions, …) can't skip Jarvis's confirmation.
            "--permission-mode", "default",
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

    /// The dedicated working directory `~/Library/Application Support/Jarvis/workspace`, created
    /// if needed. Running outside `$HOME` keeps `~/.claude/settings.local.json` (which Claude Code
    /// reads as the project-local settings of whatever directory it runs in) from applying.
    /// Falls back to a temporary directory if it can't be created.
    public nonisolated static func workspaceDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.homeDirectory.appending(path: "Library/Application Support")
        let dir = base.appending(path: "Jarvis/workspace", directoryHint: .isDirectory)
        if (try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)) != nil { return dir }
        let tmp = fileManager.temporaryDirectory.appending(path: "Jarvis-workspace", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    public nonisolated static let fallbackPath =
        "\(URL.homeDirectory.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    private nonisolated static let loginPathCache = Mutex<Task<String, Never>?>(nil)

    /// The user's login-shell PATH (or `fallbackPath`), probed once per app run.
    public nonisolated static func sharedLoginPath() async -> String {
        let task = loginPathCache.withLock { cache in
            if let cache { return cache }
            let task = Task.detached(priority: .userInitiated) {
                await probeLoginPath() ?? fallbackPath
            }
            cache = task
            return task
        }
        return await task.value
    }

    /// Runs `shell arguments` (default `/bin/zsh -lc 'echo $PATH'`) on a background queue and
    /// returns the last non-empty stdout line. Returns nil if the shell fails or doesn't exit
    /// within `timeout` seconds (it is then killed). Doesn't wait for stdout EOF, so a profile's
    /// background job holding stdout open can't stall it.
    public nonisolated static func probeLoginPath(
        shell: URL = URL(fileURLWithPath: "/bin/zsh"),
        arguments: [String] = ["-lc", "echo $PATH"],
        timeout: TimeInterval = 10
    ) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: probeLoginPathBlocking(shell: shell, arguments: arguments, timeout: timeout))
            }
        }
    }

    private nonisolated static func probeLoginPathBlocking(shell: URL, arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = shell
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        try? out.fileHandleForWriting.close()
        let reader = out.fileHandleForReading
        defer { try? reader.close() }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        // The shell has exited, so everything it printed is already in the pipe: drain without
        // blocking instead of waiting for an EOF that a lingering child might never send.
        let fd = reader.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            data.append(contentsOf: chunk[0..<n])
        }
        let path = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty }
        return path
    }

    // MARK: Private

    private func writeIfAlive(_ line: String) {
        guard let process = running, process.isAlive else { return }
        if !process.write(line) { process.kill() }
    }

    private func loginPathResolved(_ path: String) {
        loginPath = path
        guard !pending.isEmpty else { return }
        let lines = pending
        pending.removeAll()
        do {
            let process = try spawn()
            running = process
            for line in lines { _ = process.write(line) }
        } catch {
            // `send` already checked the executable, so this is a rare launch failure.
            continuation.yield(.processExited(code: 127))
        }
    }

    private func spawn() throws -> ClaudeProcess {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw BrainError.notInstalled }
        let loginPath = loginPath ?? Self.fallbackPath
        let resume = defaults.string(forKey: Self.sessionKey)
        nonisolated(unsafe) let defaults = defaults  // UserDefaults is thread-safe.
        do {
            return try ClaudeProcess.launch(
                executable: executable,
                arguments: Self.arguments(model: model, resume: resume),
                resumeID: resume,
                environment: Self.environment(
                    inherited: ProcessInfo.processInfo.environment,
                    loginPath: loginPath, home: .homeDirectory),
                workingDirectory: workingDirectory,
                continuation: continuation,
                onSession: { id in defaults.set(id, forKey: ClaudeBridge.sessionKey) },
                onFailedResume: { id in
                    // A bad or expired id would fail every respawn; start fresh next time.
                    if defaults.string(forKey: ClaudeBridge.sessionKey) == id {
                        defaults.removeObject(forKey: ClaudeBridge.sessionKey)
                    }
                })
        } catch {
            throw BrainError.notInstalled
        }
    }
}

/// One `claude` child process and its stdout reader thread.
private final class ClaudeProcess: Sendable {
    private struct State {
        var stopped = false      // stopped on purpose: drop further output and the exit event
        var superseded = false   // replaced by a newer process: drop the exit event
        var writeFailed = false
        var sawInit = false
    }

    private let process: Process
    private let stdin: FileHandle
    private let state = Mutex(State())
    private let continuation: AsyncStream<ClaudeEvent>.Continuation
    private let resumeID: String?
    private let onSession: @Sendable (String) -> Void
    private let onFailedResume: @Sendable (String) -> Void

    private init(process: Process, stdin: FileHandle, resumeID: String?,
                 continuation: AsyncStream<ClaudeEvent>.Continuation,
                 onSession: @escaping @Sendable (String) -> Void,
                 onFailedResume: @escaping @Sendable (String) -> Void) {
        self.process = process
        self.stdin = stdin
        self.resumeID = resumeID
        self.continuation = continuation
        self.onSession = onSession
        self.onFailedResume = onFailedResume
    }

    static func launch(executable: URL, arguments: [String], resumeID: String?,
                       environment: [String: String], workingDirectory: URL,
                       continuation: AsyncStream<ClaudeEvent>.Continuation,
                       onSession: @escaping @Sendable (String) -> Void,
                       onFailedResume: @escaping @Sendable (String) -> Void) throws -> ClaudeProcess {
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

        let child = ClaudeProcess(process: process, stdin: input.fileHandleForWriting, resumeID: resumeID,
                                  continuation: continuation, onSession: onSession,
                                  onFailedResume: onFailedResume)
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

    /// Marks the process as replaced and ends it. Remaining output is still delivered, but its
    /// exit is not reported, so it can't be mistaken for the replacement's exit.
    func supersede() {
        state.withLock { $0.superseded = true }
        terminate()
    }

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
        let status = process.terminationStatus
        let failedExit = process.terminationReason == .exit && status != 0
        // Checked and yielded under the lock so nothing can be yielded once `stop()` has returned.
        state.withLock { s in
            guard !s.stopped else { return }
            if let resumeID, !s.sawInit, failedExit {
                onFailedResume(resumeID)  // before the exit event, so a consumer's next send starts fresh
            }
            if !s.superseded { continuation.yield(.processExited(code: status)) }
        }
    }

    private func emit(_ bytes: Data) {
        var line = String(decoding: bytes, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        guard !line.isEmpty, !isStopped else { return }
        let events = StreamParser.parse(line: line)
        guard !events.isEmpty else { return }
        // Re-checked under the lock: once `stop()` returns, this process yields nothing more (so
        // `newConversation`'s reset marker really is the last word of the old conversation) and
        // can't store its session id over the cleared one.
        state.withLock { s in
            guard !s.stopped else { return }
            for event in events {
                if case .sessionStarted(let id) = event {
                    s.sawInit = true
                    onSession(id)
                }
                continuation.yield(event)
            }
        }
    }
}
