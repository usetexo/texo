import TexoCore
import Foundation

///
///
@MainActor
final class RemoteCoreInstaller: ObservableObject {
    struct Job: Equatable {
        enum Phase: Equatable { case running, succeeded, failed }
        var id: String = UUID().uuidString.lowercased()
        var phase: Phase
        var latest: String
        var tail: [String]
    }

    @Published private(set) var jobs: [String: Job] = [:]

    typealias Runner = (URL, String, Bool, @escaping @Sendable (String)->Void, @escaping @Sendable (RemoteCoreInstall.Outcome)->Void) throws -> Void
    private let runner:Runner
    init(runner:@escaping Runner = {ctx,name,published,onLine,onExit in
        _ = try RemoteCoreInstall.run(ctx:ctx,remote:name,published:published,onLine:onLine,onExit:onExit)
    }) {self.runner=runner}

    /// A business owner may use only Main's verified explicit Core path. It
    /// never searches PATH or substitutes a sibling from another bundle.
    static func explicitBusinessCtx(_ path:String)->URL? {
        guard path.hasPrefix("/"),FileManager.default.isExecutableFile(atPath:path) else {return nil}
        return URL(fileURLWithPath:path)
    }

    private static let tailLimit = 8

    func isRunning(_ name: String) -> Bool { jobs[name]?.phase == .running }

    ///
    @discardableResult
    func install(_ name: String, ctx: URL? = nil, published: Bool = false, requiresExplicitCtx: Bool = false, requestID: String = UUID().uuidString.lowercased(), done: @escaping @MainActor (Bool) -> Void = { _ in }) -> String? {
        guard !isRunning(name) else { return nil }
        let selected=requiresExplicitCtx ? ctx.flatMap {Self.explicitBusinessCtx($0.path)}:(ctx ?? Self.bundledCtx())
        guard let ctx = selected else {
            jobs[name] = Job(id: requestID, phase: .failed, latest: requiresExplicitCtx ? L10n.tr("The Texo executable is unavailable. Reopen the client and try again."):"Can't find the texo executable (it should be next to the app)", tail: [])
            done(false)
            return requestID
        }
        jobs[name] = Job(id: requestID, phase: .running, latest: L10n.tr("Starting…"), tail: [])
        do {
            try runner(
                ctx, name, published,
                { line in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.append(line, to: name, jobID: requestID) } }
                },
                { outcome in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { if let ok = self.finish(name, outcome, jobID: requestID) { done(ok) } }
                    }
                }
            )
        } catch {
            jobs[name] = Job(id: requestID, phase: .failed, latest: L10n.tr("Could not start Texo: %@", error.localizedDescription), tail: [])
            done(false)
        }
        return requestID
    }

    private func append(_ line: String, to name: String, jobID: String) {
        guard var job = jobs[name], job.id == jobID, job.phase == .running else { return }
        job.latest = line
        job.tail.append(line)
        if job.tail.count > Self.tailLimit { job.tail.removeFirst(job.tail.count - Self.tailLimit) }
        jobs[name] = job
    }

    private func finish(_ name: String, _ outcome: RemoteCoreInstall.Outcome, jobID: String) -> Bool? {
        guard var job = jobs[name], job.id == jobID, job.phase == .running else { return nil }
        switch outcome {
        case .succeeded:
            job.phase = .succeeded
            job.latest = job.tail.last { $0.hasPrefix("✓") } ?? L10n.tr("Installed")
        case let .failed(status):
            job.phase = .failed
            if job.tail.isEmpty { job.tail = [L10n.tr("texo remote update exited with code %lld and no output", status)] }
        }
        jobs[name] = job
        return outcome == .succeeded
    }

    private static func bundledCtx() -> URL? {
        guard let ctx = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("texo"),
              FileManager.default.isExecutableFile(atPath: ctx.path)
        else { return nil }
        return ctx
    }
}
