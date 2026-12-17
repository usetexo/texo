import Darwin
import Foundation

/// Watches directory entries, not a replaceable status-file inode. Heartbeats
/// refresh expiry without publishing unchanged presentation to the UI.
public final class NetworkStatusMonitor: @unchecked Sendable {
    private let root: URL
    private let now: @Sendable () -> Date
    private let changed: @Sendable (NetworkConfiguration.Status) -> Void
    private let queue = DispatchQueue(label: "ctx.network-status", qos: .utility, autoreleaseFrequency: .workItem)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var expiry: DispatchSourceTimer?
    private var pending: DispatchWorkItem?
    private var running = false
    private var last: NetworkConfiguration.Status?
    private var stamps: [Stamp]?
    private struct Stamp: Equatable {
        var inode: UInt64
        var size: UInt64
        var modified: Date?
    }
    public init(root: URL = URL(fileURLWithPath: Paths.root()),
                now: @escaping @Sendable () -> Date = { Date() },
                changed: @escaping @Sendable (NetworkConfiguration.Status) -> Void) {
        self.root = root; self.now = now; self.changed = changed
        queue.setSpecific(key: queueKey, value: true)
    }
    public func start() { queue.async { [weak self] in
        guard let self, !self.running else { return }
        self.running = true; self.check(force: true)
    } }
    public func refresh() { queue.async { [weak self] in self?.check(force: true) } }
    public func stop() {
        let close = {
            self.running = false
            self.pending?.cancel(); self.pending = nil
            self.expiry?.cancel(); self.expiry = nil
            for source in self.sources.values { source.cancel() }
            self.sources.removeAll(); self.stamps = nil; self.last = nil
        }
        if DispatchQueue.getSpecific(key: queueKey) == true { close() }
        else { queue.sync(execute: close) }
    }
    deinit { stop() }

    private func event() {
        guard running, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pending = nil; self?.check(force: false)
        }
        pending = work
        queue.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
    }
    private func watchDirectories() -> Bool {
        let paths = [root.path, root.appendingPathComponent("network").path]
        // A missing root may be created later; observe its nearest existing parent.
        var ancestor = root
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            ancestor.deleteLastPathComponent()
        }
        let wanted = Set(paths.filter { FileManager.default.fileExists(atPath: $0) } + [ancestor.path])
        for path in Array(sources.keys) where !wanted.contains(path) {
            sources.removeValue(forKey: path)?.cancel()
        }
        var ready = true
        for path in wanted where sources[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { ready = false; continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .revoke], queue: queue)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                if !source.data.intersection([.delete, .rename, .revoke]).isEmpty {
                    self.sources.removeValue(forKey: path)?.cancel()
                }
                self.event()
            }
            source.setCancelHandler { Darwin.close(fd) }
            sources[path] = source; source.resume()
        }
        return ready
    }
    private func fileStamps() -> [Stamp] {
        ["network.json", "network/status.json"].map { name in
            let attrs = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            return Stamp(inode: (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                size: (attrs?[.size] as? NSNumber)?.uint64Value ?? 0, modified: attrs?[.modificationDate] as? Date)
        }
    }
    private func check(force: Bool) {
        guard running else { return }
        let watched = watchDirectories()
        let currentStamps = fileStamps()
        if force || stamps != currentStamps {
            stamps = currentStamps
            let value = NetworkConfiguration.status(root: root.path, now: now())
            let previous = last
            last = value
            if previous.map({ value.samePresentation(as: $0) }) != true { changed(value) }
        }
        expiry?.cancel(); expiry = nil
        let remaining = last.flatMap { value -> TimeInterval? in
            guard value.updated_at > 0 else { return nil }
            return max(0.01, Double(value.updated_at) + 45 - now().timeIntervalSince1970)
        }
        // No periodic wake for signed-out/stable expired state. Failed watcher
        // setup keeps a bounded polling fallback and retries registration.
        guard let delay = remaining ?? (watched ? nil : 30) else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.check(force: true) }
        expiry = timer; timer.resume()
    }
}

extension NetworkConfiguration.Status {
    public func samePresentation(as other: Self) -> Bool {
        phase == other.phase && message == other.message && addresses == other.addresses &&
        device == other.device && generation == other.generation
    }
}
