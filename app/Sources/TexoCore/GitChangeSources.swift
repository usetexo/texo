import Foundation

/// Derived path inputs for one session. Repository ownership and status stay
/// authoritative at the caller and are resolved again for every refresh.
public struct GitChangeSources: Sendable {
    public let directories: Set<String>
    private let touchedByDirectory: [String: [String]]

    public init(directory: String?, touched: [String]) {
        var grouped: [String: [String]] = [:]
        for path in touched {
            grouped[(path as NSString).deletingLastPathComponent, default: []].append(path)
        }
        var directories = Set(grouped.keys)
        if let directory { directories.insert(directory) }
        self.directories = directories
        touchedByDirectory = grouped
    }

    /// One unexplained path is enough to require a repository's commit history.
    /// Resolve ownership once per directory and use indexed status membership;
    /// don't repeatedly scan the full status array for every touched file.
    public func unresolvedRepositories(
        repositoryForDirectory: (String) -> String?,
        changedPaths: (String) -> Set<String>
    ) -> Set<String> {
        var result: Set<String> = []
        for (directory, paths) in touchedByDirectory {
            guard let repo = repositoryForDirectory(directory), !repo.isEmpty,
                  !result.contains(repo) else { continue }
            let prefix = repo + "/"
            let changed = changedPaths(repo)
            if paths.contains(where: { path in
                path.hasPrefix(prefix) && !changed.contains(String(path.dropFirst(prefix.count)))
            }) {
                result.insert(repo)
            }
        }
        return result
    }
}
