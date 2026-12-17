import AppKit
import TexoCore
import ImageIO
import SwiftUI

struct AgentMarkdownImageView: View {
    let source: AgentMarkdownImage
    var directory: String? = nil
    var remote: String? = nil
    var maxSize = NSSize(width: 360, height: 300)
    @StateObject private var model = AgentMarkdownImageViewModel()
    @State private var expanded: AgentImagePreviewItem?
    @State private var reloadID = 0
    @State private var approvedSource: AgentMarkdownImage?
    @Environment(\.remoteFiles) private var remoteFiles

    private var isRemoteApproved: Bool { approvedSource == source }

    private struct Request: Hashable {
        let source: AgentMarkdownImage
        let directory: String?
        let remote: String?
        let reloadID: Int
        let remoteApproved: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            if let image = model.image {
                AgentImageThumbnail(image: image, name: source.name, maxSize: maxSize) {
                    Task { expanded = await model.preview(source, directory: directory, remote: remote) }
                }
            } else {
                let waitingHost = (model.awaitingUserApproval || (source.isRemoteHTTP && !isRemoteApproved))
                    ? source.remoteHostDisplay : nil
                AgentMarkdownImagePlaceholder(
                    name: source.name,
                    failure: model.failure,
                    awaitingRemoteHost: waitingHost,
                    location: imageLocation,
                    maxWidth: maxSize.width
                ) {
                    if waitingHost != nil {
                        approvedSource = source
                    } else {
                        reloadID &+= 1
                    }
                }
            }
        }
        .font(.system(size: MacType.secondary))
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: Request(
            source: source, directory: directory, remote: remote,
            reloadID: reloadID, remoteApproved: isRemoteApproved
        )) {
            await model.load(
                source, directory: directory, remote: remote,
                remoteFiles: remoteFiles, allowRemoteFetch: isRemoteApproved
            )
        }
        .sheet(item: $expanded) { AgentImagePreview(item: $0) }
    }

    private var imageLocation: String {
        guard let url = try? source.resolvedURL(directory: directory, remote: nil) else {
            return source.destination.absoluteString
        }
        if url.isFileURL {
            return remote.map { "\($0)：\(url.path)" } ?? url.path
        }
        return url.absoluteString
    }
}

final class AgentMarkdownImageAttachment: NSTextAttachment {
    var name = "Image"
    var fileURL: URL?

    init(image: NSImage, name: String) {
        super.init(data: nil, ofType: nil)
        self.image = image
        self.name = name
        bounds = Self.rect(image.size, width: 360)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    private static func rect(_ size: NSSize, width: CGFloat) -> NSRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(1, max(1, width) / size.width, 300 / size.height)
        return NSRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: NSRect,
                                   glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        Self.rect(image?.size ?? .zero, width: min(360, lineFrag.width - position.x))
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: NSRect, position: NSPoint) -> NSRect {
        Self.rect(image?.size ?? .zero, width: min(360, proposedLineFragment.width - position.x))
    }
}
