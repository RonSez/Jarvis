import AppKit
import JarvisCore
import Observation
import SwiftUI

/// Small floating readout for voice turns: orb, live transcript, pending question, system notice.
struct HUDView: View {
    let coordinator: Coordinator

    var body: some View {
        HStack(spacing: 14) {
            // Idle only while fading out or hidden: no need to animate.
            ReactorOrb(state: coordinator.state, paused: coordinator.state == .idle)
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.label(coordinator.state)).themeHeader()
                if let pending = coordinator.pending {
                    Text(pending.summary + " — yes or no?")
                        .foregroundStyle(Theme.danger)
                        .lineLimit(2)
                } else if let notice = coordinator.hudNotice {
                    Text(notice.text)
                        .foregroundStyle(Theme.danger)
                        .lineLimit(2)
                        .truncationMode(.tail)
                } else if !coordinator.partialTranscript.isEmpty {
                    Text(coordinator.partialTranscript)
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: HUDPanel.size.width, height: HUDPanel.size.height)
        .background(Theme.background.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.accentDim, lineWidth: 1))
        .preferredColorScheme(.dark)
    }

    static func label(_ state: JarvisState) -> String {
        switch state {
        case .idle: "Standing by"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .speaking: "Speaking"
        }
    }
}

/// Borderless, non-activating panel that never takes focus or clicks.
final class HUDPanel: NSPanel {
    static let size = CGSize(width: 420, height: 92)

    init(coordinator: Coordinator) {
        super.init(contentRect: CGRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: HUDView(coordinator: coordinator))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Centers the panel near the top of the screen that has the mouse.
    func placeOnMouseScreen() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        setFrameOrigin(CGPoint(x: area.midX - Self.size.width / 2, y: area.maxY - Self.size.height - 24))
    }
}

/// Shows the HUD while a voice turn is active and fades it out 1.5 s after Jarvis goes idle.
/// A new system notice (mic denied, not signed in, …) shows it too, for at least 3 s.
@MainActor
final class HUDController {
    private let coordinator: Coordinator
    private let panel: HUDPanel
    private var hideTask: Task<Void, Never>?
    private var shown = false
    private var lastNotice: HUDNotice?
    private var noticeUntil = ContinuousClock.now
    private static let noticeDuration: Duration = .seconds(3)

    init(coordinator: Coordinator) {
        self.coordinator = coordinator
        panel = HUDPanel(coordinator: coordinator)
        observe()
    }

    private func observe() {
        withObservationTracking {
            update()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func update() {
        let notice = coordinator.hudNotice
        var freshNotice = false
        if notice != lastNotice {
            lastNotice = notice
            if notice != nil {
                noticeUntil = .now + Self.noticeDuration
                freshNotice = true
            }
        }
        let active = coordinator.state != .idle && coordinator.isVoiceTurn
        if active || freshNotice {
            hideTask?.cancel()
            hideTask = nil
            show()
        }
        if !active, shown, hideTask == nil {
            let delay = max(.seconds(1.5), noticeUntil - .now)
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.fadeOut()
            }
        }
    }

    private func show() {
        guard !shown else { return }  // already up (or fading in)
        shown = true
        panel.placeOnMouseScreen()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
    }

    private func fadeOut() {
        hideTask = nil
        shown = false
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; panel.animator().alphaValue = 0 }) { [weak self] in
            Task { @MainActor in
                guard let self, !self.shown else { return }
                self.panel.orderOut(nil)
            }
        }
    }
}
