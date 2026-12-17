import Foundation
import Testing

@testable import TexoCore

@Suite("文件会话")
struct FilesTests {
    private final class Sandbox {
        let root: String

        init(_ label: String) {
            root = NSTemporaryDirectory() + "texo-files-\(label)-\(UUID().uuidString)"
            try? FileManager.default.createDirectory(
                atPath: root, withIntermediateDirectories: true
            )
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: root) }

        @discardableResult
        func file(_ name: String, _ contents: Data = Data("hi\n".utf8)) -> String {
            let path = root + "/" + name
            try? FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: path, contents: contents)
            return path
        }

        @discardableResult
        func directory(_ name: String) -> String {
            let path = root + "/" + name
            try? FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true
            )
            return path
        }
    }


    @Test("目录排在文件前面，名字里的数字按大小排")
    func directoriesFirstAndNumbersInOrder() {
        let entries = [
            FileEntry(path: "/x/v10", name: "v10", isDirectory: false),
            FileEntry(path: "/x/v2", name: "v2", isDirectory: false),
            FileEntry(path: "/x/src", name: "src", isDirectory: true),
        ]
        let names = Files.arrange(entries, showsHidden: true).map(\.name)
        #expect(names == ["src", "v2", "v10"])
    }

    @Test("隐藏文件默认不显示，打开开关才出来")
    func hiddenFilesAreOptIn() {
        let entries = [
            FileEntry(path: "/x/.env", name: ".env", isDirectory: false, isHidden: true),
            FileEntry(path: "/x/main.swift", name: "main.swift", isDirectory: false),
        ]
        #expect(Files.arrange(entries, showsHidden: false).map(\.name) == ["main.swift"])
        #expect(Files.arrange(entries, showsHidden: true).count == 2)
    }

    @Test("列目录读得出类型、大小和隐藏标记")
    func listReadsRealAttributes() throws {
        let box = Sandbox("list")
        defer { box.cleanup() }
        box.directory("src")
        box.file("notes.md", Data("12345".utf8))
        box.file(".env")

        let entries = try Files.list(box.root)
        #expect(entries.count == 3)

        let src = try #require(entries.first { $0.name == "src" })
        #expect(src.isDirectory)

        let notes = try #require(entries.first { $0.name == "notes.md" })
        #expect(!notes.isDirectory)
        #expect(notes.size == 5)

        #expect(try #require(entries.first { $0.name == ".env" }).isHidden)
    }

    @MainActor
    @Test("经过符号链接打开的目录，照样点得进去")
    func symlinkedRootsStayNavigable() async throws {
        let box = Sandbox("symlink")
        defer { box.cleanup() }
        box.directory("inner")
        let link = NSTemporaryDirectory() + "texo-files-link-\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: box.root)
        defer { try? FileManager.default.removeItem(atPath: link) }

        let browser = FileBrowser(path: link)
        await browser.refresh()
        let inner = try #require(browser.entries.first { $0.name == "inner" })
        #expect(inner.path == link + "/inner", "列出来的路径要留在你给的那条路上")

        await browser.open(inner)
        #expect(browser.canGoUp, "点得进去")
    }


    @Test("路径末尾的斜杠不影响任何比较")
    func trailingSlashesDoNotMatter() {
        #expect(Files.normalize("/tmp/") == "/tmp")
        #expect(Files.normalize("/") == "/")
        #expect(Files.parent(of: "/tmp/a/") == "/tmp")
        #expect(Files.parent(of: "/") == nil, "到根了就没有上级")
    }

    @Test("同名前缀的兄弟目录不算在里面")
    func siblingWithSharedPrefixIsNotInside() {
        #expect(!Files.isInside("/a/bcd", root: "/a/bc"))
        #expect(Files.isInside("/a/bc/d", root: "/a/bc"))
        #expect(Files.isInside("/a/bc", root: "/a/bc"), "自己就是根，也算在里面")
    }

    @Test("面包屑从会话根算起，不是从 /")
    func breadcrumbsStartAtTheSessionRoot() {
        let crumbs = Files.breadcrumbs(from: "/Users/x/proj", to: "/Users/x/proj/src/ui")
        #expect(crumbs.map(\.name) == ["proj", "src", "ui"])
        #expect(crumbs.last?.path == "/Users/x/proj/src/ui")
        #expect(Files.breadcrumbs(from: "/Users/x/proj", to: "/Users/x/proj").count == 1)
    }

    @Test("大小写成人看得懂的样子")
    func sizesAreReadable() {
        #expect(Files.humanSize(0) == "0 B")
        #expect(Files.humanSize(999) == "999 B")
        #expect(Files.humanSize(1536) == "1.5 KB")
        #expect(Files.humanSize(129 * 1024 * 1024) == "129 MB")
    }


    @Test("认内容而不是认扩展名 —— 源码的扩展名列不完")
    func textIsDetectedByContent() {
        #expect(Files.classify(name: "Makefile", size: 3, head: Data("all".utf8)) == .text("all"))
        #expect(Files.classify(name: "a.weird", size: 2, head: Data("hi".utf8)) == .text("hi"))
    }

    @Test("带 NUL 的当二进制，哪怕开头一段能解成 UTF-8")
    func binaryIsDetectedByNulBytes() {
        var data = Data("#!/bin/sh\n".utf8)
        data.append(contentsOf: [0x00, 0x01, 0x02])
        #expect(Files.classify(name: "a.out", size: 13, head: data) == .binary(size: 13))
    }

    @Test("图片按扩展名认 —— 它的字节里没有可读文本，嗅探只会判成二进制")
    func imagesAreDetectedByExtension() {
        #expect(Files.classify(name: "shot.PNG", size: 100, head: Data([0x89, 0x50])) == .image)
        #expect(Files.classify(name: "big.jpg", size: 50_000_000, head: Data()) == .image)
    }

    @Test("太大的文本说「太大」，不是说「打不开」")
    func oversizedTextSaysWhy() {
        let size = Files.previewLimit + 1
        #expect(Files.classify(name: "big.log", size: size, head: Data("x".utf8))
            == .tooLarge(size: size))
    }

    @Test("markdown 的上限单独算：大过普通文本那档仍然预览")
    func markdownHasItsOwnLimit() {
        let size = Files.previewLimit * 4
        #expect(Files.classify(name: "调查记录.md", size: size, head: Data("# 标题".utf8))
            == .text("# 标题"))
        #expect(Files.classify(name: "notes.MARKDOWN", size: size, head: Data("x".utf8))
            == .text("x"))
        let huge = Files.markdownPreviewLimit + 1
        #expect(Files.classify(name: "dump.md", size: huge, head: Data("x".utf8))
            == .tooLarge(size: huge))
    }

    @Test("空文件不当成二进制")
    func emptyFilesAreTheirOwnThing() {
        #expect(Files.classify(name: "empty", size: 0, head: Data()) == .empty)
    }


    @MainActor
    @Test("打开一个文件夹：站在它上面，看得见里面的东西")
    func browsingADirectory() async throws {
        let box = Sandbox("browse")
        defer { box.cleanup() }
        box.directory("src")
        box.file("README.md")

        let browser = FileBrowser(path: box.root)
        await browser.refresh()

        #expect(browser.entries.map(\.name) == ["src", "README.md"])
        #expect(!browser.canGoUp, "会话根就是天花板")
        #expect(browser.failure == nil)
    }

    @MainActor
    @Test("打开的是文件时，停在它所在的目录并把它选中")
    func openingAFileSelectsIt() async throws {
        let box = Sandbox("file")
        defer { box.cleanup() }
        let notes = box.file("notes.md", Data("hello".utf8))

        let browser = FileBrowser(path: notes)
        await browser.refresh()

        #expect(Files.normalize(browser.directory) == Files.normalize(box.root))
        #expect(browser.selected == notes)
        #expect(browser.preview == .text("hello"))
    }


    @Test("路径尾巴上的行号拆得下来", arguments: [
        ("/a/OverviewPage.vue:75", "/a/OverviewPage.vue", 75),
        ("/a/main.rs:12:5", "/a/main.rs", 12),
        ("/a/main.rs:12-20", "/a/main.rs", 12),
        ("/a/Makefile:3", "/a/Makefile", 3),
        ("/a/x.ts#L75", "/a/x.ts", 75),
    ])
    func splitsLineSuffix(raw: String, path: String, line: Int) {
        #expect(Files.splitLocation(raw) == FileLocation(path: path, line: line))
    }

    @Test("不是行号的冒号不拆", arguments: [
        "/a/notes.md", "/a/b:c.txt", "/a/v1:", "/a/:12", "/a/x.swift:0", "/a/issue#12.md",
    ])
    func leavesOtherColonsAlone(raw: String) {
        #expect(Files.splitLocation(raw) == FileLocation(path: raw, line: nil))
    }

    @Test("片段里的行号：#L75、#L75-L80、#L75C3")
    func fragmentLines() {
        #expect(Files.splitLocation("/a/x.ts", fragment: "L75").line == 75)
        #expect(Files.splitLocation("/a/x.ts", fragment: "L75-L80").line == 75)
        #expect(Files.splitLocation("/a/x.ts", fragment: "L75C3").line == 75)
        #expect(Files.splitLocation("/a/x.md", fragment: "install").line == nil)
    }

    @Test("原样的路径在磁盘上就用原样的；拆完找得到才拆；都找不到原样交回")
    func locateAsksTheDisk() {
        let box = Sandbox("locate")
        defer { box.cleanup() }
        let page = box.file("OverviewPage.vue")
        let odd = box.file("notes:2")

        #expect(Files.locate(path: page + ":75") == FileLocation(path: page, line: 75))
        #expect(Files.locate(path: page, fragment: "L9") == FileLocation(path: page, line: 9))
        #expect(Files.locate(path: odd) == FileLocation(path: odd, line: nil))
        let gone = box.root + "/gone.vue:75"
        #expect(Files.locate(path: gone) == FileLocation(path: gone, line: nil))
    }

    @Test("第几行的字符范围：不含换行，超出末尾给最后一行")
    func lineRangeMath() {
        let text = "one\ntwo\nthree" as NSString
        #expect(text.substring(with: lineRange(2, text)) == "two")
        #expect(text.substring(with: lineRange(3, text)) == "three")
        #expect(text.substring(with: lineRange(9, text)) == "three")
        #expect(text.substring(with: lineRange(1, "\n\nx" as NSString)) == "")
    }

    private func lineRange(_ line: Int, _ text: NSString) -> NSRange {
        var start = 0
        var current = 1
        while current < line {
            let newline = text.range(
                of: "\n", options: .literal,
                range: NSRange(location: start, length: text.length - start)
            )
            guard newline.location != NSNotFound, NSMaxRange(newline) < text.length else { break }
            start = NSMaxRange(newline)
            current += 1
        }
        var end = 0
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
        return NSRange(location: start, length: end - start)
    }

    @MainActor
    @Test("带行号打开：有滚动请求；再点同一行是新请求；换文件、回列表就清掉")
    func lineRequestLifecycle() async throws {
        let box = Sandbox("line")
        defer { box.cleanup() }
        let page = box.file("page.vue", Data("a\nb\nc\n".utf8))
        box.file("other.vue")

        let browser = FileBrowser(path: page, line: 2)
        await browser.refresh()
        let first = try #require(browser.lineRequest)
        #expect(first.line == 2)
        #expect(browser.viewing == page)

        browser.reveal(line: 2)
        #expect(browser.lineRequest?.line == 2)
        #expect(browser.lineRequest != first, "同一行再点一次也得再滚")

        browser.closeViewing()
        #expect(browser.lineRequest == nil)

        browser.reveal(line: 3)
        await browser.open(try #require(browser.entries.first { $0.name == "other.vue" }))
        #expect(browser.lineRequest == nil, "下一份文件不该也被滚到那一行")
    }

    @MainActor
    @Test("进子目录再回来，回来时光标停在刚才那个目录上")
    func goingUpKeepsYourPlace() async throws {
        let box = Sandbox("updown")
        defer { box.cleanup() }
        let src = box.directory("src")
        box.directory("docs")
        box.file("src/main.swift")

        let browser = FileBrowser(path: box.root)
        await browser.refresh()

        await browser.open(try #require(browser.entries.first { $0.name == "src" }))
        #expect(browser.entries.map(\.name) == ["main.swift"])
        #expect(browser.canGoUp)

        await browser.goUp()
        #expect(Files.normalize(browser.directory) == Files.normalize(box.root))
        #expect(browser.selected == Files.normalize(src))
    }

    @MainActor
    @Test("往上越不过会话根")
    func cannotEscapeTheSessionRoot() async throws {
        let box = Sandbox("escape")
        defer { box.cleanup() }
        let inner = box.directory("inner")

        let browser = FileBrowser(path: inner)
        await browser.refresh()

        await browser.goUp()
        #expect(Files.normalize(browser.directory) == Files.normalize(inner), "goUp 到顶就不动")

        await browser.go(to: box.root)
        #expect(Files.normalize(browser.directory) == Files.normalize(inner), "直接跳出去也不行")
    }

    @MainActor
    @Test("选中的文件被删掉之后，预览不会停在一段过期的正文上")
    func aDeletedSelectionIsDropped() async throws {
        let box = Sandbox("delete")
        defer { box.cleanup() }
        let doomed = box.file("doomed.txt", Data("bye".utf8))

        let browser = FileBrowser(path: box.root)
        await browser.refresh()
        await browser.select(try #require(browser.entries.first))
        #expect(browser.preview == .text("bye"))

        try FileManager.default.removeItem(atPath: doomed)
        await browser.refresh()

        #expect(browser.selected == nil)
        #expect(browser.preview == nil)
    }

    @MainActor
    @Test("读不了的目录说清原因，而不是显示成空的")
    func anUnreadableDirectoryExplainsItself() async throws {
        let box = Sandbox("denied")
        defer { box.cleanup() }
        let locked = box.directory("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }

        let browser = FileBrowser(path: locked)
        await browser.refresh()

        #expect(browser.failure != nil)
    }


    @MainActor
    @Test("指着一个文件的会话，一上来看的就是那份文件")
    func aFileSessionOpensOnTheFile() async throws {
        let box = Sandbox("viewing")
        defer { box.cleanup() }
        let notes = box.file("notes.md", Data("# hi".utf8))

        let browser = FileBrowser(path: notes)
        #expect(browser.viewing == notes)
        await browser.refresh()
        #expect(browser.selected == notes, "顺带把光标停在它上面")
    }

    @MainActor
    @Test("指着目录的会话从列表开始；点开一份文件才换成内容，关掉回列表")
    func openingAndClosingAFile() async throws {
        let box = Sandbox("open")
        defer { box.cleanup() }
        box.file("notes.md", Data("# hi".utf8))
        box.directory("src")

        let browser = FileBrowser(path: box.root)
        #expect(browser.viewing == nil, "目录就是目录，一上来是列表")
        await browser.refresh()

        let notes = try #require(browser.entries.first { $0.name == "notes.md" })
        await browser.select(notes)
        #expect(browser.viewing == nil)
        #expect(browser.preview == .text("# hi"), "预览照样读出来了")

        await browser.open(notes)
        #expect(browser.viewing == notes.path)

        browser.closeViewing()
        #expect(browser.viewing == nil)
        #expect(browser.selected == notes.path, "回到列表时光标留在刚才那份上")

        await browser.open(notes)
        let src = try #require(browser.entries.first { $0.name == "src" })
        await browser.open(src)
        #expect(browser.viewing == nil)
        #expect(Files.normalize(browser.directory) == Files.normalize(src.path))
    }

    @MainActor
    @Test("正在看的那份被删掉之后，画面不会停在一段不存在的正文上")
    func aDeletedFileStopsBeingViewed() async throws {
        let box = Sandbox("viewing-delete")
        defer { box.cleanup() }
        let doomed = box.file("doomed.md", Data("# bye".utf8))

        let browser = FileBrowser(path: box.root)
        await browser.refresh()
        await browser.open(try #require(browser.entries.first))
        #expect(browser.viewing == doomed)

        try FileManager.default.removeItem(atPath: doomed)
        await browser.refresh()
        #expect(browser.viewing == nil)
        #expect(browser.preview == nil)
    }


    @Test("分流：目录和文本归文件面板，图片/PDF/HTML 归浏览器，剩下的交给系统")
    func routesALocalPathToTheRightPanel() {
        #expect(Files.openTarget(name: "evidence", preview: .directory(count: 3)) == .files)
        #expect(Files.openTarget(name: "调查记录.md", preview: .text("# hi")) == .files)
        #expect(Files.openTarget(name: "main.rs", preview: .text("fn main() {}")) == .files)
        #expect(Files.openTarget(name: "empty.log", preview: .empty) == .files)

        #expect(Files.openTarget(name: "shot.png", preview: .image) == .web)
        #expect(
            Files.openTarget(name: "report.pdf", preview: .binary(size: 4096))
                == .web
        )

        #expect(
            Files.openTarget(name: "report.html", preview: .text("<h1>hi</h1>"))
                == .web
        )
        #expect(Files.openTarget(name: "chart.svg", preview: .text("<svg/>")) == .web)

        #expect(Files.openTarget(name: "bundle.zip", preview: .binary(size: 99)) == .system)
        #expect(Files.openTarget(name: "报告.docx", preview: .binary(size: 99)) == .files)
    }

    @Test("Word 使用内嵌预览，大小写和超过文本预览上限的文件都支持")
    func wordDocumentsUseNativePreview() {
        for name in ["报告.docx", "旧版.doc", "含 空格.DOCX"] {
            #expect(Files.classify(name: name, size: 9_000_000, head: Data([0x50, 0x4b, 0])) == .word)
            #expect(Files.openTarget(name: name, preview: .word) == .files)
        }
        #expect(Files.classify(name: "empty.docx", size: 0, head: Data()) == .empty)
        #expect(Files.openTarget(name: "gone.docx", preview: .unreadable("找不到")) == .web)
        #expect(Files.classify(name: "bundle.zip", size: 3, head: Data([0x50, 0x4b, 0])) == .binary(size: 3))
    }

    @Test("要系统编解码的那几种定死 WebKit —— CEF 不带 H.264/HEIC")
    func mediaNeedsWebKit() {
        #expect(Files.openTarget(name: "录屏.mp4", preview: .binary(size: 1)) == .web)
        #expect(Files.openTarget(name: "a.mov", preview: .binary(size: 1)) == .web)
        #expect(Files.openTarget(name: "手机截图.HEIC", preview: .image) == .web)
        #expect(Files.openTarget(name: "a.jpg", preview: .image) == .web)
    }

    @Test("读不了和太大的都给浏览器，不是一句「打不开」")
    func unreadableAndHugeFilesGoToTheBrowser() {
        #expect(
            Files.openTarget(name: "gone.txt", preview: .unreadable("找不到"))
                == .web
        )
        #expect(
            Files.openTarget(name: "server.log", preview: .tooLarge(size: 9_000_000))
                == .web
        )
    }

    @Test("碰磁盘那个壳：真目录、真文件、不存在的路径")
    func openTargetReadsTheRealDisk() {
        let box = Sandbox("route")
        defer { box.cleanup() }
        box.file("notes.md", Data("# hi\n".utf8))
        box.directory("src")

        #expect(Files.openTarget(path: box.root) == .files)
        #expect(Files.openTarget(path: box.root + "/src") == .files)
        #expect(Files.openTarget(path: box.root + "/notes.md") == .files)
        #expect(Files.openTarget(path: box.root + "/没有这个.txt") == .web)
    }

    @Test("同一条路径只开一个文件会话，归档的不算")
    func findsAnAlreadyOpenFileSession() {
        let open = session(kind: .file(path: "/tmp/evidence"), id: "aaaaaa")
        let gone = session(kind: .file(path: "/tmp/old"), id: "bbbbbb", archived: true)
        let shell = session(
            kind: .terminal(command: ["zsh"], cwd: "/tmp/evidence", env: [], login: false),
            id: "cccccc"
        )
        let all = [shell, gone, open]

        #expect(all.fileSession(at: "/tmp/evidence")?.id == open.id)
        #expect(all.fileSession(at: "/tmp/x/../evidence")?.id == open.id)
        #expect(all.fileSession(at: "/tmp/evidence/")?.id == open.id)
        #expect(all.fileSession(at: "/tmp/old") == nil)
        #expect(all.fileSession(at: "/tmp/nothing") == nil)
    }


    @Test("会话的目录：终端是 cwd，文件会话是它指的那个目录")
    func sessionDirectory() throws {
        let box = Sandbox("dir")
        defer { box.cleanup() }
        let notes = box.file("notes.md")

        #expect(
            session(kind: .terminal(command: [], cwd: "/tmp", env: [], login: false)).directory
                == "/tmp"
        )
        #expect(session(kind: .file(path: notes)).directory == Files.normalize(box.root))
        #expect(session(kind: .file(path: box.root)).directory == Files.normalize(box.root))
        #expect(session(kind: .web(url: "http://x", profile: nil)).directory == nil)
        #expect(session(kind: .page(page: "playlist")).directory == nil)
        #expect(
            session(kind: .agentStream(command: ["claude"], cwd: "/tmp", env: [], login: false))
                .directory == "/tmp"
        )
    }

    private func session(
        kind: SessionKind, id: String = "aaaaaa", archived: Bool = false
    ) -> Session {
        let json: [String: Any] = {
            var o: [String: Any] = [
                "id": id, "title": "t", "state": "idle", "liveness": "restorable",
                "created_at": 0, "kind": kind.tag, "archived": archived,
            ]
            switch kind {
            case let .terminal(command, cwd, _, _):
                o["command"] = command
                o["cwd"] = cwd
            case let .agentStream(command, cwd, _, _):
                o["command"] = command
                o["cwd"] = cwd
            case let .web(url, _, _): o["url"] = url
            case let .file(path): o["path"] = path
            case let .page(page): o["page"] = page
            }
            return o
        }()
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(Session.self, from: data)
    }
}
