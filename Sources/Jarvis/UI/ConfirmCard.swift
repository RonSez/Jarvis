import SwiftUI

/// Asks the user to approve or deny a pending action.
struct ConfirmCard: View {
    let summary: String
    let onApprove: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Confirmation required").themeHeader(Theme.danger)
            Text(summary)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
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
