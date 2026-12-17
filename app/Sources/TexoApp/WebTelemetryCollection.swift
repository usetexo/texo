import TexoCore
import Foundation

/// Only a local UI lease is accepted. All events, queueing, consent and
/// transport remain in the original ProductTelemetry/TelemetryClient.
@MainActor final class WebTelemetryCollection {
    struct Binding:Equatable {let nativeEpoch,resource,client,window,document,source,workspace:String}
    private struct Lease {let revision:UInt64,binding:Binding,until:TimeInterval,valid:@MainActor ()->Bool}
    private var product:(any WebTelemetryProductIdentity)?
    private var lease:Lease?
    private(set) var generation:UInt64=0
    private var leaseRevision:UInt64=0
    private let inspect:@MainActor ()->(any WebTelemetryProductIdentity)?
    private let now:@MainActor ()->TimeInterval
    private let telemetry:ProductTelemetry
    init(telemetry:ProductTelemetry = .shared,inspect:@escaping @MainActor ()->(any WebTelemetryProductIdentity)?={VerifiedWebTelemetryProduct.prepare()},now:@escaping @MainActor ()->TimeInterval={ProcessInfo.processInfo.systemUptime}) {
        self.telemetry=telemetry;self.inspect=inspect;self.now=now
    }
    func retire(client:String)async {generation &+= 1;if lease?.binding.client==client {lease=nil;await telemetry.suspendWebCollection()}}
    func expire()async {if lease != nil && !current {lease=nil;await telemetry.suspendWebCollection()}}
    private var current:Bool {guard let lease,now()<lease.until else{return false};return lease.valid() && product?.current==true}
    func renew(_ binding:Binding,enabled:Bool?,validate:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        let generation=self.generation
        try validate()
        guard UUID(uuidString:binding.nativeEpoch) != nil,UUID(uuidString:binding.client) != nil,UUID(uuidString:binding.document) != nil,
              [binding.resource,binding.window,binding.source,binding.workspace].allSatisfy({!$0.isEmpty && $0.utf8.count<=2048 && !$0.contains("\0")}) else{throw CocoaError(.coderInvalidValue)}
        if product==nil {product=inspect()}
        guard let product,product.current else{return ["format":1,"state":"policy-disabled","product":"texo-web","version":NSNull(),"leaseSeconds":0]}
        let until=now()+12
        leaseRevision &+= 1;let revision=leaseRevision
        lease=Lease(revision:revision,binding:binding,until:until,valid:{[weak self] in self?.generation==generation && (try? validate()) != nil})
        guard await telemetry.admitWebProduct(product,until:until,valid:{[weak self] in self?.lease?.revision==revision && self?.current==true}) else{throw CocoaError(.fileReadNoPermission)}
        let applied=await telemetry.configure(enabled:enabled==true).value
        try validate()
        guard current,lease?.binding==binding,applied else{throw CocoaError(.fileReadUnknown)}
        return ["format":1,"state":"supported","product":"texo-web","version":product.version,"leaseSeconds":12]
    }
}
