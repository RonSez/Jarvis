import JarvisCore
import ServiceManagement
import SwiftUI

/// UserDefaults keys and choices shared by the settings UI and the app model.
enum SettingsKey {
    static let voice = "jarvis.voice"
    static let model = "jarvis.model"

    static let defaultVoice = EdgeTTS.defaultVoice
    static let systemVoice = "system"
    static let defaultModel = "sonnet"

    static let voices: [(id: String, label: String)] = [
        (EdgeTTS.defaultVoice, "Ryan"),
        (EdgeTTS.alternateVoice, "Thomas"),
        (systemVoice, "System"),
    ]
    static let models = ["sonnet", "opus", "haiku"]
}

/// Mirrors `SMAppService.mainApp` for the "Launch at login" toggle.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var enabled = SMAppService.mainApp.status == .enabled
    @Published private(set) var error: String?

    func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        enabled = SMAppService.mainApp.status == .enabled
    }
}

struct SettingsView: View {
    let model: AppModel
    @AppStorage(SettingsKey.voice) private var voice = SettingsKey.defaultVoice
    @AppStorage(SettingsKey.model) private var claudeModel = SettingsKey.defaultModel
    @StateObject private var login = LoginItem()

    var body: some View {
        Form {
            Section {
                ShortcutRecorderRow(hotkey: model.hotkey)
                Picker("Voice", selection: $voice) {
                    ForEach(SettingsKey.voices, id: \.id) { Text($0.label).tag($0.id) }
                }
                Picker("Model", selection: $claudeModel) {
                    ForEach(SettingsKey.models, id: \.self) { Text($0).tag($0) }
                }
            } header: {
                Text("Jarvis").themeHeader()
            }
            Section {
                Toggle("Launch at login", isOn: Binding(get: { login.enabled }, set: { login.set($0) }))
                if let error = login.error {
                    Text(error).font(.caption).foregroundStyle(Theme.danger)
                }
            } header: {
                Text("System").themeHeader()
            }
        }
        .formStyle(.grouped)
        .tint(Theme.accent)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .preferredColorScheme(.dark)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: voice) { model.voiceChanged(voice) }
        .onChange(of: claudeModel) { model.modelChanged(claudeModel) }
    }
}
