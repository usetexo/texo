import AppKit
import TexoCore

//
//

enum MacType {
    static let title = CGFloat(DesignTokens.TypeScale.title)
    static let body = CGFloat(DesignTokens.TypeScale.body)
    static let list = CGFloat(DesignTokens.TypeScale.list)
    static let secondary = CGFloat(DesignTokens.TypeScale.secondary)
    static let caption = CGFloat(DesignTokens.TypeScale.caption)
    static let footnote = CGFloat(DesignTokens.TypeScale.footnote)
    static let code = CGFloat(DesignTokens.TypeScale.code)
    static let micro: CGFloat = 9
}

enum MacIcon {
    static let micro: CGFloat = 8
    static let small: CGFloat = 9
    static let empty: CGFloat = 28
}

enum MacSpace {
    static let x2: CGFloat = 2
    static let x4: CGFloat = 4
    static let x6: CGFloat = 6
    static let x8: CGFloat = 8
    static let x10: CGFloat = 10
    static let x12: CGFloat = 12
    static let x16: CGFloat = 16
    static let x20: CGFloat = 20
    static let x24: CGFloat = 24
    static let x32: CGFloat = 32
}

enum MacRadius {
    static let small = CGFloat(DesignTokens.Radius.small)
    static let medium = CGFloat(DesignTokens.Radius.medium)
    static let large = CGFloat(DesignTokens.Radius.large)

    static func capsule(height: CGFloat) -> CGFloat { height / 2 }
}

enum MacControl {
    static let minimumTarget = CGFloat(DesignTokens.minimumTarget)
    static let compact: CGFloat = 26
    static let regular: CGFloat = 28
    static let large: CGFloat = 30
}

enum MacLine {
    static let hairline: CGFloat = 1
    static let rail: CGFloat = 2
}

enum MacTint {
    static let wash: CGFloat = 0.03
    static let hover: CGFloat = 0.07
    static let fill: CGFloat = 0.12
    static let fillStrong: CGFloat = 0.16
    static let border: CGFloat = 0.45
    static let disabled: CGFloat = 0.45
}

enum MacElevation {
    struct Shadow {
        let opacity: CGFloat
        let blur: CGFloat
        let y: CGFloat
    }

    static let raised = Shadow(opacity: 0.25, blur: 8, y: 2)
    static let floating = Shadow(opacity: 0.4, blur: 24, y: 12)
}

enum MacMotion {
    static let hover = DesignTokens.Motion.hover
    static let fade: Double = 0.18
    static let pop = DesignTokens.Motion.pop
    static let spin = DesignTokens.Motion.spin
}
