import Foundation
import Testing

@testable import TexoCore

///
@Suite("侧栏备注")
struct NoteTests {
    @Test("写得进、读得出")
    func roundTrip() {
        var layout = SidebarLayout()
        layout.setNote("等 CI 过了再跑 release.sh", for: "s1")
        #expect(layout.noteText(of: "s1") == "等 CI 过了再跑 release.sh")
        #expect(layout.note(of: "s2") == nil)
        #expect(layout.noteText(of: "s2") == "")
    }

    @Test("两头的空白掐掉")
    func trims() {
        var layout = SidebarLayout()
        layout.setNote("  先把日志关掉  ", for: "s1")
        #expect(layout.noteText(of: "s1") == "先把日志关掉")
    }

    @Test("清空就是删除，不留空记录")
    func clearing() {
        var layout = SidebarLayout()
        layout.setNote("先别动", for: "s1")
        layout.setNote("   ", for: "s1")
        #expect(layout.note(of: "s1") == nil)
        #expect(layout.notes == nil)
    }

    @Test("时间戳由存的那一刻盖，调用方给的不作数")
    func stamps() {
        var layout = SidebarLayout()
        layout.setNote("等发布", for: "s1", at: 1000)
        #expect(layout.note(of: "s1")?.at == 1000)
        layout.setNote("等发布完再说", for: "s1", at: 2000)
        #expect(layout.note(of: "s1")?.at == 2000)
    }

    @Test("一个字没改就不动时间")
    func unchangedKeepsTime() {
        var layout = SidebarLayout()
        layout.setNote("等发布", for: "s1", at: 1000)
        layout.setNote("等发布", for: "s1", at: 2000)
        #expect(layout.note(of: "s1")?.at == 1000)
    }

    @Test("会话没了，它那条备注一起清掉")
    func forgetting() {
        var layout = SidebarLayout()
        layout.setNote("回头看", for: "s1")
        layout.setNote("别忘了", for: "s2")
        layout.forget(session: "s1")
        #expect(layout.note(of: "s1") == nil)
        #expect(layout.noteText(of: "s2") == "别忘了")
    }

    @Test("旧的 layout.json 里没这一格，照样读得动")
    func decodesOldFile() throws {
        let json = #"{"folders":[],"priority":{},"placement":{},"order":{}}"#
        let layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))
        #expect(layout.notes == nil)
        #expect(layout.noteText(of: "s1") == "")
    }

    @Test("存下去再读回来，那句话和时间都在")
    func survivesCoding() throws {
        var layout = SidebarLayout()
        layout.setNote("等 CI", for: "s1", at: 1234)
        let data = try JSONEncoder().encode(layout)
        let back = try JSONDecoder().decode(SidebarLayout.self, from: data)
        #expect(back.noteText(of: "s1") == "等 CI")
        #expect(back.note(of: "s1")?.at == 1234)
    }

    @Test("不参与显示名，也不参与排序")
    func doesNotAffectIdentity() {
        var layout = SidebarLayout()
        layout.setPriority(.high, for: "s1")
        let before = layout.priorityOf("s1")
        layout.setNote("接下来把日志关掉", for: "s1")
        #expect(layout.priorityOf("s1") == before)
        #expect(layout.tags(of: "s1").isEmpty)
    }
}

@Suite("备注行的落点")
struct NoteDropSlotTests {
    private let tall = 46.0 // RowView.rowHeight 31 + noteLineHeight 15

    @Test("上半段仍然是插到前面")
    func upperHalf() {
        #expect(DropSlot.at(y: 20, height: tall, canContain: false) == .before)
        #expect(DropSlot.at(y: 20, height: 31, canContain: false) == .after)
    }

    @Test("下半段是插到后面")
    func lowerHalf() {
        #expect(DropSlot.at(y: 30, height: tall, canContain: false) == .after)
    }

    @Test("能装东西的行，中间仍然是放进去")
    func container() {
        #expect(DropSlot.at(y: 23, height: tall, canContain: true) == .into)
        #expect(DropSlot.at(y: 2, height: tall, canContain: true) == .before)
        #expect(DropSlot.at(y: 44, height: tall, canContain: true) == .after)
    }
}
