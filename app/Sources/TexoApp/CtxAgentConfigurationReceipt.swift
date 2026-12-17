import Foundation

struct CtxAgentConfigurationReceipt: Equatable {
    let requestID, runtimeEpoch, sessionID, outcome: String
    init?(_ value:[String:Any]) {
        guard let request=value["request_id"] as? String,UUID(uuidString:request) != nil,
              let epoch=value["runtime_epoch"] as? String,!epoch.isEmpty,epoch.utf8.count<=256,
              let session=value["session_id"] as? String,!session.isEmpty,session.utf8.count<=256,
              let outcome=value["outcome"] as? String,["pending","applied","rejected","unknown"].contains(outcome) else {return nil}
        requestID=request.lowercased();runtimeEpoch=epoch;sessionID=session;self.outcome=outcome
    }
}
