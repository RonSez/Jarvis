import Carbon.HIToolbox
import Foundation
import Testing
@testable import JarvisCore

struct ShortcutTests {
    private func freshDefaults() -> UserDefaults {
        let name = "ShortcutTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func defaultIsOptionSpace() {
        let s = Shortcut.pushToTalkDefault
        #expect(s.keyCode == UInt32(kVK_Space))
        #expect(s.modifiers == UInt32(optionKey))
        #expect(s.displayString == "⌥Space")
        #expect(s.hasRequiredModifier)
    }

    @Test func displayOrdersModifiersAndUsesLabel() {
        let s = Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | shiftKey | controlKey), key: "k")
        #expect(s.displayString == "⌃⇧⌘K")
        #expect(Shortcut(keyCode: UInt32(kVK_F5), modifiers: UInt32(optionKey)).displayString == "⌥F5")
        #expect(Shortcut(keyCode: 200, modifiers: UInt32(cmdKey)).displayString == "⌘Key 200")
    }

    @Test func shiftAloneIsNotEnough() {
        #expect(!Shortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey), key: "a").hasRequiredModifier)
        #expect(!Shortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: 0, key: "a").hasRequiredModifier)
    }

    @Test func loadsDefaultWhenMissingOrCorrupt() {
        let d = freshDefaults()
        #expect(Shortcut.load(from: d) == .pushToTalkDefault)
        d.set(Data("junk".utf8), forKey: Shortcut.defaultsKey)
        #expect(Shortcut.load(from: d) == .pushToTalkDefault)
    }

    @Test func roundTripsThroughDefaults() {
        let d = freshDefaults()
        let s = Shortcut(keyCode: UInt32(kVK_ANSI_J), modifiers: UInt32(controlKey | optionKey), key: "j")
        s.save(to: d)
        #expect(Shortcut.load(from: d) == s)
        #expect(Shortcut.load(from: d).displayString == "⌃⌥J")
    }

    @Test func standardSystemShortcutsAreReserved() {
        let cmd = UInt32(cmdKey)
        let codes = [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_A, kVK_ANSI_Z,
                     kVK_ANSI_S, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_F, kVK_ANSI_H, kVK_ANSI_M,
                     kVK_Tab, kVK_Space]
        for code in codes {
            #expect(Shortcut(keyCode: UInt32(code), modifiers: cmd).isReservedBySystem, "\(code)")
        }
        // Non-US layout: the letter typed counts even if the physical key differs.
        #expect(Shortcut(keyCode: UInt32(kVK_ANSI_Q), modifiers: cmd, key: "a").isReservedBySystem)
        #expect(!Shortcut(keyCode: UInt32(kVK_ANSI_J), modifiers: cmd, key: "j").isReservedBySystem)
        #expect(!Shortcut(keyCode: UInt32(kVK_ANSI_Q), modifiers: cmd | UInt32(optionKey), key: "q").isReservedBySystem)
        #expect(!Shortcut.pushToTalkDefault.isReservedBySystem)
        #expect(!Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey)).isReservedBySystem)
    }
}
