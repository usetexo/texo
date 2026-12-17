import Foundation
import Testing

@testable import TexoCore

@Suite("同步客户端")
struct SyncClientTests {
    @Test func distributionDefaults() throws {
        #expect(AppSettings().syncServerURL == nil)
        #expect(AppSettings.telemetryEndpoint(in: [:]) == nil)
        #expect(AppSettings.telemetryEndpoint(in: ["TEXO_TELEMETRY_ENDPOINT": ""]) == nil)
        let endpoint = "https://metrics.example.org/texo/events"
        #expect(AppSettings.telemetryEndpoint(in: ["TEXO_TELEMETRY_ENDPOINT": endpoint])?.absoluteString == endpoint)
    }

    ///
    @Test("端点接在子目录后面，不会拼出双斜杠")
    func joinsPathsUnderASubdirectory() {
        let client = SyncClient(baseURL: URL(string: "https://sync.example.org/sync")!)
        #expect(
            client.endpoint("/v1/vault").absoluteString
                == "https://sync.example.org/sync/v1/vault"
        )

        let trailing = SyncClient(baseURL: URL(string: "https://sync.example.org/sync/")!)
        #expect(
            trailing.endpoint("/v1/vault").absoluteString
                == "https://sync.example.org/sync/v1/vault"
        )
    }

    @Test("独占域名和本机端口也照样对")
    func joinsPathsAtTheRoot() {
        #expect(
            SyncClient(baseURL: URL(string: "https://sync.example.com")!)
                .endpoint("/healthz").absoluteString == "https://sync.example.com/healthz"
        )
        #expect(
            SyncClient(baseURL: URL(string: "http://127.0.0.1:18090")!)
                .endpoint("/v1/login").absoluteString == "http://127.0.0.1:18090/v1/login"
        )
    }

    @Test("没写 scheme 的补 https，绝不补 http")
    func completesTheSchemeSafely() {
        var settings = AppSettings()
        settings.syncServer = "sync.example.org/sync"
        #expect(settings.syncServerURL?.absoluteString == "https://sync.example.org/sync")

        settings.syncServer = "http://127.0.0.1:18090"
        #expect(
            settings.syncServerURL?.absoluteString == "http://127.0.0.1:18090",
            "明确写了 http 就照办 —— 自检和开发要连本机那一个"
        )

        settings.syncServer = "   "
        #expect(settings.syncServerURL == nil)

        settings.syncServer = "not a url"
        #expect(settings.syncServerURL == nil)

        settings.syncServer = "什么呀"
        #expect(settings.syncServerURL?.host == "xn--6iq3ku9l")
    }
}
