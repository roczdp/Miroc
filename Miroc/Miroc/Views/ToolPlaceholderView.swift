import SwiftUI

struct ToolPlaceholderView: View {
    let tool: MediaTool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(LocalizedStringKey(tool.group?.titleKey ?? "Tools"))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(tool.titleKey))
            }
            .font(.callout)
            .padding(.horizontal, 32)
            .padding(.top, 24)

            Spacer(minLength: 32)

            VStack(spacing: 20) {
                Image(systemName: tool.symbol)
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.tint)
                    .frame(width: 100, height: 100)
                    .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 26))
                    .accessibilityHidden(true)

                VStack(spacing: 10) {
                    Text(LocalizedStringKey(tool.titleKey))
                        .font(.system(size: 28, weight: .semibold))
                        .multilineTextAlignment(.center)

                    Text(LocalizedStringKey(tool.descriptionKey))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 380)
                }

                Label("Coming soon", systemImage: "clock")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.quaternary, in: Capsule())

                Text("Your workspace is taking shape. This tool will be available in a future update.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity)

            Spacer(minLength: 32)
            Spacer(minLength: 0)
                .frame(height: 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}
