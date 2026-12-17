/// Texo's shared semantic values. Platform controls own typography, focus and materials.
public enum DesignTokens {
    public enum Color {
        public static let sidebar: UInt32 = 0x181818
        public static let canvas: UInt32 = 0x1F1F1F
        public static let surface: UInt32 = 0x262626
        public static let surfaceHover: UInt32 = 0x2C2C2C
        public static let surfaceSelected: UInt32 = 0x323232
        public static let running: UInt32 = 0x8AD3FF
        public static let waiting: UInt32 = 0xFFC23D
        public static let blocked: UInt32 = 0xFF6F91
        public static let passed: UInt32 = 0x5ED39A
        public static let paused: UInt32 = 0xA3ABB8
    }

    public enum ColorLight {
        public static let sidebar: UInt32 = 0xF2F2F2
        public static let canvas: UInt32 = 0xFAFAFA
        public static let surface: UInt32 = 0xFFFFFF
        public static let surfaceHover: UInt32 = 0xEEEEEE
        public static let surfaceSelected: UInt32 = 0xE5E5E5
        public static let running: UInt32 = 0x0B62A8
        public static let waiting: UInt32 = 0x8A5A00
        public static let blocked: UInt32 = 0xBE1E4E
        public static let passed: UInt32 = 0x0B7040
        public static let paused: UInt32 = 0x5C5C5C
    }

    /// Shared control, ink and brand roles in dark, light order.
    public enum ColorPair {
        public static let accent: (UInt32, UInt32) = (0x4C9EFF, 0x1F5FD6)
        public static let accentSoft: (UInt32, UInt32) = (0xA3CCFF, 0x3F63A0)
        public static let accentInk: (UInt32, UInt32) = (0x7DB8FF, 0x1A51B8)
        public static let text: (UInt32, UInt32) = (0xE6EAF0, 0x222222)
        public static let readingInk: (UInt32, UInt32) = (0xE4E9F1, 0x262626)
        public static let mutedText: (UInt32, UInt32) = (0xA3ABB8, 0x595959)
        public static let faintText: (UInt32, UInt32) = (0x959DAA, 0x5E5E5E)
        public static let source: (UInt32, UInt32) = (0xA5BEDC, 0x445A74)
        public static let priorityHigh: (UInt32, UInt32) = (0xFF8B60, 0xB23A12)
        public static let controlPrimary: (UInt32, UInt32) = (0x346BF1, 0x1F5FD6)
        public static let controlPrimaryHover: (UInt32, UInt32) = (0x295CD2, 0x1A51B8)
        public static let insetFill: (UInt32, UInt32) = (0x000000, 0x54606D)
    }

    /// Mac shell surfaces and row fills in dark, light order.
    public enum MacShell {
        public static let canvas: (UInt32, UInt32) = (0x111111, 0xFFFFFF)
        public static let toolCanvas: (UInt32, UInt32) = (0x181818, 0xF2F2F2)
        public static let sidebarHover: (UInt32, UInt32) = (0x212121, 0xEAEAEA)
        public static let sidebarSelected: (UInt32, UInt32) = (0x1F2D42, 0xE8EEFA)
        public static let sidebarPinned: (UInt32, UInt32) = (0x1C1C1C, 0xEEEEEE)
        public static let sidebarChip: (UInt32, UInt32) = (0x1C2534, 0xDDE5F3)
        public static let field: (UInt32, UInt32) = (0x1C1C1C, 0xE9E9E9)
    }

    /// Increase Contrast variants in dark, light order.
    public enum IncreaseContrast {
        public static let boostRatio: Double = 0.35
        public static let text: (UInt32, UInt32) = (0xFFFFFF, 0x000000)
        public static let mutedText: (UInt32, UInt32) = (0xD0D6E0, 0x3A3A3A)
        public static let faintText: (UInt32, UInt32) = (0xC0C7D2, 0x454545)
        public static let accentInk: (UInt32, UInt32) = (0xB0D2FF, 0x143F99)
        public static let sidebarHover: (UInt32, UInt32) = (0x2A2A2A, 0xDFDFDF)
        public static let sidebarSelected: (UInt32, UInt32) = (0x283A57, 0xDCE6F8)
        public static let sidebarPinned: (UInt32, UInt32) = (0x242424, 0xE4E4E4)
        public static let sidebarChip: (UInt32, UInt32) = (0x25324A, 0xCDD8EC)
        public static let field: (UInt32, UInt32) = (0x242424, 0xE0E0E0)
    }

    public enum TypeScale {
        public static let title: Double = 17
        public static let body: Double = 14
        public static let list: Double = 13
        public static let secondary: Double = 12
        public static let caption: Double = 11
        public static let footnote: Double = 10
        public static let code: Double = 12.5
    }

    public static let minimumTarget: Double = 22

    public enum Space {
        public static let tight: Double = 4
        public static let small: Double = 8
        public static let treeIndent: Double = 12
        public static let regular: Double = 16
        public static let large: Double = 24
        public static let row: Double = 28
    }

    public enum Radius {
        public static let small: Double = 4
        public static let medium: Double = 8
        public static let large: Double = 12
    }

    public enum Motion {
        public static let ripple: Double = 1.1
        public static let pingGap: Double = 0.42
        public static let pop: Double = 0.28
        public static let settleHold: Double = 1.6
        public static let spin: Double = 1.0
        public static let hover: Double = 0.12
    }

    public static let numeric = "tabular-nums"

    public enum State: String, CaseIterable, Sendable {
        case running, waiting, blocked, passed, paused

        public init(wireValue: String) {
            switch wireValue {
            case "active", "running", "busy", "draining", "preparing": self = .running
            case "needs_attention", "open", "claimed", "pending", "waiting", "changes_requested": self = .waiting
            case "blocked", "error", "failed", "quota_hard_stop", "gate_failed": self = .blocked
            case "approved", "completed", "passed", "resolved": self = .passed
            default: self = .paused
            }
        }

        public var rgb: UInt32 {
            switch self {
            case .running: Color.running
            case .waiting: Color.waiting
            case .blocked: Color.blocked
            case .passed: Color.passed
            case .paused: Color.paused
            }
        }

        public var lightRGB: UInt32 {
            switch self {
            case .running: ColorLight.running
            case .waiting: ColorLight.waiting
            case .blocked: ColorLight.blocked
            case .passed: ColorLight.passed
            case .paused: ColorLight.paused
            }
        }

        public var symbol: String {
            switch self {
            case .running: "play.circle"
            case .waiting: "exclamationmark.circle"
            case .blocked: "xmark.octagon"
            case .passed: "checkmark.circle"
            case .paused: "pause.circle"
            }
        }

        public func label(for value: String) -> String {
            switch value {
            case "idle": "Idle"
            case "current", "fresh": L10n.tr("Up to date")
            case "available", "ready": L10n.tr("Available")
            case "scheduled": L10n.tr("Waiting for scheduled wake-up")
            case "cancelled": "Cancelled"
            case "interrupted": "Interrupted"
            case "exited", "stopped": "Stopped"
            case "running", "busy", "active": L10n.tr("Running")
            case "waiting", "needs_attention", "open": L10n.tr("Awaiting decision")
            case "claimed": L10n.tr("Claimed")
            case "pending", "preparing": L10n.tr("Preparing")
            case "draining": L10n.tr("Draining")
            case "blocked", "error", "quota_hard_stop": L10n.tr("Circuit open")
            case "failed", "gate_failed": L10n.tr("Failed")
            case "completed", "passed", "approved": "Pass"
            case "resolved": L10n.tr("Resolved")
            case "quota_paused": L10n.tr("Quota paused")
            case "paused": "Paused"
            case "observe_only", "watching": L10n.tr("Watching")
            case "offline": L10n.tr("Offline")
            case "stale": L10n.tr("Stale snapshot")
            case "missing": L10n.tr("Target missing")
            case "identity_changed": L10n.tr("Machine identity changed")
            case "changes_requested": L10n.tr("Awaiting fixes")
            case "committed": L10n.tr("Mounted")
            case "releasing": L10n.tr("Unmounting")
            default: "Unknown status"
            }
        }
    }
}
