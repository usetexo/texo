import TexoCore
import SwiftUI

///
struct PageView: View, Equatable {
    nonisolated static func == (a: PageView, b: PageView) -> Bool { a.page == b.page }

    let page: String
    let model: WorkspaceModel

    var body: some View {
        switch page {
        case "external-reference":
            Text(L10n.tr("This session is stored in an external app on its origin device. Open it there."))
                .font(.system(size: MacType.list)).foregroundStyle(AppTheme.mutedText).padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            unknown
        }
    }

    private var unknown: some View {
        VStack(spacing: 8) {
            Image(systemName: "questionmark.square.dashed")
                .font(.system(size: AppTheme.IconSize.xl))
                .foregroundStyle(AppTheme.mutedText)
            Text(L10n.tr("This version cannot open the “%@” page", page))
                .font(.system(size: MacType.list, weight: .medium))
                .foregroundStyle(AppTheme.mutedText)
            Text(L10n.tr("Update Texo to open this page. Its record is preserved."))
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.mutedText)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
