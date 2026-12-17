import TexoCore
import Quartz
import SwiftUI

struct WordDocumentView: NSViewRepresentable {
    let entry: FileEntry

    func makeCoordinator() -> Keeper { Keeper() }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.shouldCloseWithWindow = false
        view.autostarts = false
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: NSViewRepresentableContext<Self>) {
        let previous = context.coordinator.entry
        guard previous?.path != entry.path || previous?.modified != entry.modified || previous?.size != entry.size
        else { return }
        context.coordinator.entry = entry
        if previous?.path == entry.path {
            view.refreshPreviewItem()
        } else {
            view.previewItem = NSURL(fileURLWithPath: entry.path)
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Keeper) {
        view.close()
    }

    final class Keeper {
        var entry: FileEntry?
    }
}
