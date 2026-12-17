import TexoCore
import SwiftUI

///
struct ChangeRow: View {
    let file: FileChange

    var body: some View {
        HStack(spacing: 8) {
            Text(file.status.symbol)
                .font(.system(size: MacType.footnote, weight: .bold, design: .monospaced))
                .foregroundStyle(statusColor)
                .frame(width: 12)

            (Text(directory).foregroundStyle(AppTheme.mutedText)
                + Text(name).foregroundStyle(AppTheme.text))
                .font(.system(size: MacType.caption))
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 4)

            if let added = file.added, let removed = file.removed {
                Text("+\(added)")
                    .foregroundStyle(AppTheme.statePassed)
                Text("−\(removed)")
                    .foregroundStyle(AppTheme.stateFailed)
            }
        }
        .font(.system(size: MacType.footnote, design: .monospaced))
        .help(file.path)
    }

    private var directory: String {
        let dir = (file.path as NSString).deletingLastPathComponent
        return dir.isEmpty ? "" : dir + "/"
    }

    private var name: String { (file.path as NSString).lastPathComponent }

    private var statusColor: Color {
        switch file.status {
        case .modified: AppTheme.stateWaiting
        case .added: AppTheme.statePassed
        case .deleted: AppTheme.stateFailed
        case .renamed: AppTheme.accent
        case .untracked: AppTheme.mutedText
        case .committed: AppTheme.mutedText
        case .clean: AppTheme.mutedText
        case .unmanaged: AppTheme.mutedText
        }
    }
}
