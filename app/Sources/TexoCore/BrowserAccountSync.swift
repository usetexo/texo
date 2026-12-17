import Foundation

/// Headless lifetime for the existing account SyncEngine. It neither logs in nor
/// changes server/account/key configuration. Already-signed-in accounts use their
/// ordinary encrypted outbox; logged-out browsing never issues network requests.
@MainActor public final class BrowserAccountSync {
    private let engine:SyncEngine?
    private var scheduled:Task<Void,Never>?
    private var running=false
    public private(set) var issue:String?
    public var accountScope:String {engine?.account ?? "local"}
    public init(vault:WebCredentialVault,root:String,server:URL?) {
        engine=server.map {SyncEngine(vault:vault,client:SyncClient(baseURL:$0),stateURL:URL(fileURLWithPath:root).appendingPathComponent("sync-account.json"))}
    }
    public func start() {guard engine?.account != nil else {return};schedule(after:0)}
    public func changed() {guard engine?.account != nil else {return};schedule(after:2)}
    private func schedule(after seconds:UInt64) {
        scheduled?.cancel()
        scheduled=Task { [weak self] in
            if seconds>0 {try? await Task.sleep(for:.seconds(seconds))}
            guard !Task.isCancelled,let self else {return}
            await synchronize()
        }
    }
    private func synchronize() async {
        guard !running,let engine,engine.account != nil else {return}
        running=true
        do {try await engine.sync();issue=nil}
        catch {issue="密码已保存在本机；账号同步尚未完成，请检查同步连接。"}
        running=false
        schedule(after:30)
    }
}
