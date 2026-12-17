import Foundation

///
///
///
///
///
///
///
public enum WebSessionCookie {
    ///
    public static let lifetime: TimeInterval = 30 * 24 * 60 * 60

    public static func promoted(_ cookie: HTTPCookie, now: Date = Date()) -> HTTPCookie? {
        guard cookie.isSessionOnly else { return nil }
        guard var properties = cookie.properties else { return nil }

        properties.removeValue(forKey: .discard)
        properties[.expires] = now.addingTimeInterval(lifetime)

        return HTTPCookie(properties: properties)
    }
}
