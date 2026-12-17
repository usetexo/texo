import Foundation

///
///
///
///
public struct WebProfile: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }

    public var token: String { id.uuidString }

    ///
    public var paletteIndex: Int { Self.paletteIndex(token: token) }

    public static func paletteIndex(token: String?) -> Int {
        guard let token, let id = UUID(uuidString: token) else { return 0 }
        return Int(id.uuid.0) % paletteCount
    }

    public static let paletteCount = 6

    ///
    public static let defaultToken = ""
}

public extension AppSettings {
    var hasWebProfiles: Bool { !webProfiles.isEmpty }

    func webProfile(token: String?) -> WebProfile? {
        guard let token else { return nil }
        return webProfiles.first { $0.token == token }
    }

    func webProfileName(token: String?) -> String {
        webProfile(token: token)?.name ?? Self.defaultWebProfileName
    }

    static var defaultWebProfileName: String { "Default" }
    // Name selectors and saved profile names predate the English UI.
    static let defaultWebProfileNames: Set<String> = [defaultWebProfileName, "默认"]

    @discardableResult
    mutating func addWebProfile(name: String) -> WebProfile {
        let profile = WebProfile(name: uniqueWebProfileName(from: name))
        webProfiles.append(profile)
        return profile
    }

    mutating func renameWebProfile(_ id: UUID, to name: String) {
        guard let i = webProfiles.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != webProfiles[i].name else { return }
        webProfiles[i].name = uniqueWebProfileName(from: trimmed, excluding: id)
    }

    mutating func removeWebProfile(_ id: UUID) {
        webProfiles.removeAll { $0.id == id }
    }

    private func uniqueWebProfileName(from raw: String, excluding: UUID? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "新身份" : trimmed
        let taken = Self.defaultWebProfileNames.union(webProfiles.filter { $0.id != excluding }.map(\.name))
        guard taken.contains(base) else { return base }
        for n in 2 ... 100 where !taken.contains("\(base) \(n)") { return "\(base) \(n)" }
        return base
    }
}
