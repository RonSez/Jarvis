import Foundation
import Testing
@testable import JarvisCore

@MainActor
private final class EventRecorder {
    private(set) var events: [ClaudeEvent] = []

    init(_ stream: AsyncStream<ClaudeEvent>) {
        // One long-lived consumer; never cancelled (cancelling would finish the stream).
        Task { @MainActor [weak self] in
            for await e in stream { self?.events.append(e) }
        }
    }

    func waitFor(timeout: Duration = .seconds(10), _ done: ([ClaudeEvent]) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if done(events) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return done(events)
    }
}

private struct Sandbox {
    let dir: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func script(_ body: String) throws -> URL {
        let url = dir.appendingPathComponent("fake-claude.sh")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func read(_ name: String) -> String { (try? String(contentsOf: file(name), encoding: .utf8)) ?? "" }
    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "jarvis-test-\(UUID().uuidString)")!
}

@MainActor
@Suite struct ClaudeBridgeTests {
    @Test func argumentsIncludeResumeOnlyWhenGiven() {
        let plain = ClaudeBridge.arguments(model: "sonnet", resume: nil)
        #expect(!plain.contains("--resume"))
        #expect(plain == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--permission-prompt-tool", "stdio",
            "--permission-mode", "default", "--model", "sonnet",
            "--append-system-prompt", Persona.systemPrompt, "--allowedTools", "Read,Glob,Grep,WebSearch,WebFetch",
        ])
        let resumed = ClaudeBridge.arguments(model: "sonnet", resume: "abc")
        #expect(resumed.containsSequence(["--resume", "abc"]))
        #expect(resumed.containsSequence(["--model", "sonnet"]))
    }

    @Test func environmentIsMinimalAndClean() {
        let env = ClaudeBridge.environment(
            inherited: [
                "PATH": "/usr/bin", "HOME": "/Users/old", "USER": "me", "LANG": "en_US.UTF-8",
                "TMPDIR": "/tmp/x", "SHELL": "/bin/zsh", "ANTHROPIC_API_KEY": "sk-secret",
                "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "claude-vscode", "VSCODE_PID": "42",
            ],
            loginPath: "/Users/me/.local/bin:/usr/bin:/bin",
            home: URL(fileURLWithPath: "/Users/me"))
        #expect(env["PATH"] == "/Users/me/.local/bin:/usr/bin:/bin")
        #expect(env["HOME"] == "/Users/me")
        #expect(env["USER"] == "me")
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["TMPDIR"] == "/tmp/x")
        #expect(env["SHELL"] == "/bin/zsh")
        #expect(env["ANTHROPIC_API_KEY"] == nil)
        #expect(env["CLAUDECODE"] == nil)
        #expect(env["CLAUDE_CODE_ENTRYPOINT"] == nil)
        #expect(env["VSCODE_PID"] == nil)
    }

    @Test func bridgeEmitsProcessExited() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let args = box.file("args.txt")
        let exe = try box.script("""
        echo "$@" >> '\(args.path)'
        read line
        echo '{"type":"system","subtype":"init","session_id":"s1"}'
        echo '{"type":"result","is_error":false,"result":"ok","session_id":"s1"}'
        exit 3
        """)
        let defaults = freshDefaults()
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: defaults)
        let rec = EventRecorder(bridge.events)

        try bridge.send("x")
        let exited = await rec.waitFor { $0.contains(.processExited(code: 3)) }
        #expect(exited)
        let finishIdx = rec.events.firstIndex(of: .turnFinished(isError: false, result: "ok"))
        let exitIdx = rec.events.firstIndex(of: .processExited(code: 3))
        #expect(finishIdx != nil)
        if let f = finishIdx, let e = exitIdx { #expect(f < e) }
        #expect(rec.events.contains(.sessionStarted(sessionID: "s1")))
        #expect(defaults.string(forKey: "jarvis.sessionID") == "s1")

        try bridge.send("y")
        let twice = await rec.waitFor { $0.filter { $0 == .processExited(code: 3) }.count == 2 }
        #expect(twice)
        let invocations = box.read("args.txt").split(separator: "\n")
        #expect(invocations.count == 2)
        #expect(!invocations[0].contains("--resume"))
        #expect(invocations.last?.contains("--resume s1") == true)
    }

    @Test func bridgeReassemblesSplitLinesAndFlushesTail() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let exe = try box.script("""
        read line
        printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_de'
        sleep 0.2
        printf 'lta","text":"hel"}},"parent_tool_use_id":null}\\n{"type":"result","is_error":false,"result":"hel"}'
        exit 0
        """)
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: freshDefaults())
        let rec = EventRecorder(bridge.events)
        try bridge.send("x")
        #expect(await rec.waitFor { $0.contains(.processExited(code: 0)) })
        #expect(rec.events == [.textDelta("hel"), .turnFinished(isError: false, result: "hel"), .processExited(code: 0)])
    }

    @Test func respondAndInterruptWriteLinesToStdin() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let input = box.file("stdin.txt")
        let exe = try box.script("""
        while IFS= read -r l; do printf '%s\\n' "$l" >> '\(input.path)'; done
        """)
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: freshDefaults())
        let rec = EventRecorder(bridge.events)
        try bridge.send("hello")
        bridge.respond(to: "r1", with: .deny(message: "no"))  // may be queued behind the send
        let started = ContinuousClock.now + .seconds(10)
        while box.read("stdin.txt").split(separator: "\n").count < 2, ContinuousClock.now < started {
            try await Task.sleep(for: .milliseconds(20))
        }
        bridge.interrupt()
        let deadline = ContinuousClock.now + .seconds(10)
        while box.read("stdin.txt").split(separator: "\n").count < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let lines = box.read("stdin.txt").split(separator: "\n").map(String.init)
        try #require(lines.count == 3)
        let parsed = try lines.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        #expect(parsed[0]["type"] == .string("user"))
        #expect(parsed[0]["message"]?["content"] == .string("hello"))
        #expect(parsed[1]["type"] == .string("control_response"))
        #expect(parsed[1]["response"]?["request_id"] == .string("r1"))
        #expect(parsed[2]["type"] == .string("control_request"))
        #expect(parsed[2]["request"]?["subtype"] == .string("interrupt"))

        // newConversation ends the running process without reporting it as an exit.
        bridge.newConversation()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!rec.events.contains { if case .processExited = $0 { true } else { false } })
        #expect(rec.events.last == .conversationReset)
    }

    @Test func nothingFromTheOldProcessFollowsTheResetMarker() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        // Floods stdout with init lines once it gets input, so output is in flight at the reset.
        let exe = try box.script("""
        read line
        while :; do echo '{"type":"system","subtype":"init","session_id":"old"}'; done
        """)
        let defaults = freshDefaults()
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: defaults)
        let rec = EventRecorder(bridge.events)
        try bridge.send("x")
        #expect(await rec.waitFor { $0.count > 50 })
        bridge.newConversation()
        try await Task.sleep(for: .milliseconds(300))
        let reset = try #require(rec.events.firstIndex(of: .conversationReset))
        #expect(reset == rec.events.count - 1)
        #expect(defaults.string(forKey: ClaudeBridge.sessionKey) == nil)  // not re-stored by stale output
    }

    @Test func workspaceDirectoryIsCreatedUnderApplicationSupport() {
        let dir = ClaudeBridge.workspaceDirectory()
        #expect(dir.path.hasSuffix("Application Support/Jarvis/workspace"))
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test func newConversationClearsSessionAndDropsResume() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let args = box.file("args.txt")
        let exe = try box.script("""
        echo "$@" >> '\(args.path)'
        while IFS= read -r l; do
          echo '{"type":"system","subtype":"init","session_id":"s9"}'
          echo '{"type":"result","is_error":false,"result":"ok"}'
        done
        """)
        let defaults = freshDefaults()
        defaults.set("old", forKey: "jarvis.sessionID")
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: defaults)
        let rec = EventRecorder(bridge.events)
        try bridge.send("x")
        #expect(await rec.waitFor { $0.contains(.turnFinished(isError: false, result: "ok")) })
        #expect(box.read("args.txt").contains("--resume old"))
        #expect(defaults.string(forKey: "jarvis.sessionID") == "s9")

        bridge.newConversation()
        #expect(defaults.string(forKey: "jarvis.sessionID") == nil)
        try bridge.send("y")
        #expect(await rec.waitFor { $0.filter { $0 == .turnFinished(isError: false, result: "ok") }.count == 2 })
        let invocations = box.read("args.txt").split(separator: "\n")
        #expect(invocations.count == 2)
        #expect(invocations.last?.contains("--resume") == false)
    }

    @Test func releasingBridgeStopsProcess() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let pidFile = box.file("pid")
        let exe = try box.script("""
        echo $$ > '\(pidFile.path)'
        while IFS= read -r l; do :; done
        """)
        var bridge: ClaudeBridge? = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: freshDefaults())
        try bridge?.send("x")
        let deadline = ContinuousClock.now + .seconds(10)
        while box.read("pid").isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let pid = try #require(Int32(box.read("pid").trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == 0)
        bridge = nil
        let gone = ContinuousClock.now + .seconds(10)
        while kill(pid, 0) == 0, ContinuousClock.now < gone { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(pid, 0) != 0)
    }

    @Test func loginPathProbeReturnsPathEvenIfBackgroundJobHoldsStdout() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let shell = try box.script("""
        (sleep 5) &
        echo 'noise from profile'
        echo '/x/bin:/y/bin'
        """)
        let start = ContinuousClock.now
        let path = await ClaudeBridge.probeLoginPath(shell: shell, arguments: [], timeout: 3)
        #expect(path == "/x/bin:/y/bin")
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func loginPathProbeTimesOut() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let shell = try box.script("sleep 5")
        let start = ContinuousClock.now
        let path = await ClaudeBridge.probeLoginPath(shell: shell, arguments: [], timeout: 0.3)
        #expect(path == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func sendDoesNotBlockOnSlowLoginPath() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let exe = try box.script("""
        read line
        echo "{\\"type\\":\\"result\\",\\"is_error\\":false,\\"result\\":\\"$PATH\\"}"
        """)
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir,
                                  defaults: freshDefaults(),
                                  loginPath: { try? await Task.sleep(for: .milliseconds(500)); return "/slow/bin:/usr/bin:/bin" })
        let rec = EventRecorder(bridge.events)
        let start = ContinuousClock.now
        try bridge.send("x")
        #expect(ContinuousClock.now - start < .milliseconds(200))
        #expect(await rec.waitFor { $0.contains(.turnFinished(isError: false, result: "/slow/bin:/usr/bin:/bin")) })
    }

    @Test func interruptWhileSendIsQueuedEndsTurnWithoutSpawning() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let args = box.file("args.txt")
        let exe = try box.script("echo started >> '\(args.path)'; read line")
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir,
                                  defaults: freshDefaults(),
                                  loginPath: { try? await Task.sleep(for: .milliseconds(300)); return "/usr/bin:/bin" })
        let rec = EventRecorder(bridge.events)
        try bridge.send("x")
        bridge.interrupt()
        #expect(await rec.waitFor { $0.contains(.turnFinished(isError: true, result: nil)) })
        try await Task.sleep(for: .milliseconds(500))
        #expect(box.read("args.txt").isEmpty)
    }

    @Test func supersededProcessExitIsNotReported() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let count = box.file("count")
        let exe = try box.script("""
        echo x >> '\(count.path)'
        if [ "$(wc -l < '\(count.path)' | tr -d ' ')" = "1" ]; then
          exec 0<&-
          sleep 1
          exit 5
        fi
        read line
        echo '{"type":"result","is_error":false,"result":"ok"}'
        exit 0
        """)
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: freshDefaults())
        let rec = EventRecorder(bridge.events)
        try bridge.send("first")
        try await Task.sleep(for: .milliseconds(400))  // first child has closed its stdin; still alive
        try bridge.send("second")                        // write fails -> superseded, respawned
        #expect(await rec.waitFor { $0.contains(.processExited(code: 0)) })
        try await Task.sleep(for: .milliseconds(1200))   // past the first child's exit
        #expect(rec.events == [.turnFinished(isError: false, result: "ok"), .processExited(code: 0)])
    }

    @Test func failedResumeClearsSessionID() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let args = box.file("args.txt")
        let exe = try box.script("""
        echo "$@" >> '\(args.path)'
        case "$*" in *--resume*) exit 1 ;; esac
        read line
        echo '{"type":"system","subtype":"init","session_id":"s2"}'
        echo '{"type":"result","is_error":false,"result":"ok"}'
        exit 0
        """)
        let defaults = freshDefaults()
        defaults.set("bad", forKey: "jarvis.sessionID")
        let bridge = ClaudeBridge(executable: exe, model: "sonnet", workingDirectory: box.dir, defaults: defaults)
        let rec = EventRecorder(bridge.events)
        try bridge.send("x")
        #expect(await rec.waitFor { $0.contains(.processExited(code: 1)) })
        #expect(defaults.string(forKey: "jarvis.sessionID") == nil)
        try bridge.send("y")
        #expect(await rec.waitFor { $0.contains(.turnFinished(isError: false, result: "ok")) })
        let invocations = box.read("args.txt").split(separator: "\n")
        #expect(invocations.count == 2)
        #expect(invocations.first?.contains("--resume bad") == true)
        #expect(invocations.last?.contains("--resume") == false)
        #expect(defaults.string(forKey: "jarvis.sessionID") == "s2")
    }

    @Test func sendThrowsNotInstalledForMissingExecutable() {
        let bridge = ClaudeBridge(
            executable: URL(fileURLWithPath: "/nonexistent/claude-\(UUID().uuidString)"),
            model: "sonnet", workingDirectory: FileManager.default.temporaryDirectory, defaults: freshDefaults())
        #expect(throws: BrainError.notInstalled) { try bridge.send("x") }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_LIVE"] == "1"))
    func liveHello() async throws {
        let exe = try #require(ClaudeLocator.find())
        let bridge = ClaudeBridge(executable: exe, model: "sonnet",
                                  workingDirectory: .homeDirectory, defaults: freshDefaults())
        let rec = EventRecorder(bridge.events)
        try bridge.send("Reply with exactly: online")
        let ok = await rec.waitFor(timeout: .seconds(60)) { events in
            events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined().lowercased().contains("online")
        }
        #expect(ok, "events: \(rec.events)")
        _ = await rec.waitFor(timeout: .seconds(30)) { $0.contains { if case .turnFinished = $0 { true } else { false } } }
    }
}

private extension Array where Element: Equatable {
    func containsSequence(_ seq: [Element]) -> Bool {
        guard seq.count <= count else { return false }
        return (0...(count - seq.count)).contains { Array(self[$0..<($0 + seq.count)]) == seq }
    }
}
