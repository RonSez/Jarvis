import JarvisCore
import SwiftUI

/// Text typed in the chat input. A class so it compiles without the `@State` macro.
@MainActor
final class ChatInput: ObservableObject {
    @Published var text = ""
}

/// The main chat window: header, transcript, confirmation card and input.
struct ChatView: View {
    let coordinator: Coordinator
    @StateObject private var input = ChatInput()
    @FocusState private var inputFocused: Bool
    @Environment(\.appearsActive) private var appearsActive

    /// Idle breathing stops while the window is in the background; activity still animates.
    private var orbPaused: Bool { coordinator.state == .idle && !appearsActive }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.accentDim.opacity(0.5))
            transcript
            if let pending = coordinator.pending {
                ConfirmCard(
                    summary: pending.summary,
                    detail: pending.detail,
                    queued: coordinator.confirmations.count - 1,
                    onApprove: { coordinator.resolvePending(true) },
                    onDeny: { coordinator.resolvePending(false) })
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            inputBar
        }
        .animation(.easeOut(duration: 0.2), value: coordinator.pending)
        .background(Theme.background)
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .frame(minWidth: 380, minHeight: 420)
        .onAppear { inputFocused = true }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ReactorOrb(state: coordinator.state, paused: orbPaused).frame(width: 26, height: 26)
            Text("J.A.R.V.I.S.").themeHeader()
            Spacer()
            Button("New conversation") { coordinator.newConversation() }
                .buttonStyle(ThemeButtonStyle(color: Theme.accentDim))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if coordinator.messages.isEmpty { emptyState }
                    ForEach(coordinator.messages) { MessageRow(message: $0) }
                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
                .padding(14)
            }
            .scrollContentBackground(.hidden)
            .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            .onChange(of: coordinator.messages.last) {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            ReactorOrb(state: coordinator.state, paused: orbPaused).frame(width: 96, height: 96)
            Text("At your service, sir").themeHeader(Theme.accentDim)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("Message Jarvis", text: $input.text)
                .textFieldStyle(.plain)
                .focused($inputFocused)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(isEmpty ? Theme.accentDim : Theme.accent)
            .disabled(isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .themePanel()
        .padding(14)
    }

    private static let bottomID = "bottom"

    private var isEmpty: Bool { input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard !isEmpty else { return }
        coordinator.sendText(input.text)
        input.text = ""
        inputFocused = true
    }
}
