import Foundation

/// Read-only derived indexes of the broker inventory. Routine session changes
/// touch the changed ID and the active array, without walking archived history.
public struct ActiveSessionIndex {
    public private(set) var sessions: [Session] = []
    public private(set) var archivedIDs: Set<String> = []
    public private(set) var localArchivedIDs: Set<String> = []
    public private(set) var localArchives: [String: Session] = [:]
    public private(set) var positions: [String: Int] = [:]
    public private(set) var inspectedRecords = 0
    public private(set) var localArchiveRevision = 0
    public private(set) var archives: [String: Session] = [:]
    public private(set) var archiveRevision = 0
    public private(set) var tuiViewHelperIDs: Set<String> = []
    private var activePositions: [String: Int] = [:]

    public init() {}

    public mutating func replace(_ inventory: [Session]) {
        positions = Dictionary(uniqueKeysWithValues: inventory.enumerated().map { ($0.element.id, $0.offset) })
        sessions = []
        archivedIDs = []
        localArchivedIDs = []
        localArchives = [:]
        archives = [:]
        archiveRevision &+= 1
        localArchiveRevision &+= 1
        activePositions = [:]
        tuiViewHelperIDs = []
        for session in inventory { update(session, position: positions[session.id]!) }
    }

    public mutating func update(_ session: Session, position: Int) {
        inspectedRecords += 1
        if positions[session.id] != position { positions[session.id] = position }
        if session.isTUIViewHelper {
            tuiViewHelperIDs.insert(session.id)
            if let index = activePositions.removeValue(forKey: session.id) {
                sessions.remove(at: index)
                for offset in index..<sessions.count { activePositions[sessions[offset].id] = offset }
            }
            if archives.removeValue(forKey: session.id) != nil { archiveRevision &+= 1 }
            archivedIDs.remove(session.id)
            localArchivedIDs.remove(session.id)
            if localArchives.removeValue(forKey: session.id) != nil { localArchiveRevision &+= 1 }
            return
        }
        if session.archived {
            if archives[session.id] != session {
                archives[session.id] = session
                archiveRevision &+= 1
            }
            if !archivedIDs.contains(session.id) { archivedIDs.insert(session.id) }
            if session.origin == nil {
                if !localArchivedIDs.contains(session.id) { localArchivedIDs.insert(session.id) }
                if localArchives[session.id] != session {
                    localArchives[session.id] = session
                    localArchiveRevision &+= 1
                }
            }
            if let index = activePositions.removeValue(forKey: session.id) {
                sessions.remove(at: index)
                for offset in index..<sessions.count { activePositions[sessions[offset].id] = offset }
            }
        } else {
            if archives.removeValue(forKey: session.id) != nil { archiveRevision &+= 1 }
            if archivedIDs.contains(session.id) { archivedIDs.remove(session.id) }
            if localArchivedIDs.contains(session.id) { localArchivedIDs.remove(session.id) }
            if localArchives[session.id] != nil {
                localArchives.removeValue(forKey: session.id)
                localArchiveRevision &+= 1
            }
            if let index = activePositions[session.id] {
                if sessions[index] != session { sessions[index] = session }
            } else {
                activePositions[session.id] = sessions.count
                sessions.append(session)
            }
        }
    }
}
