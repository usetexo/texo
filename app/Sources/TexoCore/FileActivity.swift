import CoreServices
import Darwin
import Foundation

/// Shared native notifications with bounded reconciliation. Owns no application
/// data: consumers reread their authoritative files after an invalidation.
public final class FileActivity: @unchecked Sendable {
    public static let shared = FileActivity()
    private let queue = DispatchQueue(label: "ctx.file-activity", qos: .utility, autoreleaseFrequency: .workItem)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let fallbackInterval: TimeInterval
    private let latency: TimeInterval
    private struct Listener {
        var files: Set<String>
        var trees: Set<String>
        var directories: Set<String>
        var interval: TimeInterval
        var last = -TimeInterval.infinity
        var continuation: AsyncStream<Void>.Continuation
        func includes(_ path: String) -> Bool {
            files.contains(path) || trees.contains(path) || directories.contains(path)
                || directories.contains((path as NSString).deletingLastPathComponent)
                || trees.contains { path.hasPrefix($0 + "/") }
                || files.union(trees).union(directories).contains { $0.hasPrefix(path + "/") }
        }
    }
    private var listeners: [UUID: Listener] = [:]
    private var stream: FSEventStreamRef?
    private var roots = Set<String>()
    private var fallback: DispatchSourceTimer?
    private var pending: DispatchWorkItem?
    private var flushDeadline: TimeInterval?
    private var configuration: DispatchWorkItem?
    private var dirty = Set<UUID>()

    public init(fallbackInterval: TimeInterval = 30, latency: TimeInterval = 0.1) {
        self.fallbackInterval = fallbackInterval; self.latency = latency
        queue.setSpecific(key: queueKey, value: true)
    }
    deinit {
        let close = {
            self.pending?.cancel(); self.configuration?.cancel(); self.fallback?.cancel()
            self.closeStream()
        }
        if DispatchQueue.getSpecific(key: queueKey) == true { close() }
        else { queue.sync(execute: close) }
    }

    /// Files include append/replace/delete; trees include descendants, while
    /// directories include only direct entries. Cancellation releases the subscription.
    public func changes(files: [URL] = [], trees: [URL] = [], directories: [URL] = [], minimumInterval: TimeInterval = 0.1) -> AsyncStream<Void> {
        let id = UUID()
        func normalized(_ urls: [URL]) -> Set<String> {
            Set(urls.map { url in
                // Foundation abbreviates /private/var to /var; FSEvents reports
                // the physical path. Resolve the existing ancestor with realpath
                // so missing files and trees also match their eventual events.
                var ancestor = url.standardizedFileURL
                var suffix: [String] = []
                while true {
                    if let pointer = realpath(ancestor.path, nil) {
                        defer { free(pointer) }
                        return suffix.reversed().reduce(String(cString: pointer)) { base, component in
                            base + (base == "/" ? "" : "/") + component
                        }
                    }
                    guard ancestor.path != "/" else { return url.standardizedFileURL.path }
                    suffix.append(ancestor.lastPathComponent); ancestor.deleteLastPathComponent()
                }
            })
        }
        let filePaths = normalized(files), treePaths = normalized(trees), directoryPaths = normalized(directories)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.queue.async { [weak self] in self?.remove(id) }
            }
            queue.sync {
                listeners[id] = Listener(files: filePaths, trees: treePaths, directories: directoryPaths,
                    interval: max(0, minimumInterval), continuation: continuation)
                listeners[id]?.continuation.yield(()); listeners[id]?.last = ProcessInfo.processInfo.systemUptime
                scheduleConfiguration()
                if fallback == nil {
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.schedule(deadline: .now() + fallbackInterval, repeating: fallbackInterval,
                        leeway: .milliseconds(100))
                    timer.setEventHandler { [weak self] in
                        guard let self else { return }
                        self.configure(); self.dirty.formUnion(self.listeners.keys); self.scheduleFlush()
                    }
                    fallback = timer; timer.resume()
                }
            }
        }
    }
    private func remove(_ id: UUID) {
        listeners.removeValue(forKey: id); dirty.remove(id)
        if listeners.isEmpty {
            pending?.cancel(); pending = nil; flushDeadline = nil; configuration?.cancel(); configuration = nil
            fallback?.cancel(); fallback = nil; closeStream()
        } else { scheduleConfiguration() }
    }
    private func closeStream() {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
        stream = nil; roots = []
    }
    private func scheduleConfiguration() {
        guard configuration == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }; self.configuration = nil; self.configure()
        }
        configuration = work; queue.asyncAfter(deadline: .now() + latency, execute: work)
    }
    private func configure() {
        guard !listeners.isEmpty else { return }
        var wanted = Set<String>()
        for listener in listeners.values {
            for path in listener.files.union(listener.trees).union(listener.directories) {
                var parent = URL(fileURLWithPath: path).deletingLastPathComponent()
                while !FileManager.default.fileExists(atPath: parent.path), parent.path != "/" { parent.deleteLastPathComponent() }
                wanted.insert(parent.path)
            }
        }
        wanted = Set(wanted.filter { path in !wanted.contains { path.hasPrefix($0 + "/") } })
        guard roots != wanted || stream == nil else { return }
        closeStream()
        guard !wanted.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let owner = Unmanaged<FileActivity>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self) as! [String]
            let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
            for index in 0..<count {
                if flags[index] & lost != 0 {
                    owner.roots = []
                    owner.dirty.formUnion(owner.listeners.keys); owner.scheduleConfiguration()
                } else {
                    for (id, listener) in owner.listeners where listener.includes(paths[index]) { owner.dirty.insert(id) }
                }
            }
            owner.scheduleFlush()
        }, &context, Array(wanted) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created); return
        }
        stream = created; roots = wanted
        // Close the registration gap (including a change before subscription).
        dirty.formUnion(listeners.keys); scheduleFlush()
    }
    private func scheduleFlush() {
        guard !dirty.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = dirty.compactMap { listeners[$0].map { max(latency, $0.last + $0.interval - now) } }.min() ?? latency
        if let flushDeadline, pending != nil, flushDeadline <= now + delay { return }
        pending?.cancel(); flushDeadline = now + delay
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pending = work; queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func flush() {
        pending = nil; flushDeadline = nil
        let now = ProcessInfo.processInfo.systemUptime
        for id in Array(dirty) {
            guard var listener = listeners[id] else { dirty.remove(id); continue }
            guard now - listener.last >= listener.interval else { continue }
            listener.continuation.yield(()); listener.last = now; listeners[id] = listener; dirty.remove(id)
        }
        scheduleFlush()
    }
    // Diagnostic only, used to verify cancellation and shared ownership.
    var subscriptionCount: Int { queue.sync { listeners.count } }
    var isSettled: Bool { queue.sync { stream != nil && configuration == nil && pending == nil && dirty.isEmpty } }
}
