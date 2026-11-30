import AppKit
import Carbon.HIToolbox
import JarvisCore
import os
import SwiftUI

private let log = Logger(subsystem: "com.personal.jarvis", category: "hotkey")

/// Global push-to-talk shortcut via Carbon `RegisterEventHotKey`, reporting both press and release.
@MainActor
final class HotkeyManager: ObservableObject {
    @Published private(set) var shortcut: Shortcut
    /// Set when the shortcut couldn't be registered (e.g. another app owns it).
    @Published private(set) var error: String?

    var onKeyDown: (() -> Void)?
    var onKeyUp: (() -> Void)?

    nonisolated static let signature: OSType = 0x4A52_5653  // 'JRVS'
    private let defaults: UserDefaults
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var isDown = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        shortcut = Shortcut.load(from: defaults)
        installHandler()
        register()
    }

    isolated deinit {
        unregister()
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    func setShortcut(_ new: Shortcut) {
        shortcut = new
        new.save(to: defaults)
        register()
    }

    /// Stops the shortcut from firing (while recording a new one).
    func suspend() { unregister() }
    func resume() { register() }

    private func installHandler() {
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let status = InstallEventHandler(
            GetApplicationEventTarget(), hotkeyCallback, specs.count, &specs,
            Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        if status != noErr {
            log.error("InstallEventHandler failed: OSStatus \(status)")
            error = "Couldn't listen for the shortcut (error \(status))."
        }
    }

    private func register() {
        unregister()
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRef = ref
            error = nil
            log.info("Registered push-to-talk \(self.shortcut.displayString, privacy: .public)")
        } else {
            log.error("RegisterEventHotKey \(self.shortcut.displayString, privacy: .public) failed: OSStatus \(status)")
            error = status == eventHotKeyExistsErr
                ? "\(shortcut.displayString) is already used by another app. Record a different shortcut."
                : "Couldn't register \(shortcut.displayString) (error \(status))."
        }
    }

    private func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        // Never leave Jarvis listening because the release went to a shortcut that no longer exists.
        if isDown {
            isDown = false
            onKeyUp?()
        }
    }

    fileprivate func handle(kind: UInt32) {
        switch Int(kind) {
        case kEventHotKeyPressed:
            guard !isDown else { return }  // key repeat
            isDown = true
            onKeyDown?()
        case kEventHotKeyReleased:
            guard isDown else { return }
            isDown = false
            onKeyUp?()
        default: break
        }
    }
}

/// Carbon delivers hot key events on the main thread.
private let hotkeyCallback: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
    guard status == noErr, id.signature == HotkeyManager.signature else { return OSStatus(eventNotHandledErr) }
    let kind = GetEventKind(event)
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    MainActor.assumeIsolated { manager.handle(kind: kind) }
    return noErr
}

// MARK: Recorder

/// Captures the next key press (with modifiers) in the app as the new shortcut. Esc cancels.
@MainActor
final class ShortcutRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var message: String?

    private var monitor: Any?
    private weak var hotkey: HotkeyManager?

    func start(_ hotkey: HotkeyManager) {
        guard !isRecording else { return }
        self.hotkey = hotkey
        hotkey.suspend()  // so pressing the current shortcut is recorded, not triggered
        isRecording = true
        message = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    func cancel() {
        guard isRecording else { return }
        finish()
        hotkey?.resume()
    }

    /// Returns true when the event was consumed.
    private func handle(_ event: NSEvent) -> Bool {
        guard isRecording else { return false }
        if Int(event.keyCode) == kVK_Escape {
            message = nil
            cancel()
            return true
        }
        let shortcut = Shortcut(
            keyCode: UInt32(event.keyCode),
            modifiers: Self.carbonModifiers(event.modifierFlags),
            key: event.charactersIgnoringModifiers ?? "")
        guard shortcut.hasRequiredModifier else {
            message = "Include ⌘, ⌥ or ⌃. Esc cancels."
            return true
        }
        guard !shortcut.isReservedBySystem else {
            message = "\(shortcut.displayString) is a standard macOS shortcut. Try another. Esc cancels."
            return true
        }
        message = nil
        finish()
        hotkey?.setShortcut(shortcut)
        return true
    }

    private func finish() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        return m
    }
}

/// Settings row: current shortcut plus a "Record…" button.
struct ShortcutRecorderRow: View {
    @ObservedObject var hotkey: HotkeyManager
    @StateObject private var recorder = ShortcutRecorder()

    var body: some View {
        LabeledContent("Push-to-talk") {
            HStack(spacing: 10) {
                Text(recorder.isRecording ? "Press a shortcut…" : hotkey.shortcut.displayString)
                    .monospaced()
                    .foregroundStyle(recorder.isRecording ? Theme.accent : Theme.text)
                Button(recorder.isRecording ? "Cancel" : "Record…") {
                    if recorder.isRecording { recorder.cancel() } else { recorder.start(hotkey) }
                }
            }
        }
        .onDisappear { recorder.cancel() }
        if let message = recorder.message ?? hotkey.error {
            Text(message).font(.caption).foregroundStyle(Theme.danger)
        }
    }
}
