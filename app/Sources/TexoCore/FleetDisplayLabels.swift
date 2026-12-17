import Foundation

public enum FleetDisplayLabels {
    public static func reason(_ code: String) -> String {
        switch code {
        case "quota_unknown", "claude_quota_unknown": L10n.tr("Quota unknown")
        case "quota_stale", "claude_quota_stale": L10n.tr("Quota snapshot expired")
        case "quota_exhausted": L10n.tr("Quota exhausted")
        case "claude_quota_stop_line": L10n.tr("Claude quota stop line reached")
        case "quota_hard_stop": L10n.tr("Quota hard limit reached")
        case "quota_paused": L10n.tr("Quota pause threshold reached")
        case "quota_blocked": L10n.tr("Insufficient quota")
        case "pool_unverified": L10n.tr("Quota pool unverified")
        case "pool_owner_unavailable": L10n.tr("Quota pool owner unavailable")
        case "effort_unsupported": L10n.tr("Unsupported reasoning level")
        case "unmapped_class": L10n.tr("Model class not matched")
        case "permission_mismatch": L10n.tr("Permission mismatch")
        case "model_removed": L10n.tr("Model removed")
        case "catalog_stale": L10n.tr("Model catalog expired")
        case "family_unknown": L10n.tr("Model family unknown")
        case "author_unknown": L10n.tr("Author model unknown")
        case "family_excluded": L10n.tr("Model family excluded")
        case "capability_missing": L10n.tr("Required capability missing")
        case "script_required": L10n.tr("Script required")
        case "probe_unconfirmed": L10n.tr("Resource check unconfirmed")
        case "machine_excluded": L10n.tr("Machine excluded")
        case "cwd_mismatch": L10n.tr("Working directory mismatch")
        case "host_pressure": L10n.tr("Machine under heavy load")
        case "account_reserved": L10n.tr("Account already reserved")
        default: L10n.tr("Routing reason unconfirmed")
        }
    }

    public static func modelClass(_ id: String) -> String {
        switch id {
        case "watch-cheap": L10n.tr("Budget monitoring")
        case "watch-low": L10n.tr("Light monitoring")
        case "gpt-work": L10n.tr("GPT general tasks")
        case "gpt-arch": L10n.tr("GPT architecture")
        case "gemini-work": L10n.tr("Gemini general tasks")
        case "gemini-backup": L10n.tr("Gemini backup")
        case "gemini-dialog": L10n.tr("Gemini chat")
        case "ag-opus": L10n.tr("Opus reasoning")
        case "ag-opus-high": L10n.tr("Opus high reasoning")
        default: L10n.tr("Custom model class")
        }
    }
}

///
public enum FleetQuotaLevel: Equatable, Sendable {
    case normal, near, low, stale

    public static func of(remaining: Double, fresh: Bool) -> FleetQuotaLevel {
        guard fresh, remaining.isFinite else { return .stale }
        let used = 100 - min(100, max(0, remaining))
        if used >= 90 { return .low }
        if used >= 60 { return .near }
        return .normal
    }

    public static func used(_ remaining: Double) -> Double {
        remaining.isFinite ? 100 - min(100, max(0, remaining)) : 0
    }

    public var note: String? {
        switch self {
        case .normal: nil
        case .near: L10n.tr("Near limit")
        case .low: L10n.tr("Almost exhausted")
        case .stale: L10n.tr("Stale snapshot")
        }
    }
}
