import JarvisCore
import SwiftUI

/// One chat line: user and Jarvis bubbles, tool chips, system warnings.
struct MessageRow: View {
    let message: ChatMessage

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(message.text)
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.accentDim.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
            }
        case .jarvis:
            HStack {
                Text(Self.markdown(message.text))
                    .foregroundStyle(Theme.text)
                    .tint(Theme.accent)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .themePanel()
                Spacer(minLength: 60)
            }
        case .tool:
            HStack {
                Text(message.text)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Theme.accentDim)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .overlay(Capsule().strokeBorder(Theme.accentDim.opacity(0.6), lineWidth: 1))
                Spacer()
            }
        case .system:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                Text(message.text).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .foregroundStyle(Theme.danger)
        }
    }

    /// Inline markdown (bold, code, links) with line breaks kept; falls back to plain text.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
