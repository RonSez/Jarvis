# Jarvis for macOS Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A native macOS menu-bar Jarvis that runs on the user's Claude subscription through the Claude Code CLI. It has hold-to-talk voice (Apple speech in, British neural voice out), a Jarvis-styled chat window, and asks before any consequential action.

**Architecture:** A SwiftPM package with a testable `JarvisCore` library and a thin `Jarvis` executable (SwiftUI). A script wraps the executable into an ad-hoc-signed `.app`. `ClaudeBridge` keeps one long-lived `claude` process that speaks stream-json over stdin/stdout. Tool permission requests come back over the same pipe (`--permission-prompt-tool stdio` control protocol). A `@MainActor` `Coordinator` ties listener, brain, speaker and UI together through protocols, so it can be unit-tested with fakes.

**Tech Stack:** Swift 6.4 (Command Line Tools only, no Xcode), SwiftPM, SwiftUI + AppKit, swift-testing, `KeyboardShortcuts` (sindresorhus), AVFoundation, Speech (`SpeechAnalyzer`/`SpeechTranscriber`, with `SFSpeechRecognizer` fallback), URLSessionWebSocketTask (Edge TTS), AVSpeechSynthesizer (fallback voice), ServiceManagement (`SMAppService`).

**Spec:** `docs/superpowers/specs/2026-11-29-jarvis-mac-design.md`

## Global Constraints
- macOS 27 host; package platform floor `.macOS(.v26)`.
- Toolchain is Command Line Tools only: no `xcodebuild` and no `.xcodeproj`. Everything builds with `swift build` / `swift test`.
- Brain = `claude` CLI signed in with the Pro/Max subscription. Never use an Anthropic API key and never set `ANTHROPIC_API_KEY`. Strip that variable from the child environment.
- No local LLM. No wake word in v1.
- Default hotkey: hold ⌥Space (push-to-talk). Changeable in settings.
- Default model: `sonnet` (changeable).
- Default voice: Edge neural `en-GB-RyanNeural`. Fallback is the macOS built-in en-GB voice (Daniel), used automatically on Edge failure.
- Read and search tools run freely. Everything else needs the user's yes, by click or voice. Ambiguous answers never approve.
- Spoken replies are short. Code and long detail go to chat only.
- Personal use only. No distribution, notarization or auto-update.

## Review Focus
1. **`claude` not installed or not logged in:** the app shows a setup message in chat and the HUD ("Claude Code isn't set up, sir…") and never sits in "thinking" forever. Test is in Task 8.
2. **`claude` process dies mid-turn:** state returns to idle with an error line, and the next message respawns the process with `--resume <session>`. Tests are in Tasks 3 and 8.
3. **Hotkey tapped briefly or nothing said:** an empty or whitespace transcript is not sent to Claude and the state returns to idle. Test is in Task 8.
4. **Mic or speech-recognition permission denied:** a readable message pointing to System Settings › Privacy. No crash and no silent failure. Test is in Task 8.
5. **Voice answer while a confirmation is pending:** that utterance is treated as the answer and is not sent to Claude. "yes", "go ahead" and "do it" approve. "no" and "cancel" deny. Anything else re-asks and leaves the card open. Tests are in Tasks 4 and 8.

---

## File Structure
```
Package.swift
Resources/Info.plist                     LSUIElement, mic/speech usage strings, bundle id com.personal.jarvis
scripts/bundle.sh                        build release → build/Jarvis.app, ad-hoc codesign
Sources/JarvisCore/
  Claude/JSONValue.swift                 Codable any-JSON enum
  Claude/ClaudeEvent.swift               event enum + StreamParser (line → [ClaudeEvent])
  Claude/ClaudeMessages.swift            outgoing JSON encoders (user msg, control_response, interrupt)
  Claude/ClaudeLocator.swift             find `claude` binary
  Claude/ClaudeBridge.swift              Process lifecycle, read loop, session persistence
  Claude/Persona.swift                   system prompt text
  Permissions/PermissionPolicy.swift     auto-allow vs ask; human summary of a request
  Permissions/ConfirmationParser.swift   spoken yes/no
  Speech/SpeechText.swift                markdown → speakable text
  Speech/SentenceSplitter.swift          streaming sentence segmentation
  Speech/EdgeTTS.swift                   token, SSML, frame parsing, synth(text) -> mp3 Data
  Speech/SpeechOutput.swift              queue, prefetch, playback, fallback, stop
  Speech/SpeechInput.swift               mic + on-device transcription
  Conversation/Protocols.swift           Brain, Speaker, Listener protocols
  Conversation/ChatStore.swift           ChatMessage model + JSON persistence
  Conversation/Coordinator.swift         state machine
Sources/Jarvis/
  JarvisApp.swift                        @main, MenuBarExtra, Window, Settings scenes
  Hotkey.swift                           KeyboardShortcuts name + wiring
  UI/Theme.swift  UI/ReactorOrb.swift  UI/ChatView.swift  UI/MessageRow.swift
  UI/ConfirmCard.swift  UI/HUDPanel.swift  UI/SettingsView.swift
Tests/JarvisCoreTests/  (one file per Core file under test) + Fixtures/*.jsonl
README.md                                setup + usage
```

---

### Task 0: Prerequisites and protocol spike

**Files:**
- Create: `Tests/JarvisCoreTests/Fixtures/text_turn.jsonl`, `Tests/JarvisCoreTests/Fixtures/permission_turn.jsonl`, `docs/superpowers/notes/claude-stream-protocol.md`

- [ ] **Step 1: Install Claude Code CLI:** `curl -fsSL https://claude.ai/install.sh | bash`. Expected: `~/.local/bin/claude --version` prints a version.
- [ ] **Step 2 (USER ACTION):** Ask the user to run `claude` in Terminal once, choose the Claude subscription login, and finish signing in. Verify: `echo hi | claude -p` prints a reply and `env | grep ANTHROPIC_API_KEY` is empty.
- [ ] **Step 3: Record a text turn:**
  ```bash
  printf '%s\n' '{"type":"user","message":{"role":"user","content":"Say hello in five words."}}' | \
  claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages \
    --model sonnet > Tests/JarvisCoreTests/Fixtures/text_turn.jsonl
  ```
  Expected: lines that include `"type":"system","subtype":"init"` (with `session_id`), `stream_event` lines with `text_delta`, an `assistant` message and a `result`.
- [ ] **Step 4: Record a permission turn** (run in a scratch dir). Use the same command plus `--permission-prompt-tool stdio`, with the prompt "Create a file named probe.txt containing hi". Keep stdin open with a small Python script (`python3 -I`) that writes the user message, reads stdout, and when it sees `"type":"control_request"` with `"subtype":"can_use_tool"` replies `{"type":"control_response","response":{"subtype":"success","request_id":"<id>","response":{"behavior":"deny","message":"probe"}}}` and then closes stdin after `result`. Save stdout to `permission_turn.jsonl`.
- [ ] **Step 5: Write `claude-stream-protocol.md`.** Record the exact observed shapes: init, text_delta path, assistant tool_use block, control_request can_use_tool fields (`request_id`, `request.tool_name`, `request.input`, `request.tool_use_id`), the accepted control_response shape, and result fields (`is_error`, `result`, `session_id`). **If stdio permission prompts don't work** on this CLI version, note it there and switch Task 3 to the fallback: `--permission-prompt-tool mcp__jarvis__approve` plus `--mcp-config` pointing at `Jarvis --mcp-approve`, a stdio MCP mode of our own binary that relays to the app over a Unix socket. The Interfaces below stay the same.
- [ ] **Step 6: Commit:** `git add Tests docs && git commit -m "chore: record claude stream-json fixtures"`

### Task 1: Package scaffold and app bundle

**Files:**
- Create: `Package.swift`, `Resources/Info.plist`, `scripts/bundle.sh`, `Sources/Jarvis/JarvisApp.swift`, `Sources/JarvisCore/Claude/Persona.swift`, `Tests/JarvisCoreTests/PersonaTests.swift`, `.gitignore` (`.build/`, `build/`)

**Interfaces:**
- Produces: `public enum Persona { public static let systemPrompt: String }`

- [ ] **Step 1: `Package.swift`:** tools 6.0, `platforms: [.macOS(.v26)]`, dependency `https://github.com/sindresorhus/KeyboardShortcuts` from `2.0.0`. Targets: `JarvisCore` (library), `Jarvis` (executable, depends on JarvisCore + KeyboardShortcuts), and `JarvisCoreTests` (resources: `.copy("Fixtures")`).
- [ ] **Step 2: Failing test:** `@Test func personaAddressesSir() { #expect(Persona.systemPrompt.contains("sir")); #expect(Persona.systemPrompt.contains("blank line")) }`
- [ ] **Step 3: `Persona.systemPrompt`**, using this exact copy:
  > You are J.A.R.V.I.S., the user's personal assistant on their Mac. Address the user as "sir". Be calm, precise, dryly witty, never sycophantic. Your replies are often read aloud: lead with a one- or two-sentence spoken answer in plain prose (no markdown, lists, code or URLs in that part). If more detail is useful, put it after a blank line; it will be shown in the chat but not spoken. You can use tools to act on this Mac and the user's connected accounts. Before any action that sends, deletes, purchases, or modifies something, state briefly what you are about to do. Never claim an action succeeded unless the tool result confirms it.
- [ ] **Step 4: `JarvisApp`:** a `MenuBarExtra("Jarvis", systemImage: "circle.hexagongrid.circle")` with "Open Jarvis" and "Quit" items. That's enough to prove the bundle launches.
- [ ] **Step 5: `Info.plist`:** `CFBundleIdentifier com.personal.jarvis`, `CFBundleExecutable Jarvis`, `LSUIElement true`, `LSMinimumSystemVersion 26.0`, `NSMicrophoneUsageDescription` "Jarvis listens while you hold the shortcut.", `NSSpeechRecognitionUsageDescription` "Jarvis transcribes your voice on this Mac."
- [ ] **Step 6: `scripts/bundle.sh`:** runs `swift build -c release`, assembles `build/Jarvis.app/Contents/{MacOS,Resources,Info.plist}`, then runs `codesign --force --deep -s - build/Jarvis.app`.
- [ ] **Step 7: Verify:** `swift test` passes. Then `scripts/bundle.sh && open build/Jarvis.app`, and the menu-bar icon appears with no Dock icon.
- [ ] **Step 8: Commit** `feat: scaffold Jarvis package and app bundle`

### Task 2: Stream parser

**Files:**
- Create: `Sources/JarvisCore/Claude/JSONValue.swift`, `Sources/JarvisCore/Claude/ClaudeEvent.swift`
- Test: `Tests/JarvisCoreTests/StreamParserTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum JSONValue: Codable, Equatable, Sendable { case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null
    public subscript(key: String) -> JSONValue? ; public var stringValue: String? }
  public struct PermissionRequest: Equatable, Sendable { public let requestID, toolName: String; public let input: JSONValue; public let toolUseID: String? }
  public enum ClaudeEvent: Equatable, Sendable {
    case sessionStarted(sessionID: String)
    case textDelta(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case permissionRequest(PermissionRequest)
    case turnFinished(isError: Bool, result: String?)
    case processExited(code: Int32)        // emitted by bridge, never by parser
  }
  public enum StreamParser { public static func parse(line: String) -> [ClaudeEvent] }  // unknown/malformed → []
  ```

- [ ] **Step 1: Failing tests,** using the fixtures from Task 0:
  - `textTurnYieldsSessionDeltasAndFinish`: parse every line of `text_turn.jsonl`. Expect the first event to be `.sessionStarted` with a non-empty id, the joined `.textDelta`s to be non-empty and equal the final assistant text, and the last event to be `.turnFinished(isError: false, …)`.
  - `permissionTurnYieldsRequest`: `permission_turn.jsonl` contains exactly one `.permissionRequest` whose `toolName == "Write"` and whose `input["file_path"]?.stringValue` ends with `probe.txt`.
  - `malformedLineYieldsNothing`: `parse(line: "not json") == []`, and `parse(line: "{\"type\":\"weird\"}") == []`.
  - `assistantTextNotDuplicated`: full `assistant` messages produce no `.textDelta`, because deltas already carried the text. Tool_use blocks in them do produce `.toolUse`.
- [ ] **Step 2:** Run `swift test --filter StreamParserTests`. Expected: FAIL (types undefined).
- [ ] **Step 3: Implement** with `JSONDecoder` into `JSONValue`, then switch on `type` / `subtype` / `event.delta.type` using the paths recorded in `claude-stream-protocol.md`.
- [ ] **Step 4:** Run tests. Expected: PASS.
- [ ] **Step 5: Commit** `feat: parse claude stream-json events`

### Task 3: ClaudeBridge (process, messages, locator, sessions)

**Files:**
- Create: `Sources/JarvisCore/Claude/ClaudeMessages.swift`, `Sources/JarvisCore/Claude/ClaudeLocator.swift`, `Sources/JarvisCore/Claude/ClaudeBridge.swift`, `Sources/JarvisCore/Conversation/Protocols.swift`
- Test: `Tests/JarvisCoreTests/ClaudeMessagesTests.swift`, `Tests/JarvisCoreTests/ClaudeLocatorTests.swift`, `Tests/JarvisCoreTests/ClaudeBridgeTests.swift`

**Interfaces:**
- Consumes: `ClaudeEvent`, `StreamParser`, `JSONValue`, `PermissionRequest`, `Persona.systemPrompt`
- Produces:
  ```swift
  public enum PermissionDecision: Equatable, Sendable { case allow(updatedInput: JSONValue), deny(message: String) }
  public enum ClaudeMessages {
    static func user(_ text: String) -> String            // one JSON line, no trailing newline
    static func controlResponse(requestID: String, decision: PermissionDecision) -> String
    static func interrupt(requestID: String) -> String }  // {"type":"control_request","request_id":..,"request":{"subtype":"interrupt"}}
  public enum ClaudeLocator { static func find(home: URL = .homeDirectory, fileManager: FileManager = .default) -> URL? }
    // checks in order: ~/.local/bin/claude, ~/.claude/local/claude, /opt/homebrew/bin/claude, /usr/local/bin/claude
  public protocol Brain: AnyObject { var events: AsyncStream<ClaudeEvent> { get }
    func send(_ text: String) throws; func respond(to requestID: String, with decision: PermissionDecision)
    func interrupt(); func newConversation() }
  public enum BrainError: Error, Equatable { case notInstalled }
  public final class ClaudeBridge: Brain {
    public init(executable: URL, model: String, workingDirectory: URL, defaults: UserDefaults = .standard)
    static func arguments(model: String, resume: String?) -> [String] }
  ```
- Arguments, exactly: `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompt-tool stdio --model <model> --append-system-prompt <Persona.systemPrompt> --allowedTools Read,Glob,Grep,WebSearch,WebFetch`, plus `--resume <id>` when resuming.
- The session id comes from `.sessionStarted` and is stored at UserDefaults key `jarvis.sessionID`. `newConversation()` clears it and restarts the process.
- The process starts lazily on the first `send`. Its environment is the user's login-shell PATH plus `HOME`, with `ANTHROPIC_API_KEY` removed. Working directory is the home folder.
- On exit, yield `.processExited(code:)`. The next `send` respawns with `--resume`.

- [ ] **Step 1: Failing tests:**
  - `userMessageShape`: decode `ClaudeMessages.user("hi")`. `type == "user"`, `message.role == "user"`, `message.content == "hi"`.
  - `allowResponseShape` / `denyResponseShape`: these match the shape recorded in protocol notes. Allow echoes `updatedInput`, and deny carries `message`.
  - `locatorFindsFirstExisting`: in a temp home, create an executable `.local/bin/claude`. `find(home:)` returns it. An empty temp home returns `nil`.
  - `argumentsIncludeResumeOnlyWhenGiven`: `arguments(model:"sonnet", resume:nil)` has no `--resume`. With `"abc"`, it contains `["--resume","abc"]` and `["--model","sonnet"]`.
  - `bridgeEmitsProcessExited`: point `ClaudeBridge` at a temp shell script that reads one line and prints `{"type":"result","is_error":false,"result":"ok","session_id":"s1"}`, then exits 3. After `send("x")`, events include `.turnFinished(isError:false, result:"ok")` and then `.processExited(code: 3)`. A second `send` respawns: the script records its args to a file, and the file shows a second invocation.
- [ ] **Step 2:** Run `swift test --filter "ClaudeMessages|ClaudeLocator|ClaudeBridge"`. Expected: FAIL.
- [ ] **Step 3: Implement.** Use `Process` with `Pipe`s. A background read task splits stdout on `\n` and runs `StreamParser.parse` → `AsyncStream.Continuation`. Writes go to stdin as line + `\n`. Get the login PATH once with `/bin/zsh -lc 'echo $PATH'`.
- [ ] **Step 4:** Run tests. Expected: PASS.
- [ ] **Step 5: Gated live check.** `JARVIS_LIVE=1 swift test --filter liveHello` sends "Reply with exactly: online". The test expects a text delta containing "online" within 60 s. It's skipped when the env var isn't set.
- [ ] **Step 6: Commit** `feat: claude bridge over stream-json`

### Task 4: Permission policy and spoken confirmation

**Files:**
- Create: `Sources/JarvisCore/Permissions/PermissionPolicy.swift`, `Sources/JarvisCore/Permissions/ConfirmationParser.swift`
- Test: `Tests/JarvisCoreTests/PermissionPolicyTests.swift`, `Tests/JarvisCoreTests/ConfirmationParserTests.swift`

**Interfaces:**
- Consumes: `PermissionRequest`, `JSONValue`
- Produces:
  ```swift
  public enum PermissionPolicy {
    static func needsConfirmation(_ r: PermissionRequest) -> Bool
    static func summary(_ r: PermissionRequest) -> String }   // short spoken-friendly phrase
  public enum ConfirmationAnswer: Equatable { case yes, no, unclear }
  public enum ConfirmationParser { static func parse(_ transcript: String) -> ConfirmationAnswer }
  ```
- Auto-allow (no confirmation): `Read, Glob, Grep, WebSearch, WebFetch, TodoWrite, LS`. Also any `mcp__…` tool whose last `__` segment starts with `get`, `list`, `search`, `read`, `find`, `query` or `fetch` (case-insensitive). Everything else needs confirmation.

- [ ] **Step 1: Failing tests:**
  - `readOnlyToolsAutoAllowed`: Read, Grep and `mcp__claude_ai_Gmail__search_threads` return false.
  - `mutatingToolsNeedConfirmation`: Write, Edit, Bash, `mcp__claude_ai_Gmail__send_message` and `mcp__claude_ai_Google_Calendar__create_event` return true.
  - `summaryForBash`: Bash with `{"command":"rm -rf ~/tmp/x"}`. The summary contains "run" and `rm -rf ~/tmp/x`. Write with a `file_path` contains the file name. An unknown MCP tool contains a humanized name ("send message").
  - `yesPhrases`: "yes", "Yes please.", "go ahead", "do it", "affirmative", "proceed" → `.yes`.
  - `noPhrases`: "no", "cancel", "don't", "stop", "negative", "no thanks" → `.no`.
  - `unclearNeverApproves`: "", "um", "yes no", "what is it doing", "not yet" → `.unclear`. "yes no" and "don't do it" don't approve ("don't do it" → `.no`).
- [ ] **Step 2:** Run tests. Expected: FAIL.
- [ ] **Step 3: Implement.** Lowercase, strip punctuation and tokenize. Check negations first (no, don't, cancel, stop, negative, not). If both yes and no words appear → `.unclear` (except a phrase led by a negation → `.no`). "not yet" → `.unclear`.
- [ ] **Step 4:** Run tests. Expected: PASS.
- [ ] **Step 5: Commit** `feat: permission policy and spoken confirmation parsing`

### Task 5: Speakable text and streaming sentence splitter

**Files:**
- Create: `Sources/JarvisCore/Speech/SpeechText.swift`, `Sources/JarvisCore/Speech/SentenceSplitter.swift`
- Test: `Tests/JarvisCoreTests/SentenceSplitterTests.swift`, `Tests/JarvisCoreTests/SpeechTextTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct SentenceSplitter { public init()
    public mutating func feed(_ delta: String) -> [String]   // complete, speakable sentences
    public mutating func finish() -> [String]                // flush remainder
  }
  public enum SpeechText { static func speakable(_ s: String) -> String }  // "" if nothing to say
  ```
- Rules: only the **spoken part** is voiced, meaning text before the first blank line (`\n\n`) of the reply. After the splitter sees `\n\n`, it emits nothing more until the next turn. Text inside code fences is never spoken. `speakable` strips markdown (`**`, `*`, `#`, backticks, link syntax `[t](u)` → `t`), drops bare URLs, and collapses whitespace.

- [ ] **Step 1: Failing tests:**
  - `splitsOnTerminators`: feed "Good evening, sir. The weather" → `["Good evening, sir."]`. Then feed " is fine! Anything else?" → `["The weather is fine!"]`. `finish()` → `["Anything else?"]`.
  - `ignoresAbbreviationsAndDecimals`: "Dr. Banner has 3.5 hours. Next." emits `"Dr. Banner has 3.5 hours."` as one sentence.
  - `stopsAtBlankLine`: "Done, sir.\n\nDetails: ```code``` more." → `["Done, sir."]` and `finish()` → `[]`.
  - `skipsCodeFences`: "Here. ```swift\nlet x = 1.\n``` Ok." never emits anything containing "let x".
  - `speakableStripsMarkdown`: `"**Bold** [link](http://x.y) see https://a.b now"` → `"Bold link see now"`.
- [ ] **Step 2:** Run tests. Expected: FAIL.
- [ ] **Step 3: Implement** with a buffer plus state (`inCodeFence`, `done`). A terminator `[.!?]` counts only when followed by whitespace or end at `finish()`. It's skipped when the preceding token is in `["mr","mrs","ms","dr","st","e.g","i.e","vs","etc"]` or the dot sits between digits.
- [ ] **Step 4:** Run tests. Expected: PASS.
- [ ] **Step 5: Commit** `feat: streaming sentence splitter for speech`

### Task 6: Voice output (Edge TTS + fallback)

**Files:**
- Create: `Sources/JarvisCore/Speech/EdgeTTS.swift`, `Sources/JarvisCore/Speech/SpeechOutput.swift`
- Test: `Tests/JarvisCoreTests/EdgeTTSTests.swift`, `Tests/JarvisCoreTests/SpeechOutputTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum EdgeTTS {
    static let trustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    static func secMsGec(now: Date) -> String          // uppercase hex SHA256
    static func ssml(text: String, voice: String) -> String
    static func audioPayload(fromBinaryFrame: Data) -> Data?   // nil if not Path:audio
    static func synthesize(_ text: String, voice: String) async throws -> Data  // mp3
  }
  public protocol Speaker: AnyObject { func enqueue(_ sentence: String); func stopAll(); var isSpeaking: Bool { get }
    var onIdle: (@MainActor () -> Void)? { get set } }
  public protocol Synth: Sendable { func synthesize(_ text: String) async throws -> Data }
  public struct EdgeSynth: Synth { public init(voice: String) }          // wraps EdgeTTS.synthesize
  public protocol FallbackVoice: AnyObject { func speak(_ text: String) async; func stop() }
  public final class SystemFallbackVoice: FallbackVoice { public init() }  // AVSpeechSynthesizer, en-GB
  public final class SpeechOutput: Speaker { public init(primary: Synth, fallback: FallbackVoice) }
  ```
- Protocol details: port them from the `rany2/edge-tts` reference (`src/edge_tts/communicate.py`, `drm.py`, `constants.py`), copying its **current** `SEC_MS_GEC_VERSION` / Chromium version constant, the wss URL, and the `Origin` / `User-Agent` headers. Output format is `audio-24khz-48kbitrate-mono-mp3`. Voice is `en-GB-RyanNeural`, with a settings choice of `en-GB-ThomasNeural`.
- `secMsGec`: `ticks = floor((unix + 11644473600) / 300) * 300 * 10_000_000`, then `SHA256("\(ticks)\(trustedClientToken)")`, uppercase hex (CryptoKit).
- Binary frame layout: first 2 bytes big-endian header length, then header text, then payload. Audio applies when the header contains `Path:audio`.
- `SpeechOutput`: a serial queue. While sentence N plays (AVAudioPlayer from mp3 Data), it prefetches synthesis for N+1. If the primary throws or takes longer than 4 s, that sentence and the rest of the turn use `FallbackVoice` (AVSpeechSynthesizer with the best available `en-GB` male voice, Daniel by preference). `stopAll()` clears the queue and stops playback immediately. `onIdle` fires when the queue drains.

- [ ] **Step 1: Failing tests:**
  - `gecIsStableWithinFiveMinutes`: two dates 60 s apart in the same 300 s window give the same 64-char uppercase hex. Dates 301 s apart give different values.
  - `ssmlEscapesAndNamesVoice`: `ssml(text: "Tom & Jerry <3", voice: "en-GB-RyanNeural")` contains `Tom &amp; Jerry &lt;3` and `name='en-GB-RyanNeural'`.
  - `extractsAudioPayload`: build a frame `[0x00, n] + "X-RequestId:1\r\nPath:audio\r\n" + [0xFF,0xFB]` and get back `[0xFF,0xFB]`. A `Path:turn.end` frame gives `nil`.
  - `fallsBackWhenPrimaryFails`: `SpeechOutput(primary: FailingSynth(), fallback: RecordingFallback())`, then `enqueue("Hello.")`. The fallback recorded "Hello.".
  - `stopAllClearsQueue`: enqueue 3 sentences with a slow fake synth, then `stopAll()`. Nothing further is played and `isSpeaking == false`.
- [ ] **Step 2:** Run tests. Expected: FAIL.
- [ ] **Step 3: Implement** (`FallbackVoice` is a protocol plus an `AVSpeechSynthesizer`-backed class, so tests can inject a recorder).
- [ ] **Step 4:** Run tests. Expected: PASS.
- [ ] **Step 5: Gated live check:** `JARVIS_LIVE=1 swift test --filter liveEdge` synthesizes "Good evening, sir." and expects more than 2 KB of mp3 data.
- [ ] **Step 6: Commit** `feat: edge neural voice with system fallback`

### Task 7: Voice input

**Files:**
- Create: `Sources/JarvisCore/Speech/SpeechInput.swift`
- Modify: `Sources/JarvisCore/Conversation/Protocols.swift` (add Listener)

**Interfaces:**
- Produces:
  ```swift
  public enum ListenerError: Error, Equatable { case micDenied, speechDenied, unavailable }
  public protocol Listener: AnyObject {
    func start(onPartial: @escaping @MainActor (String) -> Void) async throws
    func stop() async -> String }     // final transcript ("" if nothing)
  public final class SpeechInput: Listener { public init(locale: Locale = .current) }
  ```
- Primary path: `SpeechTranscriber` (volatile results on) inside a `SpeechAnalyzer`, fed from an `AVAudioEngine` input tap through `AnalyzerInput`. Before first use, ensure the locale model is installed with `AssetInventory`. Fallback when `SpeechTranscriber.isAvailable` is false or setup throws: `SFSpeechAudioBufferRecognitionRequest` with `requiresOnDeviceRecognition = true`. Ask for mic permission (`AVAudioApplication.requestRecordPermission`) and speech permission (`SFSpeechRecognizer.requestAuthorization`) on first `start`, and map denials to `ListenerError`.
- `stop()` waits at most 1.5 s for the final result after the audio ends, then returns the best transcript.

- [ ] **Step 1:** Implement. Hardware and permission code isn't unit-tested. The error mapping is covered through the Coordinator fakes in Task 8.
- [ ] **Step 2: Verify manually.** Add a temporary "Test mic" menu item that starts, waits 3 s, stops and prints the transcript to the console. Run `scripts/bundle.sh && open build/Jarvis.app` and say "testing one two three". The console (`log stream --predicate 'process == "Jarvis"'`) shows the transcript. Remove the menu item afterwards.
- [ ] **Step 3: Commit** `feat: on-device speech input`

### Task 8: Coordinator and chat store

**Files:**
- Create: `Sources/JarvisCore/Conversation/ChatStore.swift`, `Sources/JarvisCore/Conversation/Coordinator.swift`
- Test: `Tests/JarvisCoreTests/CoordinatorTests.swift` (with `FakeBrain`, `FakeSpeaker`, `FakeListener`), `Tests/JarvisCoreTests/ChatStoreTests.swift`

**Interfaces:**
- Consumes: `Brain`, `BrainError`, `Speaker`, `Listener`, `ListenerError`, `ClaudeEvent`, `PermissionPolicy`, `ConfirmationParser`, `SentenceSplitter`, `SpeechText`
- Produces:
  ```swift
  public struct ChatMessage: Codable, Identifiable, Equatable { public let id: UUID; public var role: Role; public var text: String; public let date: Date
    public enum Role: String, Codable { case user, jarvis, tool, system } }
  public final class ChatStore { public init(fileURL: URL); public func load() -> [ChatMessage]; public func save(_ m: [ChatMessage]) }
    // default file: ~/Library/Application Support/Jarvis/chat.json; keep last 500
  public enum JarvisState: Equatable { case idle, listening, thinking, speaking }
  public struct PendingConfirmation: Equatable { public let request: PermissionRequest; public let summary: String }
  @MainActor @Observable public final class Coordinator {
    public private(set) var state: JarvisState; public private(set) var messages: [ChatMessage]
    public private(set) var partialTranscript: String; public private(set) var pending: PendingConfirmation?
    public init(brain: Brain?, speaker: Speaker, listener: Listener, store: ChatStore)  // brain nil ⇒ not installed
    public func sendText(_ text: String)          // chat input: reply shown, NOT spoken
    public func hotkeyDown() async                 // stops speech; starts listening
    public func hotkeyUp() async                   // stop → route transcript
    public func resolvePending(_ approve: Bool)    // from ConfirmCard buttons
    public func newConversation() }
  ```
- Behaviour (each line is pinned by a test below):
  - Voice turns speak the reply via splitter → `speaker.enqueue`. Text turns don't speak.
  - Text deltas append to the current `.jarvis` message. `.toolUse` adds a `.tool` message ("Using <name>…").
  - `.permissionRequest`: if `!needsConfirmation`, auto-respond `.allow(updatedInput: input)`. Otherwise set `pending`. In a voice turn, also enqueue `"\(summary). Shall I proceed, sir?"`.
  - When `pending != nil`, the next `hotkeyUp` transcript goes to `ConfirmationParser`. `.yes` → allow, `.no` → deny ("User declined."), `.unclear` → speak "I didn't catch that, sir. Yes or no?" and keep `pending`. It is never sent to the brain.
  - `.turnFinished` → idle once the speaker is idle. `.processExited` mid-turn → append a `.system` message "Connection to Claude dropped, sir. I'll reconnect on your next request." and go idle.
  - `brain == nil` → any send appends `.system` "Claude Code isn't set up, sir. Install it and sign in. See README." Voice turns also speak that line. The state goes idle.
  - `hotkeyDown` while speaking → `speaker.stopAll()` and start listening.
  - Messages are persisted after each finished turn.

- [ ] **Step 1: Failing tests:**
  - `textTurnShowsReplyWithoutSpeaking`: `sendText("hi")`. The FakeBrain got "hi" and emits deltas "Hello, sir." plus finish. The last message is `.jarvis` "Hello, sir.", `speaker.spoken == []`, and state is `.idle`.
  - `voiceTurnSpeaksSpokenPartOnly`: listener returns "status"; the brain emits "All systems nominal, sir.\n\nDetail: x." Spoken is `["All systems nominal, sir."]`.
  - `emptyTranscriptNotSent`: listener returns "  ". `brain.sent == []` and state is `.idle`.
  - `micDeniedShowsMessage`: listener start throws `.micDenied`. The last message is `.system` containing "System Settings" and state is `.idle`.
  - `notInstalledShowsSetup`: `brain: nil`, `sendText("hi")`. The last `.system` message contains "isn't set up" and state is `.idle`.
  - `processExitResetsState`: the brain emits a delta, then `.processExited(1)`. State is `.idle` and the last message contains "dropped".
  - `readOnlyRequestAutoAllowed`: a Read request → `brain.responses == [(id, .allow(input))]` and `pending == nil`.
  - `voiceConfirmYes`: a Write request in a voice turn sets `pending` and spoken includes "Shall I proceed, sir?". The next voice transcript "go ahead" → allow is sent, `pending == nil`, and `brain.sent` doesn't contain "go ahead".
  - `voiceConfirmUnclearKeepsPending`: transcript "hmm" → no response sent, `pending != nil`, and a re-ask is spoken.
  - `cardDeny`: `resolvePending(false)` → `.deny(message: "User declined.")`.
  - `hotkeyInterruptsSpeech`: while speaking, `hotkeyDown()` → `speaker.stopAllCalls == 1` and state is `.listening`.
  - `chatStoreRoundTripsAndCaps`: save 510 messages, then load returns the last 500 in order.
- [ ] **Step 2:** Run `swift test --filter "Coordinator|ChatStore"`. Expected: FAIL.
- [ ] **Step 3: Implement.** Consume `brain.events` in a single `Task` started in `init`. Track `currentTurnIsVoice` and a fresh `SentenceSplitter` per turn.
- [ ] **Step 4:** Run tests. Expected: PASS. Then run the full `swift test`: all green.
- [ ] **Step 5: Commit** `feat: conversation coordinator`

### Task 9: Jarvis-lite UI

**Files:**
- Create: `Sources/Jarvis/UI/Theme.swift`, `ReactorOrb.swift`, `ChatView.swift`, `MessageRow.swift`, `ConfirmCard.swift`, `HUDPanel.swift`, `SettingsView.swift`
- Modify: `Sources/Jarvis/JarvisApp.swift`

**Interfaces:**
- Consumes: `Coordinator` (all public members), `ChatMessage`, `JarvisState`, `PendingConfirmation`
- Theme values: background `#05080C`, panel `#0B1219`, accent cyan `#29D3FF`, accent dim `#1A6E85`, text `#D8F3FF`, danger `#FF5A5A`. Headers use `.system(.caption, design: .monospaced)` with uppercase tracking 2. Body is the system font.
- `ReactorOrb(state:)` is 3 concentric strokes with a cyan glow (shadow), animated with `TimelineView`. Idle is a slow breathing pulse. Listening is a faster pulse whose radius follows a `level` value (0…1, optional). Thinking is a rotating arc segment. Speaking is a ripple. Keep it simple, with no images.
- `ChatView`: a header ("J.A.R.V.I.S." + small orb + "New conversation" button), a scrolling `MessageRow` list (markdown via `AttributedString(markdown:)`; tool rows as small dim chips; system rows in danger color), `ConfirmCard` above the input when `pending != nil` (summary + "Approve" / "Deny"), and a text field where Enter calls `sendText`.
- `HUDPanel`: a borderless, non-activating `NSPanel` (`.nonactivatingPanel`, level `.statusBar`, joins all spaces) centered near the top of the screen that has the mouse. It holds the orb, `partialTranscript` and the pending summary. It shows whenever `state != .idle` during a voice turn, and fades out 1.5 s after it returns to idle.
- `SettingsView`: `KeyboardShortcuts.Recorder("Push-to-talk", name: .pushToTalk)`, a voice picker (Ryan / Thomas / System), a model picker (`sonnet` / `opus` / `haiku`), and a "Launch at login" toggle bound to `SMAppService.mainApp` register/unregister. Changing voice or model rebuilds the speaker or bridge on the next turn.

- [ ] **Step 1: Implement** the views and wire them into `JarvisApp`. Use `Window("Jarvis", id: "chat")`, a `MenuBarExtra` with Open / New conversation / Settings / Quit, and a `Settings` scene. Build the `Coordinator` at app start with `ClaudeLocator.find()` (nil → setup message), `SpeechOutput(primary: EdgeSynth(voice), fallback: SystemFallbackVoice())`, `SpeechInput()` and `ChatStore(default)`.
- [ ] **Step 2: Verify:** `swift build` succeeds, then `scripts/bundle.sh && open build/Jarvis.app`. Open the chat window, type "what time is it in Tokyo?" and get a streamed reply in the themed chat. The orb animates through thinking → idle.
- [ ] **Step 3: Commit** `feat: jarvis-lite chat window, HUD and settings`

### Task 10: Hotkey, end-to-end check, README

**Files:**
- Create: `Sources/Jarvis/Hotkey.swift`, `README.md`
- Modify: `Sources/Jarvis/JarvisApp.swift`

**Interfaces:**
- Consumes: `Coordinator.hotkeyDown()`, `Coordinator.hotkeyUp()`
- Produces: `extension KeyboardShortcuts.Name { static let pushToTalk = Self("pushToTalk", default: .init(.space, modifiers: [.option])) }`

- [ ] **Step 1: Implement:** `KeyboardShortcuts.onKeyDown(for: .pushToTalk) { Task { await coordinator.hotkeyDown() } }`, and the same with `onKeyUp` → `hotkeyUp()`. Ignore key-repeat downs while already listening.
- [ ] **Step 2: README.** Cover: install Claude Code and sign in with your subscription (Task 0 steps 1–2); authorize Gmail, Calendar and Drive in claude.ai › Settings › Connectors; run `scripts/bundle.sh`, then copy `build/Jarvis.app` to `/Applications`; on first use, grant Microphone and Speech Recognition; hold ⌥Space to talk; change settings from the menu bar.
- [ ] **Step 3: Run the spec's manual end-to-end checks** from `/Applications/Jarvis.app` and record pass or fail for each in the commit message:
  1. Text "what time is it in Tokyo?" gets a streamed reply.
  2. Hold ⌥Space and say "what's on my calendar tomorrow?". The HUD shows the transcript and the British voice speaks the answer.
  3. "Create a file on my desktop called test.txt" shows the card and a spoken prompt. "No" blocks it, and repeating then saying "yes" creates it.
  4. ⌥Space during speech interrupts it.
  5. Wi-Fi off mid-session: speech falls back to the system voice. The Claude error shows as a system message and the app doesn't hang.
  6. Quit and relaunch: history and session resume. After enabling Launch at login and logging out and back in, the app starts.
- [ ] **Step 4: Commit** `feat: push-to-talk hotkey, README, e2e verified`
