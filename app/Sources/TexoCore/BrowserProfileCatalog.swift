import Foundation

/// A bounded public projection of identities. Callers supply the live vault's
/// records; settings is a UI cache and is deliberately not an input here.
public struct BrowserProfileCatalog: Sendable {
    public struct Failure: LocalizedError, Sendable {
        public let code: String
        public let message: String
        public var errorDescription: String? { message }
    }
    private let profiles: [WebProfile]
    public init(profiles: [WebProfile]) {
        self.profiles = profiles.sorted { $0.token < $1.token }
    }
    public static let defaultID = "default"
    public func resolve(_ selector: [String: String]) throws -> String? {
        guard selector.count == 1, let value = selector["id"] ?? selector["name"],
              !value.isEmpty, value.utf8.count <= 1024 else {
            throw Failure(code: "invalid_profile", message: "需要一个精确 id 或 name，1–1024 bytes")
        }
        if let id = selector["id"] {
            if id == Self.defaultID { return nil }
            guard let uuid = UUID(uuidString: id), profiles.contains(where: { $0.id == uuid }) else {
                throw Failure(code: "profile_not_found", message: "身份 ID 不存在；先查询 browser profiles")
            }
            return uuid.uuidString
        }
        let matches = profiles.filter { $0.name == value }
        let defaultMatch = AppSettings.defaultWebProfileNames.contains(value)
        guard matches.count + (defaultMatch ? 1 : 0) <= 1 else {
            throw Failure(code: "ambiguous_profile", message: "身份名称不唯一；请使用稳定 ID")
        }
        if defaultMatch { return nil }
        guard let match = matches.first else {
            throw Failure(code: "profile_not_found", message: "身份名称不存在；先查询 browser profiles")
        }
        return match.token
    }
    /// Unknown stored tokens remain visible and never masquerade as default.
    public func identity(token: String?) -> [String: Any] {
        guard let token else {
            return ["id": Self.defaultID, "name": AppSettings.defaultWebProfileName,
                    "is_default": true, "exists": true, "name_truncated": false]
        }
        let profile = profiles.first { $0.id == UUID(uuidString: token) }
        return ["id": String(token.prefix(128)), "name": profile.map { String($0.name.prefix(256)) } as Any? ?? NSNull(),
                "is_default": false, "exists": profile != nil,
                "name_truncated": (profile?.name.count ?? 0) > 256]
    }
    public func page(offset: Int, limit: Int) -> [String: Any] {
        let tokens: [String?] = [nil] + profiles.map { Optional($0.token) }
        let rows = tokens.dropFirst(offset).prefix(limit).map { identity(token: $0) }
        return ["ok": true, "profiles": rows, "offset": offset, "limit": limit,
                "total": tokens.count, "has_more": offset + rows.count < tokens.count,
                "default_profile_id": Self.defaultID,
                "omitted_open_profile": Self.defaultID]
    }
}
