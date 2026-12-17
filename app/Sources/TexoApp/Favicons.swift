import AppKit
import TexoCore
import Foundation
import OSLog

///
struct FaviconCandidate: Codable, Equatable {
    let href: String
    let rel: String
    let sizes: String
    let type: String
}

///
///
///
///
///
///
///
///
///
@MainActor
final class FaviconStore: ObservableObject {
    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "Favicon"
    )

    struct Icon {
        let image: NSImage
        ///
        let isFilledSquare: Bool
    }

    @Published private(set) var icons: [String: Icon] = [:]

    private let directory: URL
    private var attempted: Set<String> = []
    private var failures: [String: Int] = [:]
    private var absent: Set<String> = []
    private var byHref: [String: Icon] = [:]
    private var writesSincePrune = FaviconStore.pruneEvery

    init(directory: URL = URL(fileURLWithPath: Paths.root()).appendingPathComponent("favicons")) {
        self.directory = directory
    }


    ///
    func icon(forSession id: String, page url: String?) -> Icon? {
        if let icon = icons[Self.sessionKey(id)] { return icon }
        return url.flatMap { Self.siteKey(forPage: $0) }.flatMap { icons[$0] }
    }

    ///
    func prefetch(sessions: [(id: String, url: String)]) {
        for session in sessions {
            loadIntoMemory(key: Self.sessionKey(session.id))
            if let key = Self.siteKey(forPage: session.url) { loadIntoMemory(key: key) }
        }
    }

    private func loadIntoMemory(key: String) {
        guard icons[key] == nil, !absent.contains(key) else { return }
        if let icon = loadFromDisk(key: key) {
            icons[key] = icon
        } else {
            absent.insert(key)
        }
    }


    ///
    func discover(_ candidates: [FaviconCandidate], page: String, session: String) {
        let key = Self.sessionKey(session)
        let site = Self.siteKey(forPage: page)
        let ranked = Self.ranked(candidates, page: page)
        guard !ranked.isEmpty else { return }

        let attempt = "\(key)|\(ranked.joined(separator: " "))"
        guard !attempted.contains(attempt) else { return }
        attempted.insert(attempt)

        Task { [weak self] in
            guard let self else { return }
            for href in ranked {
                if let known = self.byHref[href] {
                    self.adopt(known, key: key, site: site, page: page)
                    return
                }
                let data = await Self.fetch(href, cookies: nil)
                guard let data, let icon = Self.decode(data) else { continue }
                self.byHref[href] = icon
                self.adopt(icon, key: key, site: site, page: page)
                return
            }
            self.noteFailure(key: key, attempt: attempt, href: ranked[0])
        }
    }

    ///
    ///
    private func adopt(_ icon: Icon, key: String, site: String?, page: String) {
        icons[key] = icon
        absent.remove(key)
        failures.removeValue(forKey: key)

        guard let png = Self.png(of: icon) else { return }
        writeToDisk(png: png, key: key)

        guard let site else { return }
        let seedMissing = !FileManager.default.fileExists(atPath: file(for: site).path)
        guard seedMissing || Self.isRoot(page: page) else { return }
        icons[site] = icon
        absent.remove(site)
        writeToDisk(png: png, key: site)
    }

    private func noteFailure(key: String, attempt: String, href: String) {
        let count = (failures[key] ?? 0) + 1
        failures[key] = count
        if count < 3 { attempted.remove(attempt) }
        Self.logger.debug(
            "favicon 取不到；key=\(key, privacy: .public) 第 \(count) 次 href=\(href, privacy: .public)"
        )
    }


    static func best(of candidates: [FaviconCandidate], page: String) -> String? {
        ranked(candidates, page: page).first
    }

    ///
    ///
    static func ranked(_ candidates: [FaviconCandidate], page: String) -> [String] {
        var hrefs = candidates
            .filter { !$0.href.isEmpty }
            .map { (href: $0.href, score: score($0)) }
            .sorted { $0.score > $1.score }
            .map(\.href)
        if let conventional = conventionalLocation(of: page), !hrefs.contains(conventional) {
            hrefs.append(conventional)
        }
        var seen = Set<String>()
        return hrefs.filter { seen.insert($0).inserted }.prefix(4).map { $0 }
    }

    private static func conventionalLocation(of page: String) -> String? {
        guard let url = URL(string: page), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil
        else { return nil }
        var origin = URLComponents()
        origin.scheme = url.scheme
        origin.host = url.host
        origin.port = url.port
        origin.path = "/favicon.ico"
        return origin.url?.absoluteString
    }

    private static func score(_ candidate: FaviconCandidate) -> Int {
        var score: Int
        switch true {
        case candidate.rel.contains("apple-touch-icon"):
            score = 20
        case candidate.rel.contains("mask-icon"):
            score = 0
        default:
            score = 60
        }
        if candidate.type.contains("svg") || candidate.href.lowercased().hasSuffix(".svg") {
            score -= 30
        }
        score += sizeScore(candidate.sizes)
        return score
    }

    private static func sizeScore(_ sizes: String) -> Int {
        guard !sizes.isEmpty else { return 10 }
        if sizes.contains("any") { return 20 }
        let pixels = sizes.split(whereSeparator: { $0 == " " || $0 == "," })
            .compactMap { Int($0.split(separator: "x").first.map(String.init) ?? "") }
        guard let closest = pixels.min(by: { abs($0 - 32) < abs($1 - 32) }) else { return 10 }
        return 20 - min(25, abs(closest - 32) / 32)
    }


    static func fetch(
        _ href: String,
        cookies: String?,
        session: URLSession = RemoteURLSecurity.ephemeralSession,
        resolver: @escaping RemoteURLSecurity.HostResolver = RemoteURLSecurity.systemResolveHost
    ) async -> Data? {
        guard let url = URL(string: href) else { return nil }
        if url.scheme?.lowercased() == "data" {
            guard let comma = href.firstIndex(of: ","), href[..<comma].contains(";base64") else {
                return nil
            }
            return Data(base64Encoded: String(href[href.index(after: comma)...]))
        }
        let allowed = await Task.detached(priority: .utility) {
            (try? RemoteURLSecurity.validateRemoteHTTPURL(url, resolver: resolver)) != nil
        }.value
        guard allowed else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(WebPane.userAgent, forHTTPHeaderField: "User-Agent")
        if let cookies { request.setValue(cookies, forHTTPHeaderField: "Cookie") }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                return nil
            }
            guard data.count <= 1_048_576, !data.isEmpty else { return nil }
            return data
        } catch {
            return nil
        }
    }


    ///
    static func decode(_ data: Data) -> Icon? {
        guard let source = NSImage(data: data), source.size.width > 0, source.size.height > 0 else {
            return nil
        }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 32 * 4, bitsPerPixel: 32
        ) else { return nil }
        rep.size = NSSize(width: 32, height: 32)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(
            in: aspectFit(source.size, into: 32),
            from: .zero, operation: .copy, fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()

        guard hasVisiblePixels(rep) else { return nil }
        let filled = isFilledToEdges(rep)
        rep.size = NSSize(width: 16, height: 16)
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.addRepresentation(rep)
        return Icon(image: image, isFilledSquare: filled)
    }

    private static func aspectFit(_ size: NSSize, into side: CGFloat) -> NSRect {
        let scale = min(side / size.width, side / size.height)
        let width = size.width * scale
        let height = size.height * scale
        return NSRect(
            x: (side - width) / 2, y: (side - height) / 2, width: width, height: height
        )
    }

    ///
    private static func isFilledToEdges(_ rep: NSBitmapImageRep) -> Bool {
        guard let bytes = rep.bitmapData else { return false }
        let last = rep.pixelsWide - 1
        let inset = 4
        var opaque = 0
        var total = 0
        func sample(x: Int, y: Int) {
            total += 1
            if Double(bytes[y * rep.bytesPerRow + x * 4 + 3]) / 255 > 0.9 { opaque += 1 }
        }
        for i in inset ... (last - inset) {
            sample(x: i, y: 0)
            sample(x: i, y: last)
            sample(x: 0, y: i)
            sample(x: last, y: i)
        }
        return total > 0 && Double(opaque) / Double(total) >= 0.9
    }

    private static func hasVisiblePixels(_ rep: NSBitmapImageRep) -> Bool {
        guard let bytes = rep.bitmapData else { return false }
        var coverage = 0.0
        for y in 0 ..< rep.pixelsHigh {
            for x in 0 ..< rep.pixelsWide {
                let alpha = Double(bytes[y * rep.bytesPerRow + x * 4 + 3]) / 255
                if alpha > 0.1 { coverage += alpha }
            }
        }
        return coverage > 4
    }


    ///
    static func siteKey(forPage url: String) -> String? {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased() else {
            return nil
        }
        if let host = parsed.host, !host.isEmpty {
            return sanitize(parsed.port.map { "\(host)_\($0)" } ?? host)
        }
        guard scheme == "file" else { return nil }
        let dir = parsed.deletingLastPathComponent().path
        guard !dir.isEmpty, dir != "/" else { return nil }
        return sanitize("file_\(dir)")
    }

    ///
    static func sessionKey(_ id: String) -> String {
        "tab-\(sanitize(id))"
    }

    static func isRoot(page url: String) -> Bool {
        guard let parsed = URL(string: url) else { return false }
        var path = parsed.path
        while path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty
    }

    ///
    private static func sanitize(_ raw: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-_")
        let cleaned = String(raw.lowercased().map { allowed.contains($0) ? $0 : "_" })
        guard cleaned.count > 60 else { return cleaned }
        return "\(cleaned.prefix(48))-\(fnv1a(raw))"
    }

    private static func fnv1a(_ raw: String) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash = hash.multipliedReportingOverflow(by: 0x100_0000_01B3).partialValue
        }
        return String(hash, radix: 36)
    }

    private static func png(of icon: Icon) -> Data? {
        (icon.image.representations.first as? NSBitmapImageRep)?
            .representation(using: .png, properties: [:])
    }

    private func file(for key: String) -> URL {
        directory.appendingPathComponent("\(key).png")
    }

    private func loadFromDisk(key: String) -> Icon? {
        guard let data = try? Data(contentsOf: file(for: key)) else { return nil }
        return Self.decode(data)
    }

    private func writeToDisk(png: Data, key: String) {
        let target = file(for: key)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let tmp = target.appendingPathExtension("\(ProcessInfo.processInfo.processIdentifier).tmp")
            try png.write(to: tmp)
            _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp)
        } catch {
            Self.logger.debug("favicon 落盘失败；key=\(key, privacy: .public) \(error.localizedDescription)")
        }
        pruneIfNeeded()
    }

    ///
    private static let maxFiles = 500
    private static let pruneEvery = 100

    private func pruneIfNeeded() {
        writesSincePrune += 1
        guard writesSincePrune >= Self.pruneEvery else { return }
        writesSincePrune = 0
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        ), files.count > Self.maxFiles else { return }
        func written(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
        }
        for url in files.sorted(by: { written($0) < written($1) }).prefix(files.count - Self.maxFiles) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
