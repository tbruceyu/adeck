import SwiftUI

struct AccountAvatarBadge: View {
    let account: StoredAccount
    var size: CGFloat = 38
    var accountCount: Int = 1
    var ringColor: Color = Theme.bg
    var showsAttentionDot: Bool = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Text(account.initials)
                .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    account.avatarColor.opacity(0.92),
                                    account.avatarColor
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                        )
                )
            if accountCount > 1 {
                let badgeMin = size <= 30 ? 14.0 : 16.0
                Text("\(accountCount)")
                    .font(.system(size: size <= 30 ? 9 : 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(Theme.primaryActionForeground)
                    .padding(.horizontal, 3.5)
                    .frame(minWidth: badgeMin, minHeight: badgeMin)
                    .background(Theme.primaryActionFill)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(ringColor, lineWidth: 1.5))
                    .offset(x: 3, y: 3)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showsAttentionDot {
                Circle()
                    .fill(Theme.attention)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(ringColor, lineWidth: 1.5))
                    .offset(x: 2, y: -1)
            }
        }
    }
}

struct AccountRowView: View {
    let account: StoredAccount
    let isActive: Bool
    let onSelect: () -> Void
    let onSignOut: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    AccountAvatarBadge(account: account, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(account.login.user.username)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if isActive {
                                Text("Active")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Theme.success)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Theme.success.opacity(0.12))
                                    .clipShape(Capsule())
                            }
                        }
                        Text(account.serverHostDisplay)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if isActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Theme.accentForeground)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onSignOut {
                Button(action: onSignOut) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 32, height: 32)
                        .background(Theme.surfaceDeep)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Log out \(account.login.user.username)"))
            }
        }
        .padding(.vertical, 10)
    }
}

struct AddAccountSheet: View {
    @ObservedObject var store: MobileStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LoginView(store: store, mode: .addAccount) {
                dismiss()
            }
            .navigationTitle("Add account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct AccountNoticeBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Theme.accent)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(12)
        .card(fill: Theme.surface, cornerRadius: 12)
    }
}
