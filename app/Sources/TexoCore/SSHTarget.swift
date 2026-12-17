import Foundation

///
///
///
///
///
public enum SSHTarget {

    public struct Resolved: Equatable, Sendable {
        public var host: String
        public var user: String?
        public var port: Int?
    }

    public struct LocalEndpoint: Equatable, Sendable {
        public var target: String
        public var resolved: Resolved?

        public init(target: String, resolved: Resolved?) {
            self.target = target
            self.resolved = resolved
        }
    }

    /// Process-backed discovery must never inherit the UI executor. Return an
    /// immutable value; the caller validates its account before publishing it.
    public static func localEndpoint() async -> LocalEndpoint {
        await localEndpoint(using: {
            let target = selfHost()
            return LocalEndpoint(target: target, resolved: resolve(target))
        })
    }

    static func localEndpoint(using lookup: @escaping @Sendable () -> LocalEndpoint) async -> LocalEndpoint {
        await Task.detached(priority: .utility) { lookup() }.value
    }

    ///
    public static func resolve(_ target: String) -> Resolved? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let out = run("/usr/bin/ssh", ["-G", trimmed], timeout: 5) else { return nil }

        var host: String?
        var user: String?
        var port: Int?
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            switch parts[0] {
            case "hostname": host = value
            case "user": user = value
            case "port": port = Int(value)
            default: break
            }
        }
        guard let host, !host.isEmpty else { return nil }
        return Resolved(host: host, user: user?.isEmpty == false ? user : nil, port: port)
    }

    ///
    ///
    public static func selfHost() -> String {
        let local = run("/usr/sbin/scutil", ["--get", "LocalHostName"], timeout: 3)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let local, !local.isEmpty {
            name = local.hasSuffix(".local") ? local : local + ".local"
        } else {
            var buf = [UInt8](repeating: 0, count: 256)
            _ = buf.withUnsafeMutableBytes { gethostname($0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count) }
            let raw = String(decoding: buf.prefix { $0 != 0 }, as: UTF8.self)
            name = raw.isEmpty ? "localhost" : raw
        }
        let user = NSUserName()
        return user.isEmpty ? name : "\(user)@\(name)"
    }

    ///
    public static func sanitize(name: String) -> String {
        let lowered = name.lowercased()
        var out = ""
        for ch in lowered {
            if ch.isASCII && (ch.isNumber || ("a"..."z").contains(String(ch))) {
                out.append(ch)
            } else if ch == "-" || ch == " " || ch == "." || ch == "_" {
                if !out.isEmpty && out.last != "-" { out.append("-") }
            }
        }
        while out.first == "-" { out.removeFirst() }
        while out.last == "-" { out.removeLast() }
        if out.isEmpty { out = "mac" }
        return String(out.prefix(16))
    }

    private static func run(_ path: String, _ args: [String], timeout: TimeInterval) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning, Date() < deadline {
            usleep(20_000)
        }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
