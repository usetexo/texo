import Foundation
import Testing

@testable import TexoCore

@Suite("把字节流切成行")
struct LineBufferTests {
    @Test("行边界和切块边界无关：一行被切成几块也要接回来")
    func reassemblesLinesAcrossChunks() {
        var buffer = LineBuffer()
        buffer.append(Data(#"{"a":1}"#.utf8))
        #expect(buffer.takeLines().isEmpty)
        #expect(buffer.pendingByteCount == 7)

        buffer.append(Data("\n{\"b\"".utf8))
        #expect(buffer.takeLines() == [#"{"a":1}"#])
        #expect(buffer.pendingByteCount == 4)

        buffer.append(Data(":2}\n\n{\"c\":3}\n{\"d\"".utf8))
        #expect(buffer.takeLines() == [#"{"b":2}"#, #"{"c":3}"#])
        #expect(buffer.pendingByteCount == 4)

        buffer.append(Data(":4}\n".utf8))
        #expect(buffer.takeLines() == [#"{"d":4}"#])
        #expect(buffer.pendingByteCount == 0)
    }

    @Test("每个字节只看一遍，不跟着块数重扫")
    func scansEachByteOnce() {
        var buffer = LineBuffer()
        for _ in 0 ..< 32 {
            buffer.append(Data(repeating: 0x41, count: 64 * 1024))
            #expect(buffer.takeLines().isEmpty)
        }
        #expect(buffer.scannedBytes == 32 * 64 * 1024)

        buffer.append(Data("\n".utf8))
        let line = buffer.takeLines()
        #expect(line.count == 1)
        #expect(line[0].count == 32 * 64 * 1024)
        #expect(buffer.pendingByteCount == 0)
        #expect(buffer.scannedBytes == 32 * 64 * 1024 + 1)
    }

    @Test("挤在一块的很多小行：一次调用全切出来，还留着的只有尾巴")
    func cutsManyLinesInOneGo() {
        var buffer = LineBuffer()
        let many = (0 ..< 500).map { #"{"i":\#($0)}"# }.joined(separator: "\n") + "\n"
        buffer.append(Data(many.utf8))
        buffer.append(Data(#"{"tail""#.utf8))
        let lines = buffer.takeLines()
        #expect(lines.count == 500)
        #expect(lines[499] == #"{"i":499}"#)
        #expect(buffer.pendingByteCount == 7)
    }
}
