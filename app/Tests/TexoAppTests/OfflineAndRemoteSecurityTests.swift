import AppKit
import Foundation
import Testing
@testable import TexoApp
@testable import TexoCore

private final class InterceptingURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?
    private nonisolated(unsafe) static var recordedURLs: [URL] = []

    static func reset(handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))? = nil) {
        lock.lock()
        self.handler = handler
        self.recordedURLs = []
        lock.unlock()
    }

    static func snapshotURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recordedURLs
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        if let url = request.url { Self.recordedURLs.append(url) }
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (response, data) = currentHandler(request)
        if (300..<400).contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location"),
           let target = URL(string: location, relativeTo: request.url)?.absoluteURL
        {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SpyMarkdownImageLoader: AgentMarkdownImageLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(url: URL, allowRemoteFetch: Bool)] = []

    func load(
        _ source: AgentMarkdownImage, directory: String?, remote: String?,
        files: any RemoteFileReading, allowRemoteFetch: Bool
    ) async throws -> AgentMarkdownImageLoader.Loaded {
        lock.withLock {
            calls.append((source.destination, allowRemoteFetch))
        }

        let context = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return .init(image: context.makeImage()!)
    }

    func snapshot() -> [(url: URL, allowRemoteFetch: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

private func makeValidPNGData() throws -> Data {
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 16, bitsPerPixel: 32
    ))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 4, height: 4).fill()
    NSGraphicsContext.restoreGraphicsState()
    return try #require(rep.representation(using: .png, properties: [:]))
}

@MainActor
@Suite(.serialized, AppKitTestScope())
struct OfflineAndRemoteSecurityTests {

    @Test("AgentTools 启动与定时轮询默认一律传 --offline，仅显式点击检查更新时不带 --offline")
    func agentToolsStartAndTimerAreOfflineUntilExplicitOnlineRefresh() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-agent-tools-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let callsFile = root.appendingPathComponent("calls.log")
        let fakeCtx = root.appendingPathComponent("texo")
        let script = """
        #!/bin/sh
        echo "$*" >> "\(callsFile.path)"
        echo '{"tools":[{"id":"claude","name":"Claude Code","installed":true,"path":"/usr/bin/true","on_path":true,"version":"2.1.1","update_available":false,"install_command":"test"}]}'
        exit 0
        """
        try script.write(to: fakeCtx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCtx.path)

        let tools = AgentTools(ctx: fakeCtx, preferences: nil)
        defer { tools.stop() }

        func readCalls() -> [String] {
            let text = (try? String(contentsOf: callsFile, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init)
        }

        tools.start(interval: 0.12)
        for _ in 0..<80 {
            let calls = readCalls()
            let offlineFullCount = calls.filter { $0 == "agent-tools --json --offline" }.count
            if offlineFullCount >= 2 && !tools.checking { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        tools.stop()

        let startupAndTimerCalls = readCalls()
        #expect(!startupAndTimerCalls.isEmpty)
        #expect(startupAndTimerCalls.allSatisfy { $0.contains("--offline") },
                "启动与定时轮询绝不能发起不带 --offline 的调用，实际：\(startupAndTimerCalls)")
        #expect(startupAndTimerCalls.filter { $0 == "agent-tools --json --offline" }.count >= 2,
                "应至少包含一次启动离线探测与一次定时离线轮询，实际：\(startupAndTimerCalls)")

        if let task = tools.refresh() { await task.value }
        let afterDefaultRefresh = readCalls()
        #expect(afterDefaultRefresh.last == "agent-tools --json --offline")
        #expect(afterDefaultRefresh.allSatisfy { $0.contains("--offline") })

        if let task = tools.refresh(offline: false) { await task.value }
        let afterExplicitOnline = readCalls()
        #expect(afterExplicitOnline.last == "agent-tools --json",
                "显式检查更新应调用不带 --offline 的命令，实际：\(afterExplicitOnline)")
    }


    @Test("AgentMarkdownImageViewModel 对远程图默认不自动下载，点击后才加载；本地图保持直接加载")
    func markdownImageViewModelRequiresClickForRemoteImages() async throws {
        let spy = SpyMarkdownImageLoader()
        let vm = AgentMarkdownImageViewModel(loader: spy)
        let remoteImage = try #require(AgentMarkdownImage.parse("![Chart](https://cdn.example.com/chart.png)"))

        await vm.load(remoteImage, directory: nil, remote: nil, remoteFiles: UnavailableRemoteFiles())
        #expect(vm.awaitingUserApproval)
        #expect(vm.image == nil)
        #expect(vm.failure == nil)
        #expect(spy.snapshot().isEmpty)

        await vm.load(remoteImage, directory: nil, remote: nil, remoteFiles: UnavailableRemoteFiles(), allowRemoteFetch: true)
        #expect(!vm.awaitingUserApproval)
        #expect(vm.image != nil)
        #expect(vm.failure == nil)
        #expect(spy.snapshot().count == 1)
        #expect(spy.snapshot().first?.allowRemoteFetch == true)

        let localImage = try #require(AgentMarkdownImage.parse("![QR](/tmp/local-qr.png)"))
        await vm.load(localImage, directory: nil, remote: nil, remoteFiles: UnavailableRemoteFiles())
        #expect(!vm.awaitingUserApproval)
        #expect(vm.image != nil)
        #expect(spy.snapshot().count == 2)
    }

    @Test("NativeMarkdownImageBlockView 渲染远程图默认进入点击加载占位，不自动发起网络请求")
    func nativeMarkdownImageBlockViewDoesNotAutoFetchRemoteImage() throws {
        let block = NativeMarkdownImageBlockView(frame: NSRect(x: 0, y: 0, width: 360, height: 60))
        let remoteImage = try #require(AgentMarkdownImage.parse("![Remote](https://img.example.com/demo.png)"))
        let height = block.configure(
            source: remoteImage,
            directory: nil,
            remote: nil,
            remoteFiles: UnavailableRemoteFiles(),
            maxSize: NSSize(width: 360, height: 300),
            width: 360
        )
        #expect(height > 0)
        #expect(block.awaitingUserApproval)
        block.cancelTasks()
    }

    @Test("TranscriptTextView 渲染远程图默认生成点击加载链接且包含域名，不自动下载")
    func transcriptTextViewRendersClickToLoadPlaceholderForRemoteImage() throws {
        let keeper = TranscriptTextView.Keeper()
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        keeper.text = text
        let msg = AgentStreamMessage(
            id: 1, role: .assistant,
            text: "![Banner](https://media.example.org/banner.png)"
        )
        keeper.apply(
            rows: [.assistant(msg)],
            revision: 1,
            expanded: .init(),
            bodySize: 13,
            foreground: .labelColor
        )
        let storage = try #require(text.textContentStorage?.textStorage)
        #expect(storage.string.contains("media.example.org"))
        var foundLoadLink = false
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let url = value as? URL, url.scheme == TranscriptTextView.Keeper.remoteImageLoadScheme {
                foundLoadLink = true
            }
        }
        #expect(foundLoadLink)
        keeper.stop()
    }

    @Test("AgentMarkdownImageLoader 默认拒绝未授权远程加载、拒绝私网/环回、禁止 HTTP 重定向并允许公网 200")
    func markdownImageLoaderEnforcesConsentSSRFAndNoRedirect() async throws {
        let pngData = try makeValidPNGData()
        let session = RemoteURLSecurity.makeEphemeralSession(protocolClasses: [InterceptingURLProtocol.self])
        defer {
            session.invalidateAndCancel()
            InterceptingURLProtocol.reset()
        }

        InterceptingURLProtocol.reset { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, pngData)
        }
        let publicImage = try #require(AgentMarkdownImage.parse("![Public](https://cdn.example.com/ok.png)"))
        do {
            _ = try await AgentMarkdownImageLoader.load(
                publicImage,
                directory: nil,
                remote: nil,
                files: UnavailableRemoteFiles(),
                allowRemoteFetch: false,
                session: session,
                resolver: { _ in ["93.184.216.34"] }
            )
            Issue.record("未点击加载时不应下载远程图片")
        } catch let error as AgentMarkdownImage.ImageError {
            #expect(error == .remoteLoadRequired)
        }
        #expect(InterceptingURLProtocol.snapshotURLs().isEmpty)

        let blockedSources = [
            "http://localhost:8080/a.png",
            "http://127.0.0.1/a.png",
            "http://10.0.0.1/a.png",
            "http://172.16.0.1/a.png",
            "http://192.168.1.1/a.png",
            "http://169.254.169.254/latest/meta-data/",
            "http://[::1]/a.png",
            "http://[fc00::1]/a.png",
            "http://[fe80::1]/a.png",
        ]
        for raw in blockedSources {
            let source = try #require(AgentMarkdownImage.parse("![Blocked](\(raw))"))
            do {
                _ = try await AgentMarkdownImageLoader.load(
                    source, directory: nil, remote: nil,
                    files: UnavailableRemoteFiles(),
                    allowRemoteFetch: true,
                    session: session,
                    resolver: { _ in ["93.184.216.34"] }
                )
                Issue.record("应拒绝私网/环回地址：\(raw)")
            } catch let error as AgentMarkdownImage.ImageError {
                #expect(error == .blockedHost, "预期 blockedHost，实际 \(error) for \(raw)")
            }
        }
        let rebindSource = try #require(AgentMarkdownImage.parse("![Rebind](https://rebind.example/a.png)"))
        do {
            _ = try await AgentMarkdownImageLoader.load(
                rebindSource, directory: nil, remote: nil,
                files: UnavailableRemoteFiles(),
                allowRemoteFetch: true,
                session: session,
                resolver: { _ in ["192.168.1.10"] }
            )
            Issue.record("应拒绝解析到私网 IP 的域名")
        } catch let error as AgentMarkdownImage.ImageError {
            #expect(error == .blockedHost)
        }
        #expect(InterceptingURLProtocol.snapshotURLs().isEmpty, "被拒绝的地址绝不能发起任何底层请求")

        InterceptingURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "http://127.0.0.1/secret.png"]
            )!
            return (response, Data())
        }
        do {
            _ = try await AgentMarkdownImageLoader.load(
                publicImage, directory: nil, remote: nil,
                files: UnavailableRemoteFiles(),
                allowRemoteFetch: true,
                session: session,
                resolver: { _ in ["93.184.216.34"] }
            )
            Issue.record("302 重定向不应被跟随也不应解码成功")
        } catch let error as AgentMarkdownImage.ImageError {
            #expect(error == .invalidImage)
        }
        let redirectRequests = InterceptingURLProtocol.snapshotURLs()
        #expect(redirectRequests.count == 1)
        #expect(redirectRequests.first?.host == "cdn.example.com")

        InterceptingURLProtocol.reset { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, pngData)
        }
        let loaded = try await AgentMarkdownImageLoader.load(
            publicImage, directory: nil, remote: nil,
            files: UnavailableRemoteFiles(),
            allowRemoteFetch: true,
            session: session,
            resolver: { _ in ["93.184.216.34"] }
        )
        #expect(loaded.image.width > 0)
        #expect(loaded.image.height > 0)
        #expect(InterceptingURLProtocol.snapshotURLs().count == 1)
    }


    @Test("FaviconStore.fetch 仅允许 data: 与公网 http/https，拒绝 file://、私网/环回与重定向")
    func faviconStoreFetchRejectsUnsafeSchemesPrivateHostsAndRedirects() async throws {
        let pngData = try makeValidPNGData()
        let session = RemoteURLSecurity.makeEphemeralSession(protocolClasses: [InterceptingURLProtocol.self])
        defer {
            session.invalidateAndCancel()
            InterceptingURLProtocol.reset()
        }

        InterceptingURLProtocol.reset { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, pngData)
        }

        let dataURL = "data:image/png;base64,\(pngData.base64EncodedString())"
        let inlineResult = await FaviconStore.fetch(
            dataURL, cookies: nil, session: session, resolver: { _ in ["93.184.216.34"] }
        )
        #expect(inlineResult == pngData)
        #expect(InterceptingURLProtocol.snapshotURLs().isEmpty)

        let blockedHrefs = [
            "file:///etc/passwd",
            "ftp://example.com/favicon.ico",
            "javascript:alert(1)",
            "http://localhost/favicon.ico",
            "http://127.0.0.1/favicon.ico",
            "http://10.0.0.1/favicon.ico",
            "http://172.16.0.1/favicon.ico",
            "http://192.168.1.1/favicon.ico",
            "http://169.254.169.254/favicon.ico",
            "http://[::1]/favicon.ico",
            "http://[fc00::1]/favicon.ico",
            "http://[fe80::1]/favicon.ico",
        ]
        for href in blockedHrefs {
            let result = await FaviconStore.fetch(
                href, cookies: nil, session: session, resolver: { _ in ["93.184.216.34"] }
            )
            #expect(result == nil, "应拒绝不安全的 favicon 地址：\(href)")
        }
        let privateDNSResult = await FaviconStore.fetch(
            "https://rebind.example/favicon.ico",
            cookies: nil,
            session: session,
            resolver: { _ in ["127.0.0.1"] }
        )
        #expect(privateDNSResult == nil)
        #expect(InterceptingURLProtocol.snapshotURLs().isEmpty, "被拒绝的 favicon 地址绝不能发起底层请求")

        InterceptingURLProtocol.reset { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "http://127.0.0.1/internal.ico"]
            )!
            return (response, Data())
        }
        let redirectResult = await FaviconStore.fetch(
            "https://example.com/favicon.ico",
            cookies: nil,
            session: session,
            resolver: { _ in ["93.184.216.34"] }
        )
        #expect(redirectResult == nil)
        let redirectCalls = InterceptingURLProtocol.snapshotURLs()
        #expect(redirectCalls.count == 1)
        #expect(redirectCalls.first?.host == "example.com")

        InterceptingURLProtocol.reset { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, pngData)
        }
        let okResult = await FaviconStore.fetch(
            "https://example.com/favicon.ico",
            cookies: nil,
            session: session,
            resolver: { _ in ["93.184.216.34"] }
        )
        #expect(okResult == pngData)
        #expect(InterceptingURLProtocol.snapshotURLs().count == 1)
    }
}
