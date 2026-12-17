import Foundation

///
public enum RemoteCoreInstall {
    public typealias Outcome = CtxCommand.Outcome

    @discardableResult
    public static func run(
        ctx: URL,
        remote name: String,
        published: Bool = false,
        onLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Outcome) -> Void
    ) throws -> Process {
        try CtxCommand.run(ctx: ctx, arguments: ["remote", published ? "update" : "install", name], onLine: onLine, onExit: onExit)
    }
}

///
public enum CtxCommand {
    public enum Outcome: Equatable, Sendable {
        case succeeded
        case failed(status: Int32)
    }

    static let drainGrace: TimeInterval = 0.3

    ///
    @discardableResult
    public static func run(
        ctx: URL,
        arguments: [String],
        onLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Outcome) -> Void
    ) throws -> Process {
        let process = Process()
        process.executableURL = ctx
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let lines = LineSplitter(emit: onLine)
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                lines.feed(chunk)
            }
        }
        process.terminationHandler = { finished in
            let outcome: Outcome = finished.terminationReason == .exit && finished.terminationStatus == 0
                ? .succeeded : .failed(status: finished.terminationStatus)
            DispatchQueue.global().asyncAfter(deadline: .now() + drainGrace) {
                reader.readabilityHandler = nil
                lines.finish()
                onExit(outcome)
            }
        }
        try process.run()
        return process
    }
}

///
final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var finished = false
    private let emit: @Sendable (String) -> Void

    init(emit: @escaping @Sendable (String) -> Void) {
        self.emit = emit
    }

    func feed(_ chunk: Data) {
        lock.synchronized {
            guard !finished else { return }
            pending.append(chunk)
            while let cut = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                deliver(pending[pending.startIndex..<cut])
                pending.removeSubrange(pending.startIndex...cut)
            }
        }
    }

    func finish() {
        lock.synchronized {
            guard !finished else { return }
            finished = true
            deliver(pending)
            pending.removeAll()
        }
    }

    private func deliver(_ bytes: Data) {
        let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if !line.isEmpty { emit(line) }
    }
}
