import TexoCore
import Foundation

// Presentation values contain no native controls or service ownership.
struct InboxCounts: Equatable {
    var total = 0
    var high = 0
    var normal = 0
    var low = 0

    init(_ entries: [AttentionEntry] = []) {
        total = entries.count
        for entry in entries {
            switch entry.priority {
            case .high: high += 1
            case .normal: normal += 1
            case .low: low += 1
            case .none: break
            }
        }
    }
}

struct SidebarTopBarSnapshot: Equatable {
    var filter: SessionFilter
    var sort: SortMode
    var knownTags: [String]
    var tagColors: [String: SidebarLayout.TagColor] = [:]
}

struct SidebarControlsSnapshot: Equatable {
    var text: String
    var searchFocusRequests: Int
}

///
struct WorkspaceBarSnapshot: Equatable {
    struct Chip: Equatable {
        let workspace: Workspace
        let isCurrent: Bool
        let shortcut: Int?
        let sessions: Int
        let waiting: Int
        let highWaiting: Bool
        let inOtherWindow: Bool
        let renaming: Bool
    }

    var chips: [Chip]
    var currentID: String
    var renaming: String?
}

struct SidebarRowSnapshot: Equatable {
    var row: Tree.Row
    let note: String
    let showsOpenedChange: Bool
    var showsOpenedSubagent: Bool = false
    let selected: Bool
    let changeCount: Int
    let pendingCount: Int
    var unmanagedCount: Int = 0
    let expanded: Bool
    var documentCount: Int = 0
    var documentsExpanded: Bool = false
    let inRightColumn: Bool
    let session: SessionBits?
    let machineLabel: String?
    let folder: FolderBits?

    struct FolderBits: Equatable {
        static let empty = FolderBits(renaming: false, priority: .none, tags: [], status: nil)

        let renaming: Bool
        let priority: SidebarLayout.Priority
        let tags: Set<String>
        var tagColors: [String: SidebarLayout.TagColor] = [:]
        let status: SidebarLayout.Status?
        var directories = DirectoryBindingPresentation()
        var count: Int = 0
    }

    struct SessionBits: Equatable {
        static let empty = SessionBits(
            renaming: false, noting: false, note: nil, priority: .none, tags: [],
            status: nil, suspended: false, interrupted: false, wantsAttention: false,
            needsNewerCore: false, needsHooks: false, webProfileName: nil
        )

        let renaming: Bool
        let noting: Bool
        let note: SidebarLayout.Note?
        let priority: SidebarLayout.Priority
        let tags: Set<String>
        var tagColors: [String: SidebarLayout.TagColor] = [:]
        let status: SidebarLayout.Status?
        let suspended: Bool
        let interrupted: Bool
        var restarting: Bool = false
        let wantsAttention: Bool
        let needsNewerCore: Bool
        let needsHooks: Bool
        let webProfileName: String?
        var runtimeMetadata: SidebarSessionMetadata? = nil
        var runtimeProgress: String? = nil
        var linkedTask: SidebarLinkedTask? = nil
    }
}

/// Remote machine and model metadata for the sidebar and session inspector.
struct SidebarSessionMetadata: Equatable {
    let machineLabel: String?
    let model: String?

    init?(machine: String?, machineName: String?, model: String?) {
        let fullModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = fullModel.flatMap { $0.isEmpty ? nil : $0 }
        machineLabel = [machineName, machine].compactMap { $0 }.first { !$0.isEmpty }
        guard machineLabel != nil || route != nil else { return nil }
        self.model = route
    }

    static func progress(for state: SessionState) -> String? {
        switch state {
        case let .busy(what): what.map(SessionState.displayReason) ?? L10n.tr("Running")
        case let .waiting(why): why.map(SessionState.displayReason) ?? L10n.tr("Waiting for input")
        case .idle: nil
        case .scheduled: L10n.tr("Scheduled")
        case let .exited(code): code == 0 ? "Finished" : L10n.tr("Exited (%lld)", Int64(code))
        }
    }
}
