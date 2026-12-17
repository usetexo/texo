import Foundation

/// Display values only: directory identity and execution paths remain unchanged.
public struct DirectoryBindingPresentation: Equatable, Sendable {
    public struct ActiveRemote: Equatable, Sendable {
        public let name: String
        public let label: String
        public let relayTarget: String?
        public let machineID: String?

        public init(name: String, label: String, relayTarget: String? = nil, machineID: String? = nil) {
            self.name = name
            self.label = label
            self.relayTarget = relayTarget
            self.machineID = machineID
        }
    }

    public let subtitle: String
    public let tooltip: String

    public static func activeRemotes(
        from remotes: [Remote],
        labels: [String: String],
        syncedRemotes: [SyncedRemote] = []
    ) -> [ActiveRemote] {
        let syncedByName = Dictionary(
            syncedRemotes.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let nonRelayNames = Set(
            remotes.filter { !$0.isSelf && !$0.isRelay }.map { $0.name.lowercased() }
        )
        let hasRelayKeys = labels.keys.contains { $0.hasPrefix("relay:") }

        return remotes.compactMap { remote in
            guard !remote.isSelf else { return nil }
            let key = remote.name.lowercased()
            let relayFromHost: String? = if remote.isRelay {
                nonEmpty(String(remote.host.dropFirst("relay:".count)))
            } else {
                nil
            }
            let syncedRelay: String? = {
                guard let synced = syncedByName[key] else { return nil }
                if let r = nonEmpty(synced.relayName) {
                    if !remote.isRelay, r.lowercased() != key, nonRelayNames.contains(r.lowercased()) {
                        return nil
                    }
                    return r
                }
                if synced.host.hasPrefix("relay:") {
                    return nonEmpty(String(synced.host.dropFirst("relay:".count)))
                }
                return nil
            }()
            let relayTarget = relayFromHost ?? syncedRelay
            let machineID = nonEmpty(remote.machine)
            let label = resolveDisplayLabel(
                name: remote.name,
                isRelay: remote.isRelay,
                relayTarget: relayTarget,
                machineID: machineID,
                labels: labels,
                hasRelayKeys: hasRelayKeys
            )
            return ActiveRemote(name: remote.name, label: label, relayTarget: relayTarget, machineID: machineID)
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func resolveDisplayLabel(
        name: String,
        isRelay: Bool,
        relayTarget: String?,
        machineID: String?,
        labels: [String: String],
        hasRelayKeys: Bool
    ) -> String {
        let key = name.lowercased()
        if let label = nonEmpty(labels[key]) { return label }
        if isRelay, let target = relayTarget?.lowercased() {
            if let label = nonEmpty(labels[key + "@relay:" + target]) { return label }
            if let label = nonEmpty(labels["relay:" + target]) { return label }
            if !hasRelayKeys, let label = nonEmpty(labels[target]) { return label }
        } else {
            if let target = relayTarget?.lowercased() {
                if let label = nonEmpty(labels["relay:" + target]) { return label }
                if !hasRelayKeys, let label = nonEmpty(labels[target]) { return label }
            }
            if let machineID {
                let derived = MachineIdentity.relayName(id: machineID).lowercased()
                let idKey = machineID.lowercased()
                if let label = nonEmpty(labels["relay:" + derived]) { return label }
                if !hasRelayKeys, let label = nonEmpty(labels[derived]) { return label }
                if let label = nonEmpty(labels["relay:" + idKey]) { return label }
                if !hasRelayKeys, let label = nonEmpty(labels[idKey]) { return label }
            }
        }
        return name
    }

    public init(
        bindings: [SidebarLayout.BoundDirectory] = [],
        remotes: [ActiveRemote] = [],
        home: String = ""
    ) {
        struct Resolved {
            let id: String
            let label: String
        }
        var byName: [String: Resolved] = [:]
        var byRelay: [String: Resolved] = [:]
        var byMachineID: [String: Resolved] = [:]
        for remote in remotes {
            let id = remote.name.lowercased()
            let resolved = Resolved(id: id, label: remote.label)
            byName[id] = resolved
            if let relay = Self.nonEmpty(remote.relayTarget)?.lowercased(), byRelay[relay] == nil {
                byRelay[relay] = resolved
            }
            if let machineID = Self.nonEmpty(remote.machineID) {
                let idKey = machineID.lowercased()
                if byMachineID[idKey] == nil { byMachineID[idKey] = resolved }
                let derived = MachineIdentity.relayName(id: machineID).lowercased()
                if byRelay[derived] == nil { byRelay[derived] = resolved }
            }
        }

        func resolve(_ raw: String) -> Resolved? {
            let isPlaceholder = raw.hasPrefix("@")
            var identity = String(raw.drop(while: { $0 == "@" }))
            let isRemotePrefixed = identity.hasPrefix("remote:")
            if isRemotePrefixed { identity = String(identity.dropFirst(7)) }
            let key = identity.lowercased()
            guard !key.isEmpty else { return nil }
            if isRemotePrefixed { return byName[key] ?? byRelay[key] }
            if UUID(uuidString: identity) != nil {
                if let direct = byMachineID[key] { return direct }
                let relay = MachineIdentity.relayName(id: identity).lowercased()
                return byRelay[relay] ?? byName[relay]
            }
            if isPlaceholder { return byRelay[key] ?? byName[key] ?? byMachineID[key] }
            return byName[key] ?? byRelay[key] ?? byMachineID[key]
        }

        var visible: [(remote: Resolved?, path: String)] = []
        var seenRemotes = Set<String>()
        for binding in bindings {
            guard !binding.path.isEmpty else { continue }
            guard let raw = binding.remote else {
                visible.append((nil, binding.path))
                continue
            }
            guard let matched = resolve(raw) else { continue }
            guard seenRemotes.insert("\(matched.id)\0\(binding.path)").inserted else { continue }
            visible.append((matched, binding.path))
        }

        subtitle = visible.map { entry in
            let last = (entry.path as NSString).lastPathComponent
            return entry.remote.map { "\($0.label):\(last)" } ?? last
        }.joined(separator: " · ")

        tooltip = visible.map { entry in
            var path = entry.path
            if entry.remote == nil, !home.isEmpty,
               path == home || path.hasPrefix(home + "/") {
                path = "~" + path.dropFirst(home.count)
            }
            return "\(entry.remote?.label ?? "本机")  \(path)"
        }.joined(separator: "\n")
    }
}
