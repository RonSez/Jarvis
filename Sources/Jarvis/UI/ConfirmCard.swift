import SwiftUI

/// Asks the user to approve or deny a pending action, showing exactly what will run.
struct ConfirmCard: View {
    let summary: String
    /// Full command, path or tool input (monospaced, selectable, scrolls when long).
    let detail: String
    /// Further requests waiting behind this one.
    var queued = 0
    let onApprove: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Confirmation required").themeHeader(Theme.danger)
                Spacer()
                if queued > 0 {
                    Text("+\(queued) more").font(.caption).foregroundStyle(Theme.accentDim)
                }
            }
            Text(summary)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if !detail.isEmpty && detail != summary {
                ScrollView {
                    Text(detail)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
                .background(Theme.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }
            HStack {
                Spacer()
                Button("Deny", action: onDeny)
                    .buttonStyle(ThemeButtonStyle(color: Theme.danger))
                Button("Approve", action: onApprove)
                    .buttonStyle(ThemeButtonStyle())
            }
        }
        .padding(12)
        .themePanel(border: Theme.danger)
    }
}
