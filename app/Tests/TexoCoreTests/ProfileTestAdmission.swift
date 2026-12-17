import Foundation
@testable import TexoCore

/// Explicit private test lease, never an automatic production fallback. Several
/// readers in a unit test share this one process's real filesystem reservation.
@MainActor private var privateProfileLeases:[String:WorkspaceCommandLease]=[:]
@MainActor func privateProfileAdmission(root:String) throws -> BrowserProfileJarAdmission {
    let lease:WorkspaceCommandLease
    if let old=privateProfileLeases[root] {lease=old}
    else {lease=try WorkspaceCommandLease(root:root,name:"business-host");privateProfileLeases[root]=lease}
    let admission=try BrowserProfileJarAdmission(root:root)
    try admission.bindOwnerValidation {try lease.check()}
    return admission
}
