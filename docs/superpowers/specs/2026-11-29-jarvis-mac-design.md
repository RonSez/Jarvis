# Jarvis for macOS — Design

## Context
You want a personal Iron Man–style Jarvis on your MacBook, similar in spirit to the open-source Jarvis projects. The AI must run in the cloud on your **Claude subscription**, not on API credits and not on a local model. It must be easy to reach, speak with a British "Jarvis" voice, have a **hold-to-talk global shortcut** that listens and answers out loud, and offer a **text chat** for times you can't speak. It should be able to act on your Mac and your accounts (calendar, email, and so on), and ask before doing anything with consequences.

Starting point: `/Users/ronsezganov/dev/Jarvis` is empty. Node and the `claude` CLI are not installed. Swift and python3 are.

## Approaches (decided)
- **A. Native Swift menu-bar app:** light, with first-class hotkey, mic and permissions.
- **B. Electron/Tauri:** flashier web UI, but heavy.
- **C. Python/PyQt:** hard to package as a Mac app.

**Your pick:** A combination of A and B. A native Swift/SwiftUI app that stays light, styled like the movie Jarvis (dark, cyan glow, reactor orb) without going overboard. The UI is easy to restyle later.

## Goals
- A menu-bar app that launches at login, with a chat window opened from the menu-bar icon or a shortcut.
- **Hold-to-talk** global shortcut (default ⌥Space, changeable). While held, Jarvis listens and a small HUD orb shows it. On release, Jarvis transcribes, thinks, and replies out loud and in the chat.
- Text chat that shares the same conversation as voice.
- The brain is Claude Code, signed in with your Pro/Max subscription. That gives Mac actions (files, apps, shell, web search) and your claude.ai connectors (Gmail, Calendar, Drive) with no custom integrations.
- A Jarvis persona: addresses you as "sir", is dry and witty, and keeps spoken answers short (details go to the chat).
- **Ask before acting:** reading and searching run freely. Sending, deleting, writing files and shell commands need your yes, by clicking or saying "yes".
- Everything free apart from the subscription you already pay for.

## Non-goals / anti-goals
- No local LLM and no Anthropic API key or billing.
- No wake word ("Hey Jarvis") in v1. Hold-to-talk only.
- Not distributed to other people. Personal use only, which is how a subscription may be used through Claude Code.
- Failure even if it "works": slow replies (long silence before it speaks), or acting on email or files without asking.

## Architecture
```
[Hotkey hold] → Mic → Apple Speech (on-device STT) → text ─┐
[Chat input]  ─────────────────────────────────────────────┤
                                                           ▼
                          ClaudeBridge: persistent `claude` CLI subprocess
                          (stream-json in/out, Jarvis system prompt,
                           session kept across turns, permission hook)
                                                           │ streamed text
                                   ┌───────────────────────┴──────────┐
                                   ▼                                  ▼
                        Chat window (SwiftUI)          Sentence splitter → TTS → speaker
```

### Components (Swift package / Xcode project `Jarvis`)
1. **App shell:** a SwiftUI `MenuBarExtra` with a chat `Window`, launch at login (`SMAppService`), and a settings pane (shortcut, voice, model).
2. **HotkeyManager:** the `KeyboardShortcuts` package (sindresorhus). `onKeyDown` starts listening and `onKeyUp` stops and sends.
3. **SpeechInput:** `AVAudioEngine` plus Apple's on-device speech framework (`SpeechAnalyzer`/`SpeechTranscriber` on current macOS, `SFSpeechRecognizer` as fallback). Shows live partial text in the HUD.
4. **ClaudeBridge:** keeps one long-lived `claude` process (`-p --input-format stream-json --output-format stream-json --verbose`, `--append-system-prompt <Jarvis persona>`, `--model` set in settings, with Sonnet as default for speed). It parses streamed assistant text and tool events, and offers "New conversation" (restart/new session) and resume of the last session on launch.
5. **Permissions:** read-only tools (Read, Glob, Grep, WebSearch, WebFetch, connector read tools) are allow-listed. Every other tool goes through Claude Code's permission-prompt mechanism (a `--permission-prompt-tool` backed by a tiny local MCP server, or a PreToolUse hook) into the app. The app shows a confirm card and, in voice mode, Jarvis asks "Shall I proceed, sir?" and waits for a spoken or clicked yes or no. The builder picks the exact mechanism, but the behaviour is fixed.
6. **SpeechOutput (TTS):** speaks sentence by sentence as text streams in, so the reply starts within about a second of the first sentence.
   - Default: **Microsoft Edge neural TTS** (`en-GB-RyanNeural`), free and cloud-hosted, called over its websocket from Swift.
   - Fallback: the macOS built-in British voice (Daniel or a premium one), used automatically if Edge fails, since Edge is an unofficial endpoint.
   - Optional later: **Kokoro `bm_george`** (free, the "George" voice), so you can compare by ear.
   - Pressing the hotkey while Jarvis is talking interrupts him.
7. **UI (Jarvis-lite):** near-black background, cyan/teal accents, monospaced headers, and a glowing reactor orb whose animation shows idle / listening / thinking / speaking. The chat shows markdown messages, small "using tool…" chips and confirm cards. A floating HUD (orb plus live transcript) appears near the top of the screen during voice mode.

### One-time setup (in the plan)
Install the Claude Code CLI (native installer) and run `claude` → sign in with your subscription. Authorize the Gmail, Calendar and Drive connectors in claude.ai settings. Grant macOS Microphone, Speech Recognition and (if needed) Accessibility permissions.

## Left to the builder
The exact permission-routing mechanism, Edge TTS protocol details, how the HUD behaves across multiple displays, project layout and tests.

## Verification
- Unit tests: the sentence splitter, the stream-json parser (against recorded CLI output), and the permission decision logic.
- Manual end-to-end:
  1. Type "what time is it in Tokyo?" and get a streamed reply in the chat.
  2. Hold ⌥Space and say "what's on my calendar tomorrow?". The HUD shows the transcript and Jarvis speaks the answer in the British voice.
  3. "Create a file on my desktop called test.txt" triggers a confirm card or spoken prompt. Saying no blocks it and saying yes creates it.
  4. Hotkey while Jarvis is speaking interrupts him.
  5. Kill the network for Edge TTS and confirm it falls back to the system voice.
  6. Quit and relaunch: the conversation resumes and the app starts at login.

## Next step after approval
Save this design to `docs/superpowers/specs/2026-11-29-jarvis-mac-design.md` (after `git init`), then write the step-by-step implementation plan with the superpowers writing-plans skill.
