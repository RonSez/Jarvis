import Carbon.HIToolbox
import Foundation

/// A global keyboard shortcut: Carbon virtual key code plus Carbon modifier flags (`optionKey`, …).
/// `key` is the label captured when it was recorded (layout-dependent), used for non-special keys.
public struct Shortcut: Codable, Equatable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32
    public var key: String

    public init(keyCode: UInt32, modifiers: UInt32, key: String = "") {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    public static let defaultsKey = "jarvis.hotkey"
    /// ⌥Space.
    public static let pushToTalkDefault = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))

    /// Only these modifiers count; anything else (caps lock, …) is dropped.
    public static let relevantModifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)

    /// At least one of ⌃⌥⌘ (Shift alone would swallow ordinary typing).
    public var hasRequiredModifier: Bool { modifiers & UInt32(controlKey | optionKey | cmdKey) != 0 }

    /// Standard shortcuts every app (or macOS itself) uses: ⌘Q, ⌘W, ⌘C, ⌘V, ⌘X, ⌘A, ⌘Z, ⌘S, ⌘N,
    /// ⌘O, ⌘P, ⌘F, ⌘H, ⌘M, ⌘Tab and ⌘Space. Only ⌘ with no other modifier counts.
    private static let systemKeyCodes: Set<Int> = [
        kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_A, kVK_ANSI_Z, kVK_ANSI_S,
        kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_F, kVK_ANSI_H, kVK_ANSI_M, kVK_Tab, kVK_Space,
    ]

    /// True for a standard system shortcut (see `systemKeyCodes`) that must not be taken over.
    /// Matches the physical key or, on non-US layouts, the typed letter.
    public var isReservedBySystem: Bool {
        guard modifiers & Self.relevantModifiers == UInt32(cmdKey) else { return false }
        return Self.systemKeyCodes.contains(Int(keyCode)) || Self.systemLetters.contains(key.lowercased())
    }

    private static let systemLetters: Set<String> = ["q", "w", "c", "v", "x", "a", "z", "s", "n", "o", "p", "f", "h", "m"]

    /// e.g. "⌥Space", "⌃⇧K".
    public var displayString: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + keyName
    }

    var keyName: String {
        if let name = Self.specialKeys[Int(keyCode)] { return name }
        if !key.isEmpty { return key.uppercased() }
        return "Key \(keyCode)"
    }

    private static let specialKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "Esc", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "PgUp", kVK_PageDown: "PgDn",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    // MARK: Persistence

    /// The saved shortcut, or the default when nothing (or something unreadable) is saved.
    public static func load(from defaults: UserDefaults) -> Shortcut {
        guard let data = defaults.data(forKey: defaultsKey),
              let shortcut = try? JSONDecoder().decode(Shortcut.self, from: data)
        else { return pushToTalkDefault }
        return shortcut
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
