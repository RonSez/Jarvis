# Jarvis

A macOS menu-bar assistant backed by Claude Code. Hold a shortcut to talk, release to send; Jarvis answers in a British voice. You can also type in the chat window.

Requires macOS 26. It builds with the Command Line Tools alone (`xcode-select --install`); Xcode isn't needed.

## Setup

1. **Install Claude Code** and sign in with your Claude subscription:
   ```sh
   curl -fsSL https://claude.ai/install.sh | bash
   claude   # choose the subscription login and finish signing in, then quit
   ```
   Check it with `echo hi | claude -p`. Jarvis uses your subscription, so leave `ANTHROPIC_API_KEY` unset.
2. **Connect Gmail, Calendar and Drive** (optional) at claude.ai › Settings › Connectors. Jarvis uses whatever connectors your account has authorized.
3. **Build and install:**
   ```sh
   scripts/bundle.sh
   cp -R build/Jarvis.app /Applications/
   open /Applications/Jarvis.app
   ```
   Jarvis has a Dock icon (click it to open the chat) and a menu-bar icon (hexagon). To keep it in the Dock, right-click the icon › Options › Keep in Dock. To regenerate the icon: `swift scripts/make-icon.swift AppIcon.png`, then rebuild `Resources/AppIcon.icns` with `sips` + `iconutil`.
4. **First use:** macOS asks for Microphone and Speech Recognition access the first time you talk. Allow both. If you denied them, re-enable Jarvis in System Settings › Privacy & Security. Each rebuild with `scripts/bundle.sh` is signed ad hoc, so macOS treats it as a new app and asks for these permissions again.

## Use

- **Talk:** hold **⌥Space**, speak, release. Press it while Jarvis is speaking to interrupt.
- **Type:** click the Dock icon, or menu bar › Open Jarvis.
- **Approvals:** before actions such as writing files, Jarvis shows a card with the exact command, path or input, and asks aloud. Answer by clicking, or hold the shortcut and say "yes" or "no".
- **Read-only shell commands run without asking:** simple commands such as `ls`, `cat`, `grep`, `find` (search options only), `du`, `mdfind` or `defaults read`, optionally joined with `|`, `;` or `&&`. Anything else, or any command using shell features the checker doesn't fully understand, still asks. The rules are in `Sources/JarvisCore/Permissions/ReadOnlyCommand.swift`.

## Settings

Open them from menu bar › Settings… (⌘,):

- **Push-to-talk:** click Record… and press the new shortcut. It must include ⌘, ⌥ or ⌃, and can't be a standard shortcut such as ⌘Q or ⌘C. Esc cancels.
- **Voice:** Ryan (default), Thomas, or System.
- **Model:** sonnet (default), opus, or haiku.
- **Launch at login:** works best when the app is in /Applications.

## Voice fallback

Ryan and Thomas are online Microsoft Edge voices. If they can't be reached, Jarvis falls back to the macOS Daniel voice. For a better fallback, download an enhanced en-GB voice in System Settings › Accessibility › Spoken Content › System Voice › Manage Voices.

## Development

```sh
swift build
swift test
```
