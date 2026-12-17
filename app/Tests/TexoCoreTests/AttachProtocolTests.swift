import Foundation
import Testing

@testable import TexoCore

@Suite("attach 协议的帧编解码")
struct AttachProtocolTests {
    private func roundTrip(_ frames: [HostFrame]) throws -> [HostFrame] {
        var decoder = HostFrameDecoder()
        var stream = Data()
        for f in frames { stream.append(encode(f)) }
        return try decoder.feed(stream)
    }

    private func encode(_ frame: HostFrame) -> Data {
        let (tag, payload): (UInt8, Data) = switch frame {
        case let .output(d): (HostFrame.tagOutput, d)
        case let .restore(d): (HostFrame.tagRestore, d)
        case let .history(d): (HostFrame.tagHistory, d)
        case let .shellCommandPasted(accepted): (HostFrame.tagShellCommandPasted, Data([accepted ? 1 : 0]))
        case let .size(cols, rows): (HostFrame.tagSize, Data(bigEndian: cols) + Data(bigEndian: rows))
        case let .exited(code): (HostFrame.tagExited, Data(bigEndian: UInt32(bitPattern: code)))
        }
        var out = Data([tag])
        out.append(Data(bigEndian: UInt32(payload.count)))
        out.append(payload)
        return out
    }

    @Test("每种 host 帧都能原样解回来")
    func hostFramesRoundTrip() throws {
        let frames: [HostFrame] = [
            .output(Data("\u{1b}[2J".utf8)),
            .restore(Data("\u{1b}[H\u{1b}[2Jhello".utf8)),
            .history(Data("old line\r\n".utf8)),
            .size(cols: 200, rows: 51),
            .exited(code: 0),
            .exited(code: -1),
            .output(Data()),
            .shellCommandPasted(true),
            .shellCommandPasted(false),
        ]
        #expect(try roundTrip(frames) == frames)
    }

    @Test("截断的帧等更多字节，而不是报错")
    func partialFramesWaitForMore() throws {
        let full = encode(.output(Data("abcdef".utf8)))
        for cut in 0 ..< full.count {
            var decoder = HostFrameDecoder()
            #expect(try decoder.feed(full.subdata(in: 0 ..< cut)).isEmpty)
        }
        var decoder = HostFrameDecoder()
        #expect(try decoder.feed(full).count == 1)
    }

    @Test("一次读到多帧时逐个解出来")
    func severalFramesInOneRead() throws {
        let frames: [HostFrame] = [.size(cols: 80, rows: 24), .output(Data("hi".utf8)), .exited(code: 3)]
        #expect(try roundTrip(frames) == frames)
    }

    @Test("跨读边界拼接的帧仍然解得出")
    func framesSplitAcrossReads() throws {
        var stream = Data()
        for f in [HostFrame.output(Data("hello world".utf8)), .exited(code: 7)] {
            stream.append(encode(f))
        }
        var decoder = HostFrameDecoder()
        var got: [HostFrame] = []
        for byte in stream {
            got += try decoder.feed(Data([byte]))
        }
        #expect(got == [.output(Data("hello world".utf8)), .exited(code: 7)])
    }

    @Test("荒唐的长度在分配之前就被拒绝")
    func bogusLengthIsRefused() {
        var bytes = Data([HostFrame.tagOutput])
        bytes.append(Data(bigEndian: UInt32.max))
        var decoder = HostFrameDecoder()
        #expect(throws: FrameError.tooLarge(Int(UInt32.max))) { _ = try decoder.feed(bytes) }
    }

    @Test("不认识的 tag 和长度不对的载荷都精确报错")
    func malformedFramesAreReportedPrecisely() {
        var unknown = Data([0x7F])
        unknown.append(Data(bigEndian: UInt32(0)))
        var d1 = HostFrameDecoder()
        #expect(throws: FrameError.unknownTag(0x7F)) { _ = try d1.feed(unknown) }

        var shortSize = Data([HostFrame.tagSize])
        shortSize.append(Data(bigEndian: UInt32(2)))
        shortSize.append(Data([0, 80]))
        var d2 = HostFrameDecoder()
        #expect(throws: FrameError.badPayload(tag: "Size", want: 4, got: 2)) { _ = try d2.feed(shortSize) }
    }

    @Test func guardedPasteAckHasStrictBooleanPayload() throws {
        for accepted in [false, true] {
            let bytes = encode(.shellCommandPasted(accepted))
            for split in 0...bytes.count {
                var decoder = HostFrameDecoder()
                let first = try decoder.feed(bytes.prefix(split))
                let second = try decoder.feed(bytes.dropFirst(split))
                #expect(first + second == [.shellCommandPasted(accepted)])
            }
        }
        var malformed = HostFrameDecoder()
        #expect(throws: FrameError.invalidBoolean(2)) {
            _ = try malformed.feed(Data([0x86, 0, 0, 0, 1, 2]))
        }
        var short = HostFrameDecoder()
        #expect(throws: FrameError.badPayload(tag: "ShellCommandPasted", want: 1, got: 0)) {
            _ = try short.feed(Data([0x86, 0, 0, 0, 0]))
        }
    }

    @Test("客户端帧的编码字节和协议规定一致")
    func clientFramesEncodeExactly() {
        #expect(ClientFrame.pasteShellCommand(Data("a\nb".utf8)).encoded() == Data([0x05, 0, 0, 0, 3, 0x61, 0x0a, 0x62]))
        #expect(ClientFrame.detach.encoded() == Data([0x03, 0, 0, 0, 0]))
        #expect(ClientFrame.resize(cols: 80, rows: 24).encoded()
            == Data([0x02, 0, 0, 0, 4, 0, 80, 0, 24]))
        #expect(ClientFrame.input(Data("ab".utf8)).encoded()
            == Data([0x01, 0, 0, 0, 2, 0x61, 0x62]))
    }

    @Test("两个方向不共用 tag 编号")
    func directionsDoNotShareTags() {
        let client: Set<UInt8> = [ClientFrame.tagInput, ClientFrame.tagResize, ClientFrame.tagDetach, ClientFrame.tagPasteShellCommand]
        let host: Set<UInt8> = [
            HostFrame.tagOutput, HostFrame.tagRestore, HostFrame.tagSize, HostFrame.tagExited,
            HostFrame.tagHistory, HostFrame.tagShellCommandPasted,
        ]
        #expect(client.isDisjoint(with: host))
    }

    @Test("能解开 Rust 侧编出来的真实字节")
    func decodesGoldenBytesProducedByRust() throws {
        let url = TestSources.directory
            .appendingPathComponent("Fixtures/host-frames.bin")
        let golden = try Data(contentsOf: url)

        var decoder = HostFrameDecoder()
        let frames = try decoder.feed(golden)
        #expect(frames == [
            .size(cols: 120, rows: 40),
            .history(Data("scrolled off\r\n".utf8)),
            .restore(Data("\u{1b}[H\u{1b}[2Jrestored".utf8)),
            .output(Data("hello\r\n".utf8)),
            .exited(code: -1),
        ])
    }
}
