import Foundation
import Testing

@testable import TexoCore

@Suite("统一格式 diff 的解析")
struct UnifiedDiffTests {
    private let sample = """
    diff --git a/app/x.swift b/app/x.swift
    index 4d038aa..90ab400 100644
    --- a/app/x.swift
    +++ b/app/x.swift
    @@ -10,6 +10,7 @@ func load() {
         let dir = session.directory
    -    let files = changesByDir[dir]
    +    let files = SessionChanges.visible(dir)
    +    log(files.count)
         return files
     }
    """

    @Test("行号跟着增删走：加的没有旧行号，删的没有新行号")
    func lineNumbersFollowTheSides() {
        let files = UnifiedDiff.parse(sample)
        #expect(files.count == 1)
        let hunk = files[0].hunks[0]

        let context = hunk.lines.first { $0.kind == .context }
        #expect(context?.oldNumber == 10)
        #expect(context?.newNumber == 10)

        let removed = hunk.lines.first { $0.kind == .removed }
        #expect(removed?.oldNumber == 11)
        #expect(removed?.newNumber == nil, "删掉的行在新文件里没有位置")

        let added = hunk.lines.filter { $0.kind == .added }
        #expect(added.map(\.newNumber) == [11, 12])
        #expect(added.compactMap(\.oldNumber).isEmpty)

        let tail = hunk.lines.last { $0.kind == .context }
        #expect(tail?.oldNumber == 13)
        #expect(tail?.newNumber == 14)
    }

    @Test("段头解得出范围和所在函数名")
    func hunkHeaderCarriesItsRangeAndHeading() {
        let hunk = UnifiedDiff.parse(sample)[0].hunks[0]
        #expect(hunk.oldStart == 10)
        #expect(hunk.oldCount == 6)
        #expect(hunk.newStart == 10)
        #expect(hunk.newCount == 7)
        #expect(hunk.heading == "func load() {")
    }

    @Test("加减行数按行算，不按段算")
    func countsAreByLine() {
        let file = UnifiedDiff.parse(sample)[0]
        #expect(file.added == 2)
        #expect(file.removed == 1)
        #expect(file.newPath == "app/x.swift")
    }

    @Test("`@@ -1 +1 @@` 这种省略计数的段头也认")
    func aHunkHeaderMayOmitTheCount() {
        let files = UnifiedDiff.parse("""
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1 +1 @@
        -a
        +b
        """)
        let hunk = files[0].hunks[0]
        #expect(hunk.oldCount == 1)
        #expect(hunk.newCount == 1)
        #expect(hunk.lines.count == 2)
    }

    @Test("两段之间跳过了多少行，算得出来")
    func theGapBetweenHunksIsKnown() {
        let files = UnifiedDiff.parse("""
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,2 +1,2 @@
        -a
        +A
         b
        @@ -50,2 +50,2 @@
        -c
        +C
         d
        """)
        #expect(files[0].gap(before: 1) == 47)
        #expect(files[0].gap(before: 0) == nil, "第一段前面没有「中间」")
    }

    @Test("二进制文件说得出来，而不是解成一段空的")
    func binaryFilesAreMarked() {
        let files = UnifiedDiff.parse("""
        diff --git a/logo.png b/logo.png
        index 1234567..89abcde 100644
        Binary files a/logo.png and b/logo.png differ
        """)
        #expect(files[0].isBinary)
        #expect(files[0].hunks.isEmpty)
    }

    @Test("`\\ No newline at end of file` 不当成一行内容")
    func theNoNewlineMarkerIsNotContent() {
        let files = UnifiedDiff.parse("""
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1 +1 @@
        -a
        \\ No newline at end of file
        +a
        """)
        let kinds = files[0].hunks[0].lines.map(\.kind)
        #expect(kinds == [.removed, .noNewline, .added])
        #expect(files[0].hunks[0].lines[1].oldNumber == nil)
    }

    @Test("不认识的元信息行跳过，不让整块变空白")
    func unknownMetadataDoesNotBreakTheBlock() {
        let files = UnifiedDiff.parse("""
        diff --git a/f b/f
        old mode 100644
        new mode 100755
        similarity index 95%
        index 1234567..89abcde 100755
        --- a/f
        +++ b/f
        @@ -1 +1 @@
        -a
        +b
        """)
        #expect(files[0].hunks[0].lines.count == 2)
    }

    @Test("一次解多个文件，各归各的")
    func multipleFilesStaySeparate() {
        let files = UnifiedDiff.parse("""
        diff --git a/one b/one
        --- a/one
        +++ b/one
        @@ -1 +1 @@
        -1
        +11
        diff --git a/two b/two
        --- a/two
        +++ b/two
        @@ -1 +1 @@
        -2
        +22
        """)
        #expect(files.map(\.newPath) == ["one", "two"])
        #expect(files.map(\.hunks.count) == [1, 1])
    }

    @Test("新建的文件：旧那边是 /dev/null，原样留着让上层认")
    func anAddedFileHasNoOldSide() {
        let files = UnifiedDiff.parse("""
        diff --git a/new.txt b/new.txt
        new file mode 100644
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1,2 @@
        +第一行
        +第二行
        """)
        #expect(files[0].oldPath == "/dev/null")
        #expect(files[0].added == 2)
        #expect(files[0].hunks[0].lines.map(\.newNumber) == [1, 2])
    }
}

@Suite("行内词级高亮")
struct InlineDiffTests {
    @Test("只改了中间几个字，就只标中间那几个")
    func onlyTheChangedRunIsMarked() {
        let (old, new) = InlineDiff.spans(old: "let x = 1", new: "let x = 22")
        #expect(old == [8 ..< 9])
        #expect(new == [8 ..< 10])
    }

    @Test("两行完全一样：什么都不标")
    func identicalLinesGetNothing() {
        let (old, new) = InlineDiff.spans(old: "same", new: "same")
        #expect(old.isEmpty && new.isEmpty)
    }

    @Test("整行重写：什么都不标 —— 底色已经说明问题")
    func aFullRewriteGetsNothing() {
        let (old, new) = InlineDiff.spans(old: "aaa", new: "bbb")
        #expect(old.isEmpty && new.isEmpty)
    }

    @Test("删 N 行加 N 行时按顺序两两配对")
    func equalRunsArePairedUp() {
        let lines: [UnifiedDiff.Line] = [
            .init(kind: .removed, text: "let a = 1"),
            .init(kind: .removed, text: "let b = 2"),
            .init(kind: .added, text: "let a = 7"),
            .init(kind: .added, text: "let b = 8"),
        ]
        let out = InlineDiff.annotate(lines)
        #expect(out[0].highlights == [8 ..< 9])
        #expect(out[2].highlights == [8 ..< 9])
        #expect(out[1].highlights == [8 ..< 9])
        #expect(out[3].highlights == [8 ..< 9])
    }

    @Test("只往行尾加东西：加的那行标出来，删的那行本来就没东西可标")
    func aPureAppendOnlyMarksTheNewSide() {
        let lines: [UnifiedDiff.Line] = [
            .init(kind: .removed, text: "let a = 1"),
            .init(kind: .added, text: "let a = 11"),
        ]
        let out = InlineDiff.annotate(lines)
        #expect(out[0].highlights.isEmpty)
        #expect(out[1].highlights == [9 ..< 10])
    }

    @Test("删 3 行加 1 行：一个都不标")
    func mismatchedRunsAreLeftAlone() {
        let lines: [UnifiedDiff.Line] = [
            .init(kind: .removed, text: "a"),
            .init(kind: .removed, text: "b"),
            .init(kind: .removed, text: "c"),
            .init(kind: .added, text: "abc"),
        ]
        let out = InlineDiff.annotate(lines)
        let marked = out.filter { !$0.highlights.isEmpty }
        #expect(marked.isEmpty)
    }

    @Test("中文按字符算，不按字节 —— 高亮范围不能切出半个字")
    func rangesAreInCharactersNotBytes() {
        let (old, new) = InlineDiff.spans(old: "前面中间后面", new: "前面别的后面")
        #expect(old == [2 ..< 4])
        #expect(new == [2 ..< 4])
    }
}
