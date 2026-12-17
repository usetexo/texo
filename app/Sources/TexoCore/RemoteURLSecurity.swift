import Darwin
import Foundation

///
public enum RemoteURLSecurity {
    public enum ValidationError: Error, Equatable, Sendable {
        case unsupportedScheme
        case missingHost
        case blockedHost
        case unresolvableHost
    }

    public typealias HostResolver = @Sendable (String) -> [String]

    public final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        public static let shared = NoRedirectSessionDelegate()

        override private init() {
            super.init()
        }

        public func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    public static func makeEphemeralConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    public static func makeEphemeralSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let config = makeEphemeralConfiguration()
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        return URLSession(
            configuration: config,
            delegate: NoRedirectSessionDelegate.shared,
            delegateQueue: nil
        )
    }

    public static let ephemeralSession: URLSession = makeEphemeralSession()

    public static func validateRemoteHTTPURLSyntactically(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ValidationError.unsupportedScheme
        }
        let rawHost = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedHost ?? url.host
        guard let rawHost, !rawHost.isEmpty else {
            throw ValidationError.missingHost
        }
        if rawHost.contains("%") {
            throw ValidationError.blockedHost
        }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else {
            throw ValidationError.missingHost
        }
        if isBlockedHostname(host) {
            throw ValidationError.blockedHost
        }
        if let blocked = classifyIPLiteral(host) {
            if blocked {
                throw ValidationError.blockedHost
            }
        }
    }

    public static func validateRemoteHTTPURL(
        _ url: URL,
        resolver: HostResolver = systemResolveHost
    ) throws {
        try validateRemoteHTTPURLSyntactically(url)
        let rawHost = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedHost ?? url.host ?? ""
        let host = normalizeHost(rawHost)
        if classifyIPLiteral(host) != nil {
            return
        }
        let addresses = resolver(host)
        guard !addresses.isEmpty else {
            throw ValidationError.unresolvableHost
        }
        for address in addresses {
            guard let blocked = classifyIPLiteral(normalizeHost(address)) else {
                throw ValidationError.blockedHost
            }
            if blocked {
                throw ValidationError.blockedHost
            }
        }
    }

    public static func isBlockedIPAddress(_ address: String) -> Bool {
        let normalized = normalizeHost(address)
        guard !normalized.isEmpty, !normalized.contains("%") else { return true }
        return classifyIPLiteral(normalized) ?? true
    }

    public static func systemResolveHost(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &list)
        guard status == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }

        var results: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let addr = current.pointee.ai_addr {
                switch Int32(current.pointee.ai_family) {
                case AF_INET:
                    var ipv4 = sockaddr_in()
                    memcpy(&ipv4, addr, MemoryLayout<sockaddr_in>.size)
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &ipv4.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                        results.append(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
                    }
                case AF_INET6:
                    var ipv6 = sockaddr_in6()
                    memcpy(&ipv6, addr, MemoryLayout<sockaddr_in6>.size)
                    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &ipv6.sin6_addr, &buffer, socklen_t(buffer.count)) != nil {
                        results.append(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
                    }
                default:
                    break
                }
            }
            cursor = current.pointee.ai_next
        }
        return results
    }

    // MARK: - Helpers

    private static func normalizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    private static func isBlockedHostname(_ host: String) -> Bool {
        if host == "localhost"
            || host == "ip6-localhost"
            || host == "ip6-loopback"
            || host == "broadcasthost"
        {
            return true
        }
        return host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".localdomain")
            || host.hasSuffix(".internal")
    }

    private static func classifyIPLiteral(_ host: String) -> Bool? {
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return isBlockedIPv6(v6)
        }
        var matchedIPv4 = false
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            matchedIPv4 = true
            if isBlockedIPv4(UInt32(bigEndian: v4.s_addr)) { return true }
        }
        if isLegacyIPv4Candidate(host), inet_aton(host, &v4) == 1 {
            matchedIPv4 = true
            if isBlockedIPv4(UInt32(bigEndian: v4.s_addr)) { return true }
        }
        return matchedIPv4 ? false : nil
    }

    private static func isLegacyIPv4Candidate(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty else { return false }
            if part.hasPrefix("0x") {
                let hex = part.dropFirst(2)
                return !hex.isEmpty && hex.allSatisfy(\.isHexDigit)
            }
            return part.allSatisfy { $0 >= "0" && $0 <= "9" }
        }
    }

    private static func isBlockedIPv4(_ value: UInt32) -> Bool {
        let b0 = (value >> 24) & 0xFF
        let b1 = (value >> 16) & 0xFF
        let b2 = (value >> 8) & 0xFF

        if b0 == 0 { return true }                          // 0.0.0.0/8 unspecified / this network
        if b0 == 10 { return true }                         // 10.0.0.0/8 RFC 1918
        if b0 == 100 && (b1 & 0xC0) == 64 { return true }   // 100.64.0.0/10 CGNAT / shared address space
        if b0 == 127 { return true }                        // 127.0.0.0/8 loopback
        if b0 == 169 && b1 == 254 { return true }           // 169.254.0.0/16 link-local & cloud metadata
        if b0 == 172 && (b1 & 0xF0) == 16 { return true }   // 172.16.0.0/12 RFC 1918
        if b0 == 192 && b1 == 0 && b2 == 0 { return true }  // 192.0.0.0/24 IETF protocol assignments
        if b0 == 192 && b1 == 168 { return true }           // 192.168.0.0/16 RFC 1918
        if b0 == 198 && (b1 & 0xFE) == 18 { return true }   // 198.18.0.0/15 benchmarking
        if (b0 & 0xF0) == 224 { return true }               // 224.0.0.0/4 multicast
        if (b0 & 0xF0) == 240 { return true }               // 240.0.0.0/4 reserved & broadcast
        return false
    }

    private static func isBlockedIPv6(_ addr: in6_addr) -> Bool {
        let bytes: [UInt8] = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return true }

        // ::/128 (unspecified) & ::1/128 (loopback) & ::/96 (IPv4-compatible)
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            let embeddedV4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            if embeddedV4 <= 1 { return true } // :: or ::1
            return isBlockedIPv4(embeddedV4)
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let embeddedV4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isBlockedIPv4(embeddedV4)
        }
        // 64:ff9b::/96 (NAT64 well-known prefix)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 })
        {
            let embeddedV4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isBlockedIPv4(embeddedV4)
        }
        // 64:ff9b:1::/48 (NAT64 local-use)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4] == 0x00 && bytes[5] == 0x01
        {
            return true
        }
        // 100::/64 (discard-only)
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) {
            return true
        }
        // fc00::/7 (Unique Local Address)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (Link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        // fec0::/10 (Deprecated site-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true }
        // ff00::/8 (Multicast)
        if bytes[0] == 0xFF { return true }

        return false
    }
}
