import Combine
import Foundation

@MainActor
final class AgentPaneGate: ObservableObject {
    private(set) var isVisible = true
    private var missed = false
    private var sink: AnyCancellable?
    private var prepare: (() -> Void)?
    private var transcriptGate: AgentPaneGate?
    private var needsPublish = false
    private var needsPrepare = false
    private var flushSynchronouslyOnRelay = false
    private let directNotifier = DirectNotifier()

    func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        directNotifier.observe(owner, handler)
    }

    func removeDirectObserver(_ owner: AnyObject) {
        directNotifier.remove(owner)
    }

    ///
    func watch(_ subject: ObservableObjectPublisher, prepare: (() -> Void)? = nil) {
        self.prepare = prepare
        sink = subject.sink { [weak self] in
            MainActor.assumeIsolated { self?.relay(publish: true) }
        }
    }

    func relayPrepareOnly() {
        relay(publish: false)
    }

    func watchTranscript(_ gate: AgentPaneGate, subject: ObservableObjectPublisher) {
        transcriptGate = gate
        gate.watch(subject)
    }

    private func flushTranscriptSynchronously(_ work: () -> Void) {
        let prev = flushSynchronouslyOnRelay
        flushSynchronouslyOnRelay = true
        defer { flushSynchronouslyOnRelay = prev }
        work()
    }

    private func relay(publish: Bool) {
        guard isVisible else {
            missed = true
            if publish { needsPublish = true }
            needsPrepare = true
            return
        }
        if flushSynchronouslyOnRelay {
            needsPrepare = false
            needsPublish = false
            prepare?()
            if publish {
                objectWillChange.send()
                directNotifier.notify()
            }
            return
        }
        if Self.noCoalesce {
            prepare?()
            if publish {
                objectWillChange.send()
                directNotifier.notify()
            }
            return
        }
        if publish { needsPublish = true }
        needsPrepare = true
        guard !coalescing else { return }
        coalescing = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.coalescing = false
            let shouldPrepare = self.needsPrepare
            let shouldPublish = self.needsPublish
            self.needsPrepare = false
            self.needsPublish = false
            if shouldPrepare {
                if let transcriptGate = self.transcriptGate {
                    transcriptGate.flushTranscriptSynchronously {
                        self.prepare?()
                    }
                } else {
                    self.prepare?()
                }
            }
            if shouldPublish {
                self.objectWillChange.send()
                self.directNotifier.notify()
            }
        }
    }

    private var coalescing = false
    private static let noCoalesce = ProcessInfo.processInfo.environment["TEXO_PANE_NOCOALESCE"] != nil

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            needsPrepare = false
            needsPublish = false
            prepare?()
        }
        transcriptGate?.setVisible(visible)
        //
        objectWillChange.send()
        directNotifier.notify()
        if visible { missed = false }
    }
}

