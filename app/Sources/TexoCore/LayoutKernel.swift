import CTexoLayout
import Foundation

/// The native host supplies storage and transport; all register reduction uses texo-layout.
enum LayoutKernel {
    struct CreationContext:Decodable {var cwd:String?;var from:String?;var declaredProfile:String?;var profile:String?}
    static func context(_ layout:SidebarLayout,workspace:Workspace? = nil,folder:String?,machine:String? = nil)->CreationContext {
        reduce("resolve_context",["layout":object(layout),"workspace":workspace.map(object) ?? [:],
            "folder":folder as Any? ?? NSNull(),"machine":machine ?? "local"])
    }

    static func mutate(_ state: Workspaces, command: [String:Any]) throws -> Workspaces {
        try call("mutate", ["state":object(state),"command":command], as:Workspaces.self)
    }
    static func mutate(_ layout: SidebarLayout, command: [String:Any], members: Set<String> = []) throws -> SidebarLayout {
        let id = "texo-layout-scope"
        // Import adapters may still be dissolving retired containers. Construct a
        // raw scope without re-entering Workspaces' eager legacy normalization.
        let state:[String:Any] = ["currentID":id,"list":[["id":id,"name":"","layout":object(layout),"members":members.sorted()]]]
        var command=command
        command["workspace"]=id
        struct Entry:Decodable {var id:String;var layout:SidebarLayout}
        struct Snapshot:Decodable {var list:[Entry]}
        // Decode this scoped projection directly: Workspaces' legacy import calls
        // annotation commands itself and must not recursively import the same marks.
        let result=try call("mutate",["state":state,"command":command],as:Snapshot.self)
        guard let updated=result.list.first(where:{$0.id==id})?.layout else {throw Failure(message:"业务内核没有返回目标布局")}
        return updated
    }
    struct Envelope<T: Decodable>: Decodable {
        var version: Int
        var value: T?
        var error: String?
    }
    static func object<T: Encodable>(_ value: T) -> Any {
        autoreleasepool {
            try! JSONSerialization.jsonObject(with: WorkspaceSyncProjection.encoder.encode(value))
        }
    }
    private static func invoke<T: Decodable>(_ data: Data, as: T.Type = T.self) throws -> T {
        let output: Data = try data.withUnsafeBytes { buffer in
            guard let pointer = texo_layout_call(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count) else {
                throw Failure(message: "Business core returned no result")
            }
            defer { texo_layout_free(pointer) }
            return Data(bytes: pointer, count: strlen(pointer))
        }
        let envelope = try JSONDecoder().decode(Envelope<T>.self, from: output)
        guard envelope.version == 1, let result = envelope.value else {
            throw Failure(message: envelope.error ?? "Business core result version incompatible")
        }
        return result
    }
    private static func invokeOptional<T: Decodable>(_ data: Data, as: T.Type = T.self) throws -> T? {
        let output: Data = try data.withUnsafeBytes { buffer in
            guard let pointer = texo_layout_call(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count) else {
                throw Failure(message: "Business core returned no result")
            }
            defer { texo_layout_free(pointer) }
            return Data(bytes: pointer, count: strlen(pointer))
        }
        let envelope = try JSONDecoder().decode(Envelope<T>.self, from: output)
        guard envelope.version == 1, envelope.error == nil else {
            throw Failure(message: envelope.error ?? "Business core result version incompatible")
        }
        return envelope.value
    }
    static func callEncodable<Request: Encodable, T: Decodable>(_ request: Request, as: T.Type = T.self) throws -> T {
        let data = try JSONEncoder().encode(request)
        return try invoke(data, as: T.self)
    }
    static func reduceEncodable<Request: Encodable, T: Decodable>(_ method: String, _ request: Request, as: T.Type = T.self) -> T {
        do { return try callEncodable(request, as: T.self) }
        catch { preconditionFailure("texo-layout \(method): \(error)") }
    }
    static func call<T: Decodable>(_ method: String, _ arguments: [String: Any], as: T.Type = T.self) throws -> T {
        try autoreleasepool {
            var request = arguments
            request["version"] = 1
            request["method"] = method
            let data = try JSONSerialization.data(withJSONObject: request, options: [])
            return try invoke(data, as: T.self)
        }
    }
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }
    /// Total reducers only: a broken ABI must stop publication, never synthesize empty data.
    static func reduce<T: Decodable>(_ method: String, _ arguments: [String: Any], as: T.Type = T.self) -> T {
        do { return try call(method, arguments, as: T.self) }
        catch { preconditionFailure("texo-layout \(method): \(error)") }
    }
    static func callOptional<T: Decodable>(_ method: String, _ arguments: [String: Any], as: T.Type = T.self) throws -> T? {
        try autoreleasepool {
            var request = arguments
            request["version"] = 1
            request["method"] = method
            let data = try JSONSerialization.data(withJSONObject: request, options: [])
            return try invokeOptional(data, as: T.self)
        }
    }
    static func reduceOptional<T: Decodable>(_ method: String, _ arguments: [String: Any], as: T.Type = T.self) -> T? {
        do { return try callOptional(method, arguments, as: T.self) }
        catch { preconditionFailure("texo-layout \(method): \(error)") }
    }

    static func hostHandle(root: String, machine: String = "local", seed: Workspaces? = nil, request: [String: Any]) throws -> [String: Any] {
        try autoreleasepool {
            var args: [String: Any] = ["root": root, "machine": machine, "request": request]
            if let seed { args["seed"] = object(seed) }
            let data = try callData("host_handle", args)
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
    }

    static func syncPreparePush(root: String, masterKeyBase64: String, limit: Int = 64) throws -> [String: Any] {
        try autoreleasepool {
            let data = try callData("sync_prepare_push", ["root": root, "masterKey": masterKeyBase64, "limit": limit])
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
    }

    static func syncApplyPull(root: String, masterKeyBase64: String, changes: [[String: Any]], nextCursor: UInt64, epoch: Int64) throws -> [String: Any] {
        try autoreleasepool {
            let data = try callData("sync_apply_pull", ["root": root, "masterKey": masterKeyBase64, "changes": changes, "nextCursor": nextCursor, "epoch": epoch])
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
    }

    static func syncAckPush(root: String, acked: [String]) throws {
        try autoreleasepool {
            _ = try callData("sync_ack_push", ["root": root, "acked": acked])
        }
    }

    private static func callData(_ method: String, _ arguments: [String: Any]) throws -> Data {
        try autoreleasepool {
            var request = arguments
            request["version"] = 1
            request["method"] = method
            let data = try JSONSerialization.data(withJSONObject: request, options: [])
            let output: Data = try data.withUnsafeBytes { buffer in
                guard let pointer = texo_layout_call(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count) else {
                    throw Failure(message: "Business core returned no result")
                }
                defer { texo_layout_free(pointer) }
                return Data(bytes: pointer, count: strlen(pointer))
            }
            let envelope = try JSONSerialization.jsonObject(with: output) as? [String: Any]
            guard (envelope?["version"] as? Int) == 1, let value = envelope?["value"] else {
                throw Failure(message: (envelope?["error"] as? String) ?? "Business core result version incompatible")
            }
            return try JSONSerialization.data(withJSONObject: value)
        }
    }
}

public enum CoreLayoutBridge {
    private struct OperationContextRequest: Encodable {
        var version = 1
        var method = "host_operation_context"
        var root: String
    }
    private struct MergeOperationsRequest: Encodable {
        var version = 1
        var method = "host_merge_operations"
        var root: String
        var operations: [WorkspaceOperation]
    }
    public static func operationContext(root: String) throws -> [WorkspaceOperation] {
        try LayoutKernel.callEncodable(OperationContextRequest(root: root), as: [WorkspaceOperation].self)
    }

    public static func mergeOperations(root: String, operations: [WorkspaceOperation]) throws {
        guard !operations.isEmpty else { return }
        struct Result: Decodable { let merged: Bool }
        _ = try LayoutKernel.callEncodable(MergeOperationsRequest(root: root, operations: operations), as: Result.self)
    }

    public static func hostHandle(root: String, machine: String = "local", seed: Workspaces? = nil, request: [String: Any]) throws -> [String: Any] {
        try LayoutKernel.hostHandle(root: root, machine: machine, seed: seed, request: request)
    }

    public static func syncPreparePush(root: String, masterKeyBase64: String, limit: Int = 64) throws -> [String: Any] {
        try LayoutKernel.syncPreparePush(root: root, masterKeyBase64: masterKeyBase64, limit: limit)
    }

    public static func syncApplyPull(root: String, masterKeyBase64: String, changes: [[String: Any]], nextCursor: UInt64, epoch: Int64) throws -> [String: Any] {
        try LayoutKernel.syncApplyPull(root: root, masterKeyBase64: masterKeyBase64, changes: changes, nextCursor: nextCursor, epoch: epoch)
    }

    public static func syncAckPush(root: String, acked: [String]) throws {
        try LayoutKernel.syncAckPush(root: root, acked: acked)
    }
}

/// Native owner of a Rust resident incremental vault operation engine.
/// Eliminates O(N) full-journal serialization across the C ABI on every edit/query.
final class ResidentVaultKernel: @unchecked Sendable {
    private let handle: OpaquePointer

    init() {
        guard let ptr = texo_layout_vault_new() else {
            preconditionFailure("texo_layout_vault_new returned null")
        }
        handle = ptr
    }

    deinit {
        texo_layout_vault_free(handle)
    }

    func call<Request: Encodable, T: Decodable>(_ request: Request, as: T.Type = T.self) throws -> T {
        let data = try JSONEncoder().encode(request)
        let output: Data = try data.withUnsafeBytes { buffer in
            guard let pointer = texo_layout_vault_call(handle, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count) else {
                throw LayoutKernel.Failure(message: "Business core returned no result")
            }
            defer { texo_layout_free(pointer) }
            return Data(bytes: pointer, count: strlen(pointer))
        }
        let envelope = try JSONDecoder().decode(LayoutKernel.Envelope<T>.self, from: output)
        guard envelope.version == 1, let result = envelope.value else {
            throw LayoutKernel.Failure(message: envelope.error ?? "Business core result version incompatible")
        }
        return result
    }

    func reduce<Request: Encodable, T: Decodable>(_ method: String, _ request: Request, as: T.Type = T.self) -> T {
        do { return try call(request, as: T.self) }
        catch { preconditionFailure("texo-layout vault.\(method): \(error)") }
    }
}

/// Native owner of a Rust resident session directory (`texo-layout`
/// `session_directory`): per-machine active sessions, archived ids, offline
/// snapshots and the versioned offline cache. The Rust handle serializes calls
/// behind its own mutex, so the wrapper is as thread-safe as `ResidentVaultKernel`.
final class ResidentSessionDirectory: @unchecked Sendable {
    private let handle: OpaquePointer

    init() {
        guard let ptr = texo_layout_directory_new() else {
            preconditionFailure("texo_layout_directory_new returned null")
        }
        handle = ptr
    }

    deinit {
        texo_layout_directory_free(handle)
    }

    private func invoke(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { buffer in
            guard let pointer = texo_layout_directory_call(handle, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count) else {
                throw LayoutKernel.Failure(message: "Business core returned no result")
            }
            defer { texo_layout_free(pointer) }
            return Data(bytes: pointer, count: strlen(pointer))
        }
    }

    private func request(_ method: String, _ arguments: [String: Any]) throws -> Data {
        var request = arguments
        request["version"] = 1
        request["method"] = method
        return try JSONSerialization.data(withJSONObject: request, options: [])
    }

    /// Typed result of one `{"version":1,"method":…}` request.
    func call<T: Decodable>(_ method: String, _ arguments: [String: Any] = [:], as: T.Type = T.self) throws -> T {
        try autoreleasepool {
            let output = try invoke(request(method, arguments))
            let envelope = try JSONDecoder().decode(LayoutKernel.Envelope<T>.self, from: output)
            guard envelope.version == 1, envelope.error == nil, let result = envelope.value else {
                throw LayoutKernel.Failure(message: envelope.error ?? "Business core result version incompatible")
            }
            return result
        }
    }

    /// The `value` of one request as a JSON object (export / import payloads).
    func callObject(_ method: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        try autoreleasepool {
            let output = try invoke(request(method, arguments))
            let envelope = try JSONSerialization.jsonObject(with: output) as? [String: Any]
            guard (envelope?["version"] as? Int) == 1, envelope?["error"] == nil,
                  let value = envelope?["value"] as? [String: Any] else {
                throw LayoutKernel.Failure(message: (envelope?["error"] as? String) ?? "Business core result version incompatible")
            }
            return value
        }
    }
}
