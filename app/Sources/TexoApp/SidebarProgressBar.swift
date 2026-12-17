import TexoCore
import SwiftUI

///
struct SidebarProgressBar: View {
    let progress: TerminalProgress

    static let thickness: CGFloat = 2
    static let leadingInset: CGFloat = 16 + 8
    static let trailingInset: CGFloat = RowView.trailingSlot + 4
    static let bottomInset: CGFloat = 3

    private static let trackOpacity = 0.22
    private static let dash: [CGFloat] = [3, 3]

    var body: some View {
        let tint = AppTheme.flagship(progress.tone)
        GeometryReader { geometry in
            if let fraction = progress.fraction {
                ZStack(alignment: .leading) {
                    Capsule().fill(tint.opacity(Self.trackOpacity))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(Self.thickness, geometry.size.width * fraction))
                }
            } else {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: Self.thickness / 2))
                    path.addLine(to: CGPoint(x: geometry.size.width, y: Self.thickness / 2))
                }
                .stroke(tint, style: StrokeStyle(lineWidth: Self.thickness, lineCap: .round, dash: Self.dash))
            }
        }
        .frame(height: Self.thickness)
        .animation(.easeOut(duration: 0.25), value: progress.percent)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel(Text(progress.summary))
    }
}

extension View {
    func sidebarProgress(_ progress: TerminalProgress?) -> some View {
        overlay(alignment: .bottom) {
            if let progress {
                SidebarProgressBar(progress: progress)
                    .padding(.leading, SidebarProgressBar.leadingInset)
                    .padding(.trailing, SidebarProgressBar.trailingInset)
                    .padding(.bottom, SidebarProgressBar.bottomInset)
            }
        }
    }
}
