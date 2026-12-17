import Testing

@testable import TexoCore

@Suite("终端网格尺寸的真伪")
struct TerminalViewportTests {
    @Test("量过的尺寸才发给 host")
    func measuredViewportsPass() {
        //   resize dispatched cols=208 rows=61 pixels=2920x1990 cell=14x32
        #expect(isMeasuredViewport(columns: 208, rows: 61, cellWidthPixels: 14, cellHeightPixels: 32))
    }

    @Test("libghostty 建 surface 时的默认值要丢掉")
    func theBuiltInDefaultIsRejected() {
        //   resize dispatched cols=56 rows=18 pixels=784x576 cell=0x0
        //
        //
        #expect(!isMeasuredViewport(columns: 56, rows: 18, cellWidthPixels: 0, cellHeightPixels: 0))
    }

    @Test("零列零行也不能当真")
    func degenerateSizesAreRejected() {
        #expect(!isMeasuredViewport(columns: 0, rows: 0, cellWidthPixels: 14, cellHeightPixels: 32))
        #expect(!isMeasuredViewport(columns: 208, rows: 0, cellWidthPixels: 14, cellHeightPixels: 32))
        #expect(!isMeasuredViewport(columns: 0, rows: 61, cellWidthPixels: 14, cellHeightPixels: 32))
    }

    @Test("只有一半字号也算没量出来")
    func halfMeasuredIsStillUnmeasured() {
        #expect(!isMeasuredViewport(columns: 208, rows: 61, cellWidthPixels: 14, cellHeightPixels: 0))
        #expect(!isMeasuredViewport(columns: 208, rows: 61, cellWidthPixels: 0, cellHeightPixels: 32))
    }
}
