import SwiftUI
import TexoCore

struct AgentMarkdownImagePlaceholder: View {
    let name: String
    let failure: String?
    var awaitingRemoteHost: String? = nil
    let location: String
    let maxWidth: CGFloat
    let retry: () -> Void
    @State private var showsDetails = false

    private var isAwaitingRemoteLoad: Bool {
        failure == nil && awaitingRemoteHost != nil
    }

    var body: some View {
        HStack(spacing: DesignTokens.Space.small) {
            ZStack {
                RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.mutedText.opacity(0.08))
                if failure == nil && !isAwaitingRemoteLoad {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: MacType.title)).foregroundStyle(AppTheme.mutedText)
                }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                if let host = awaitingRemoteHost, failure == nil {
                    Text(L10n.tr("Remote Image"))
                        .fontWeight(.medium)
                    Text(L10n.tr("Click to load from %@", host))
                        .foregroundStyle(AppTheme.mutedText)
                        .lineLimit(1).truncationMode(.middle)
                        .help(location)
                } else {
                    Text(L10n.tr(failure == nil ? "Loading image" : "Image Unavailable"))
                        .fontWeight(.medium)
                    Text(L10n.tr(name.isEmpty ? "Image" : name))
                        .foregroundStyle(AppTheme.mutedText)
                        .lineLimit(1).truncationMode(.middle)
                        .help(name)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            if let host = awaitingRemoteHost, failure == nil {
                Button(L10n.tr("Load Image"), action: retry)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .help(L10n.tr("Load Remote Image"))
                    .accessibilityLabel(L10n.tr("Load remote image from %@", host))
                Button { showsDetails = true } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(AppTheme.mutedText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("View Image Loading Details"))
                .accessibilityLabel(L10n.tr("View image loading details: %@", name))
                .popover(isPresented: $showsDetails) { details }
            } else if failure != nil {
                Button("Retry", action: retry)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .help("Reload Image")
                    .accessibilityLabel(L10n.tr("Reload image: %@", name))
                Button { showsDetails = true } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(AppTheme.mutedText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("View Image Loading Details")
                .accessibilityLabel(L10n.tr("View image loading details: %@", name))
                .popover(isPresented: $showsDetails) { details }
            }
        }
        .font(.system(size: MacType.secondary))
        .padding(12)
        .frame(maxWidth: maxWidth, alignment: .leading)
        .background(AppTheme.mutedText.opacity(0.04), in: RoundedRectangle(cornerRadius: MacRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: MacRadius.medium).strokeBorder(AppTheme.mutedText.opacity(0.16))
        }
        .contentShape(RoundedRectangle(cornerRadius: MacRadius.medium))
        .onTapGesture {
            if isAwaitingRemoteLoad { retry() }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Image Loading Details").font(.headline)
                Spacer()
                Button("Close") { showsDetails = false }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                    Text(L10n.tr(name.isEmpty ? "Image" : name)).fontWeight(.medium)
                    if let failure, !failure.isEmpty {
                        Text(FeedbackText.diagnostics(failure))
                    } else if let host = awaitingRemoteHost {
                        Text(L10n.tr("Click to load from %@", host))
                    }
                    Text(FeedbackText.diagnostics(location))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(AppTheme.mutedText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
        }
        .font(.system(size: MacType.secondary))
        .padding(16)
        .frame(width: 320)
    }
}
