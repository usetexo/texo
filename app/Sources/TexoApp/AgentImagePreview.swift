import TexoCore
import AppKit
import SwiftUI

struct AgentImagePreviewItem: Identifiable {
    let id = UUID()
    let image: NSImage
    let name: String
    var fileURL: URL? = nil
}

struct AgentImageThumbnail: View {
    let image: NSImage
    let name: String
    let maxSize: NSSize
    let onOpen: () -> Void

    private var size: NSSize {
        let source = image.size
        guard source.width > 0, source.height > 0 else { return maxSize }
        let scale = min(1, maxSize.width / source.width, maxSize.height / source.height)
        return NSSize(width: source.width * scale, height: source.height * scale)
    }

    var body: some View {
        Button(action: onOpen) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: size.width, maxHeight: size.height)
                .clipShape(RoundedRectangle(cornerRadius: MacRadius.medium, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.tr("Click to enlarge %@", name))
        .accessibilityLabel(L10n.tr("Enlarge image: %@", name))
    }
}

struct AgentImagePreview: View {
    let item: AgentImagePreviewItem
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = AgentImagePreviewViewModel()

    private var previewSize: NSSize {
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1200, height: 900)
        return NSSize(width: min(960, screen.width * 0.85), height: min(760, screen.height * 0.85))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(item.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                LocalFeedbackButton(title: "Couldn't save the image", error: model.saveError,
                    recoveryTitle: "Choose Another Location", recover: saveOriginal)
                if item.fileURL != nil {
                    Button("Save Original", action: saveOriginal).disabled(model.saving)
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Close Preview (Esc)")
                .accessibilityLabel("Close Image Preview")
            }
            .padding(16)
            Divider()
            GeometryReader { geometry in
                Image(nsImage: item.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .accessibilityLabel(item.name)
            }
            .padding(16)
        }
        .frame(width: previewSize.width, height: previewSize.height)
        .background(AppTheme.canvas)

    }

    private func saveOriginal() {
        guard let source = item.fileURL else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        panel.begin { response in
            guard response == .OK, let destination = panel.url,
                  destination.standardizedFileURL != source.standardizedFileURL else { return }
            Task { await model.save(from: source, to: destination) }
        }
    }
}
