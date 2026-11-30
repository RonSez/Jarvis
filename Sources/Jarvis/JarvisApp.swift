import AppKit
import Foundation
import JarvisCore
import SwiftUI

@main
struct JarvisApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Jarvis", systemImage: "circle.hexagongrid.circle") {
            MenuContent(coordinator: model.coordinator)
        }

        Window("Jarvis", id: "chat") {
            ChatView(coordinator: model.coordinator)
        }
        .defaultSize(width: 520, height: 680)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            SettingsView(model: model)
        }
    }
}

private struct MenuContent: View {
    let coordinator: Coordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Open Jarvis") {
            openWindow(id: "chat")
            NSApp.activate()
        }
        Button("New conversation") { coordinator.newConversation() }
        Button("Settings…") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit Jarvis") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// Builds the coordinator and its parts from the saved settings, and swaps them when settings change.
@MainActor
final class AppModel: ObservableObject {
    let coordinator: Coordinator
    let hotkey = HotkeyManager()
    private let hud: HUDController
    /// Hotkey calls run one after another, so a quick tap can't run hotkeyUp before hotkeyDown.
    private var hotkeyChain: Task<Void, Never>?

    init() {
        let defaults = UserDefaults.standard
        let voice = defaults.string(forKey: SettingsKey.voice) ?? SettingsKey.defaultVoice
        let model = defaults.string(forKey: SettingsKey.model) ?? SettingsKey.defaultModel
        coordinator = Coordinator(
            brain: Self.makeBrain(model: model),
            speaker: Self.makeSpeaker(voice: voice),
            listener: SpeechInput(),
            store: ChatStore(fileURL: ChatStore.defaultURL))
        hud = HUDController(coordinator: coordinator)
        hotkey.onKeyDown = { [weak self] in self?.enqueueHotkey { await $0.hotkeyDown() } }
        hotkey.onKeyUp = { [weak self] in self?.enqueueHotkey { await $0.hotkeyUp() } }
    }

    private func enqueueHotkey(_ action: @escaping @MainActor (Coordinator) async -> Void) {
        let previous = hotkeyChain
        let coordinator = coordinator
        hotkeyChain = Task {
            await previous?.value
            await action(coordinator)
        }
    }

    func voiceChanged(_ voice: String) {
        coordinator.setSpeaker(Self.makeSpeaker(voice: voice))
    }

    func modelChanged(_ model: String) {
        coordinator.setBrain(Self.makeBrain(model: model))
    }

    /// nil when Claude Code isn't installed; the coordinator then explains how to set it up.
    private static func makeBrain(model: String) -> Brain? {
        guard let executable = ClaudeLocator.find() else { return nil }
        return ClaudeBridge(executable: executable, model: model, workingDirectory: ClaudeBridge.workspaceDirectory())
    }

    private static func makeSpeaker(voice: String) -> Speaker {
        let primary: Synth = voice == SettingsKey.systemVoice ? NoSynth() : EdgeSynth(voice: voice)
        return SpeechOutput(primary: primary, fallback: SystemFallbackVoice())
    }
}

/// "System" voice: the primary synth always fails, so SpeechOutput uses the system fallback voice.
private struct NoSynth: Synth {
    struct Unavailable: Error {}
    func synthesize(_ text: String) async throws -> Data { throw Unavailable() }
}
