import Foundation

///
public enum AttachFrame {
    public static let maxPayload = 4 * 1024 * 1024
    static let headerSize = 5
}

public enum ClientFrame: Equatable, Sendable {
    case input(Data)
    /// Host validates prompt, foreground and paste mode atomically before writing.
    case pasteShellCommand(Data)
    case resize(cols: UInt16, rows: UInt16)
    case detach

    static let tagInput: UInt8 = 0x01
    static let tagResize: UInt8 = 0x02
    static let tagDetach: UInt8 = 0x03
    static let tagPasteShellCommand: UInt8 = 0x05

    public func encoded() -> Data {
        switch self {
        case let .input(bytes):
            Self.frame(tag: Self.tagInput, payload: bytes)
        case let .pasteShellCommand(bytes):
            Self.frame(tag: Self.tagPasteShellCommand, payload: bytes)
        case let .resize(cols, rows):
            Self.frame(tag: Self.tagResize, payload: Data(bigEndian: cols) + Data(bigEndian: rows))
        case .detach:
            Self.frame(tag: Self.tagDetach, payload: Data())
        }
    }

    private static func frame(tag: UInt8, payload: Data) -> Data {
        var out = Data([tag])
        out.append(Data(bigEndian: UInt32(payload.count)))
        out.append(payload)
        return out
    }
}

public enum HostFrame: Equatable, Sendable {
    case output(Data)
    case restore(Data)
    ///
    case history(Data)
    case size(cols: UInt16, rows: UInt16)
    case exited(code: Int32)
    /// Sent only in response to the explicit guarded paste request.
    case shellCommandPasted(Bool)

    static let tagOutput: UInt8 = 0x81
    static let tagRestore: UInt8 = 0x82
    static let tagSize: UInt8 = 0x83
    static let tagExited: UInt8 = 0x84
    static let tagHistory: UInt8 = 0x85
    static let tagShellCommandPasted: UInt8 = 0x86
}

public enum FrameError: Error, Equatable {
    case unknownTag(UInt8)
    case invalidBoolean(UInt8)
    case tooLarge(Int)
    case badPayload(tag: String, want: Int, got: Int)
}

///
public struct HostFrameDecoder: Sendable {
    private var pending = Data()

    public init() {}

    public mutating func feed(_ bytes: Data) throws -> [HostFrame] {
        pending.append(bytes)
        var frames: [HostFrame] = []
        while let frame = try next() {
            frames.append(frame)
        }
        return frames
    }

    private mutating func next() throws -> HostFrame? {
        guard pending.count >= AttachFrame.headerSize else { return nil }
        let header = pending.subdata(in: pending.startIndex ..< pending.startIndex + AttachFrame.headerSize)
        let tag = header[header.startIndex]
        let length = Int(UInt32(bigEndian: header.subdata(in: header.startIndex + 1 ..< header.startIndex + 5)))

        guard length <= AttachFrame.maxPayload else { throw FrameError.tooLarge(length) }
        guard pending.count >= AttachFrame.headerSize + length else { return nil }

        let start = pending.startIndex + AttachFrame.headerSize
        let payload = pending.subdata(in: start ..< start + length)
        pending = pending.subdata(in: start + length ..< pending.endIndex)

        switch tag {
        case HostFrame.tagOutput: return .output(payload)
        case HostFrame.tagRestore: return .restore(payload)
        case HostFrame.tagHistory: return .history(payload)
        case HostFrame.tagSize:
            guard payload.count == 4 else {
                throw FrameError.badPayload(tag: "Size", want: 4, got: payload.count)
            }
            return .size(
                cols: UInt16(bigEndian: payload.subdata(in: payload.startIndex ..< payload.startIndex + 2)),
                rows: UInt16(bigEndian: payload.subdata(in: payload.startIndex + 2 ..< payload.startIndex + 4))
            )
        case HostFrame.tagShellCommandPasted:
            guard payload.count == 1 else {
                throw FrameError.badPayload(tag: "ShellCommandPasted", want: 1, got: payload.count)
            }
            guard let accepted = payload.first, accepted <= 1 else {
                throw FrameError.invalidBoolean(payload.first ?? 255)
            }
            return .shellCommandPasted(accepted == 1)
        case HostFrame.tagExited:
            guard payload.count == 4 else {
                throw FrameError.badPayload(tag: "Exited", want: 4, got: payload.count)
            }
            return .exited(code: Int32(bitPattern: UInt32(bigEndian: payload)))
        default:
            throw FrameError.unknownTag(tag)
        }
    }
}


extension Data {
    init(bigEndian value: UInt16) { self.init([UInt8(value >> 8), UInt8(value & 0xFF)]) }

    init(bigEndian value: UInt32) {
        self.init([
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ])
    }
}

extension UInt16 {
    init(bigEndian data: Data) {
        let b = [UInt8](data)
        self = (UInt16(b[0]) << 8) | UInt16(b[1])
    }
}

extension UInt32 {
    init(bigEndian data: Data) {
        let b = [UInt8](data)
        self = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
    }
}
