import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=all       app/.build/debug/Context
/// ```
///
///
enum Probe {
    static var shotScheme: ColorScheme {
        ProcessInfo.processInfo.environment["TEXO_SHOT_THEME"] == "light" ? .light : .dark
    }

    @MainActor
    static func runIfAsked() {
        guard let mode = ProcessInfo.processInfo.environment["TEXO_PROBE"] else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApplication.shared.appearance = NSAppearance(named: shotScheme == .light ? .aqua : .darkAqua)
        if mode == "telemetry-preferences-model" { WebTelemetryPreferencesProbe.run() }
        if mode == "agentconnection" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(AgentConnectionFeedbackProbe.run() ? 0 : 1)
        }
        if mode == "task-control-native" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(AgentTaskControlProbe.run() ? 0:1)
        }
        if mode == "task-control-visual" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(TaskControlVisualProbe.run() ? 0 : 1)
        }
        if mode == "progressbar" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(ProgressBarProbe.run() ? 0 : 1)
        }
        if mode == "managementvisual" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(ManagementVisualProbe.run() ? 0 : 1)
        }
        if mode == "layout-reliability" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(LayoutReliabilityProbe.run() ? 0 : 1)
        }
        if mode == "settings-fence" { exit(SettingsFenceProbe.run() ? 0 : 1) }
        if mode == "settings-receipt" { exit(SettingsReceiptProbe.run() ? 0 : 1) }
        if mode == "archive-commands" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            exit(ArchiveCommandProbe.run() ? 0 : 1)
        }
        NSApplication.shared.setActivationPolicy(.accessory)

        if mode == "auxvisual" { exit(AuxiliaryVisualProbe.run() ? 0 : 1) }
        if mode == "schedules" { exit(ScheduledTasksProbe.run() ? 0 : 1) }
        if mode == "nativevisual" { exit(NativeVisualProbe.run() ? 0 : 1) }
        if mode == "uigallery" { exit(UIGallery.run() ? 0 : 1) }

        if mode == "scrollsettlement" { exit(TranscriptScrollProbe.settlementCheck() ? 0 : 1) }
        if mode == "scrollinteractive" { TranscriptControllerProbe.interactive(); exit(0) }
        if mode == "workspacepresentation" { exit(WorkspacePresentationProbe.run() ? 0 : 1) }
        if mode == "folderprojection" { exit(SidebarFolderProjectionProbe.run() ? 0 : 1) }
        if mode == "sidebarscrollpriority" { exit(SidebarUpdateWorkProbe.cefScrollPriority() ? 0 : 1) }
        if mode == "workspaceupdatebench" { exit(WorkspaceUpdateBenchmark.run() ? 0 : 1) }
        if mode == "syncwork" { exit(SyncWorkProbe.run() ? 0 : 1) }
        if mode == "chatmvvm" { exit(AgentMVVMProbe.run() ? 0 : 1) }
        if mode == "agentecho" { exit(AgentLocalEchoProbe.run() ? 0 : 1) }
        if mode == "agentfileactions" { exit(AgentAttachmentActionsProbe.run() ? 0 : 1) }
        if mode == "agentscreenshot" { exit(AgentScreenshotProbe.run() ? 0 : 1) }
        if mode == "agenthistory" { exit(AgentHistoryReplicaProbe.run() ? 0 : 1) }
        if mode == "transcriptupdates" { exit(TranscriptUpdateProbe.run() ? 0 : 1) }
        if mode == "nativelist" { exit(TranscriptUpdateProbe.nativeList() ? 0 : 1) }
        if mode == "nativescrollwork" { exit(TranscriptUpdateProbe.nativeScrollWork() ? 0 : 1) }
        if mode == "userbubble" { exit(TranscriptUpdateProbe.userBubble() ? 0 : 1) }
        if mode == "toolheader" { exit(TranscriptUpdateProbe.toolHeader() ? 0 : 1) }
        if mode == "nativemarkdowntable" { exit(AgentNativeTableProbe.run() ? 0 : 1) }
        if mode == "scrolljitter" { exit(TranscriptUpdateProbe.bottomMotion() ? 0 : 1) }
        if mode == "scrollwork" { exit(TranscriptUpdateProbe.heldStreamWork() ? 0 : 1) }
        if mode == "bottomarrival" { exit(TranscriptUpdateProbe.bottomArrival() ? 0 : 1) }
        if mode == "continuousfollow" { exit(TranscriptUpdateProbe.continuousFollow() ? 0 : 1) }
        if mode == "imagebottom" { exit(TranscriptUpdateProbe.imageBottom() ? 0 : 1) }
        if mode == "scrolleventcost" { exit(TranscriptControllerProbe.eventCost() ? 0 : 1) }
        if mode == "scrollresponsiveness" { exit(TranscriptUpdateProbe.responsiveness() ? 0 : 1) }
        if mode == "scrollpath" { exit(ScrollPathProbe.run() ? 0 : 1) }
        if mode == "sidebarreuse" { exit(SidebarReuseProbe.run() ? 0 : 1) }
        if mode == "sidebarupdatework" { exit(SidebarUpdateWorkProbe.run() ? 0 : 1) }
        if mode == "sidebarscrollcost" { exit(SidebarScrollCostProbe.run() ? 0 : 1) }
        if mode == "sidebarnative" { exit(SidebarNativeFunctionProbe.run() ? 0 : 1) }
        if mode == "sidebarincremental" { exit(SidebarIncrementalProbe.run() ? 0 : 1) }
        if mode == "transcriptscrollcost" { exit(TranscriptScrollCostProbe.run() ? 0 : 1) }
        if mode == "prosehitbounds" { exit(ProseHitBoundsProbe.run() ? 0 : 1) }
        if mode == "proseappend" { exit(ProseAppendProbe.run() ? 0 : 1) }
        if mode == "prosegeometry" { exit(ProseGeometryProbe.run() ? 0 : 1) }
        if mode == "feedbackwork" { exit(FeedbackWorkProbe.run() ? 0 : 1) }
        if mode == "toolpreviewwork" { exit(TranscriptUpdateProbe.toolPreviewWork() ? 0 : 1) }
        if mode == "nativeprose" { exit(TranscriptUpdateProbe.nativeProse() ? 0 : 1) }
        if mode == "snapshotwork" { exit(TranscriptSnapshotWorkProbe.run() ? 0 : 1) }
        if mode == "historyloading" { exit(TranscriptHistoryLoadProbe.run() ? 0 : 1) }
        if mode == "gitrefresh" { exit(GitRefreshProbe.run() ? 0 : 1) }
        if mode == "signalshot" { exit(StatusSignalProbe.run() ? 0 : 1) }
        if mode == "workspacework" { exit(WorkspaceWorkProbe.run() ? 0 : 1) }
        if mode == "agentlinkhttp" { exit(AgentLinkProbe.http() ? 0 : 1) }
        if mode == "webtabrouting" { exit(WebTabRoutingProbe.run() ? 0 : 1) }

        if mode == "archive-sidebar-work" { exit(ArchiveProbe.workRun() ? 0 : 1) }
        var ok = true
        if mode == "floatingbrowser" || mode == "floatingbrowser-chromium" { ok = FloatingBrowserProbe.run(chromium: mode == "floatingbrowser-chromium") && ok }
        if mode == "terminaldrawer" || mode == "floatingterminal" { ok = FloatingTerminalProbe.run() && ok }
        if mode == "web" || mode == "all" { ok = WebProbe.run() && ok }
        if mode == "agentbrowserstream" { ok = AgentBrowserProbe.stream() && ok }
        if mode == "agentbrowser" { ok = AgentBrowserProbe.run() && ok }
        if mode == "chromium" { ok = ChromiumProbe.run() && ok }
        if mode == "cef-native" { ok = NativeCEFProbe.run() && ok }
        if mode == "chromium-persist" { ok = ChromiumProbe.persist() && ok }
        if mode == "webkit-persist" { ok = WebProfileProbe.persist() && ok }
        if mode == "loadtime" { ok = LoadTimeProbe.run() && ok }
        if mode == "webpip-return" { exit(0) }
        if mode == "webengine" { ok = WebEngineProbe.run() && ok }
        if mode == "webprofile" || mode == "all" { ok = WebProfileProbe.run() && ok }
        if mode == "webauth" || mode == "all" { ok = WebAuthProbe.run() && ok }
        if mode == "webform" || mode == "all" { ok = WebFormProbe.run() && ok }
        if mode == "download" || mode == "all" { ok = WebDownloadProbe.run() && ok }
        if mode == "dlshot" { ok = WebDownloadProbe.shot() && ok }
        if mode == "sync" { ok = SyncProbe.run() && ok }
        if mode == "workspacesync" { ok = SyncProbe.workspaceRun() && ok }
        if mode == "remotelayout" { ok = RemoteProbe.run(sharedLayout: true) && ok }
        if mode == "syncfailure" { ok = SyncProbe.failureRun() && ok }
        if mode == "syncpublication" { ok = SyncProbe.localPublicationRun() && ok }
        if mode == "archive" { ok = ArchiveProbe.run() && ok }
        if mode == "synccheck" { ok = SyncProbe.check() && ok }
        if mode == "shot" { ok = SettingsProbe.shot() && ok }
        if mode == "shotside" { ok = SettingsProbe.shotSidebar() && ok }
        if mode == "settings" || mode == "all" { ok = SettingsProbe.run() && ok }
        if mode == "remotepage" { ok = SettingsReactProbe.run() && ok }
        if mode == "remoteinstall" { ok = RemoteInstallProbe.run() && ok }
        if mode == "macupdatequit" { MacUpdateProbe.runQuitChild() }
        if mode == "macupdate" { ok = MacUpdateProbe.run() && ok }
        if mode == "agenttools" { ok = AgentToolsProbe.run() && ok }
        if mode == "feedback" { ok = FeedbackProbe.run() && ok }
        if mode == "creationworkspace" { ok = SessionCreationWorkspaceProbe.run() && ok }
        if mode == "temporary" { ok = TemporaryContentProbe.run() && ok }
        if mode == "agentlaunch" { ok = AgentLaunchProbe.run() && ok }
        if mode == "restore" || mode == "all" { ok = RestoreProbe.run() && ok }
        if mode == "tabs" || mode == "all" { ok = TabSwitchProbe.run() && ok }
        if mode == "stale" || mode == "all" { ok = StaleSurfaceProbe.run() && ok }
        if mode == "scrollback" || mode == "all" { ok = ScrollbackProbe.run() && ok }
        if mode == "blank" || mode == "all" { ok = BlankPaneProbe.run() && ok }
        if mode == "history" || mode == "all" { ok = HistoryProbe.run() && ok }
        if mode == "webtabs" || mode == "all" { ok = WebTabSwitchProbe.run() && ok }
        if mode == "webcursor" || mode == "all" { ok = WebCursorProbe.run() && ok }
        if mode == "peek" || mode == "all" { ok = WebPeekProbe.run() && ok }
        if mode == "peekshot" { ok = WebPeekProbe.shot() && ok }
        if mode == "files" || mode == "all" { ok = FilesProbe.run() && ok }
        if mode == "mdbig" || mode == "all" { ok = MarkdownDocumentProbe.run() && ok }
        if mode == "favicon" || mode == "all" { ok = FaviconProbe.run() && ok }
        if mode == "broker" || mode == "all" { ok = BrokerProbe.run() && ok }
        if mode == "remote" || mode == "all" { ok = RemoteProbe.run() && ok }
        if mode == "adoptremotes" || mode == "all" { ok = RemoteProbe.adoptRun() && ok }
        if mode == "remotescope" { ok = RemoteEventScopeProbe.run() && ok }
        if mode == "layout" || mode == "all" { ok = LayoutProbe.run() && ok }
        if mode == "rightpane" || mode == "all" { ok = RightPaneProbe.run() && ok }
        if mode == "rightshot" { ok = RightPaneProbe.shot() && ok }
        if mode == "diff" || mode == "all" { ok = DiffProbe.run() && ok }
        if mode == "diff" || mode == "all" { ok = DiffProbe.endToEnd() && ok }
        if mode == "workspace" || mode == "all" { ok = WorkspaceProbe.run() && ok }
        if mode == "wsshot" { ok = WorkspaceProbe.shot() && ok }
        if mode == "multiwindow" || mode == "all" { ok = MultiWindowProbe.run() && ok }
        if mode == "drag" || mode == "all" { ok = DragProbe.run() && ok }
        if mode == "draggap" || mode == "all" { ok = DragGapProbe.run() && ok }
        if mode == "draggapreal" { ok = DragGapProbe.runReal() && ok }
        if mode == "newitem" || mode == "all" { ok = NewItemProbe.run() && ok }
        if mode == "omnibar" || mode == "all" { ok = OmnibarProbe.run() && ok }
        if mode == "ascii" || mode == "all" { ok = ASCIIKeyboardProbe.run() && ok }
        if mode == "omnishot" { ok = OmnibarProbe.shot() && ok }
        if mode == "switchlag" { ok = SwitchLagProbe.run() && ok }
        if mode == "deckalign" { ok = DeckAlignProbe.run() && ok }
        if mode == "scale" { ok = ScaleProbe.run() && ok }
        if mode == "grid" { ok = TerminalGridProbe.run() && ok }
        if mode == "imeplaceholder" || mode == "all" { ok = ChatInputIMEProbe.run() && ok }
        if mode == "bold" { ok = TerminalBoldProbe.run() && ok }
        if mode == "iconmix" { ok = IconMixProbe.run() && ok }
        if mode == "diricon" { ok = DirIconProbe.run() && ok }
        if mode == "groupmark" { ok = GroupMarkProbe.run() && ok }
        if mode == "agentprogress" { ok = AgentPaneProbe.progressCheck() && ok }
        if mode == "agenttodo" { ok = AgentTaskPlanProbe.run() && ok }
        if mode == "agentsubtasks" { ok = AgentSubtasksProbe.run() && ok }
        if mode == "backgroundtasks" { ok = AgentBackgroundTasksProbe.run() && ok }
        if mode == "agentasyncinput" { ok = AgentPaneProbe.asyncUserInputCheck() && ok }
        if mode == "agentapproval" { ok = AgentApprovalProbe.run() && ok }
        if mode == "agentmcpapproval" { ok = AgentPaneProbe.mcpApprovalCheck() && ok }
        if mode == "agentcomposer" { ok = AgentPaneProbe.composerSelectionCheck() && ok }
        if mode == "agentinspector" { ok = AgentInspectorProbe.run() && ok }
        if mode == "savedprompts" { ok = SavedPromptsProbe.run() && ok }
        if mode == "ctxagenteffort" { ok = AgentPaneProbe.reasoningEffortCheck() && ok }
        if mode == "agentshot" { ok = AgentPaneProbe.shot() && ok }
        if mode == "agenttext" { ok = AgentPaneProbe.textShot() && ok }
        if mode == "agentusage" { ok = AgentUsageProbe.run() && ok }
        if mode == "clauderedraw" { ok = AgentPaneProbe.claudeRedrawCheck() && ok }
        if mode == "claudeactivity" { ok = AgentPaneProbe.claudeActivityCheck() && ok }
        if mode == "claudeshot" { ok = AgentPaneProbe.claudeShot() && ok }
        if mode == "codexbrowser" { ok = AgentPaneProbe.codexBrowserActivityCheck() && ok }
        if mode == "opencodeshot" { ok = AgentPaneProbe.openCodeShot() && ok }
        if mode == "agentsteer" || mode == "all" { ok = AgentPaneProbe.steerCheck() && ok }
        if mode == "agenteffort" || mode == "all" { ok = AgentPaneProbe.effortCheck() && ok }
        if mode == "minimaxthinking" || mode == "all" { ok = AgentPaneProbe.minimaxThinkingCheck() && ok }
        if mode == "agentmodelmenu" || mode == "all" { ok = AgentPaneProbe.modelMenuCheck() && ok }
        if mode == "agentfiles" { ok = AgentPaneProbe.fileCheck() && ok }
        if mode == "agentimage" || mode == "all" { ok = AgentPaneProbe.imageCheck() && ok }
        if mode == "scrolltop" { ok = TranscriptScrollProbe.topCheck() && ok }
        if mode == "scrollbottom" { ok = TranscriptScrollProbe.run() && ok }
        if mode == "scrollcontroller" { ok = TranscriptControllerProbe.run() && ok }
        if mode == "manualbottom" { ok = TranscriptScrollProbe.settlingBottomCheck() && ok }
        if mode == "historyscroll" { ok = AgentPaneProbe.historyScrollCheck() && ok }
        if mode == "scrollrefresh" { ok = TranscriptRefreshProbe.run() && ok }
        if mode == "panelsync" { ok = AgentPaneProbe.syncCheck() && ok }
        if mode == "agentorder" || mode == "all" { ok = AgentPaneProbe.orderCheck() && ok }
        if mode == "panestate" || mode == "all" { ok = AgentPaneProbe.stateCheck() && ok }
        if mode == "panetail" || mode == "all" { ok = AgentPaneProbe.liveRowCheck() && ok }
        if mode == "panedeck" || mode == "all" { ok = AgentPaneProbe.deckCheck() && ok }
        if mode == "panedeckshot" { ok = AgentPaneProbe.deckShot() && ok }
        if mode == "wspanes" { ok = WorkspacePanesProbe.run() && ok }
        if mode == "panescroll" { ok = AgentPaneProbe.scrollCost() && ok }
        if mode == "panescrollreal" { ok = AgentPaneProbe.realScrollCost() && ok }
        if mode == "panelayers" { ok = AgentPaneProbe.deckLayerCost() && ok }
        if mode == "deckchurn" { ok = AgentPaneProbe.deckChurnCost() && ok }
        if mode == "composerchurn" { ok = AgentPaneProbe.composerChurnCost() && ok }
        if mode == "panestream" { ok = AgentPaneProbe.streamScrollCost() && ok }
        if mode == "textkitshot" { ok = AgentPaneProbe.textKitShot() && ok }
        if mode == "writeguard" || mode == "all" { ok = AgentPaneProbe.writeGuardCheck() && ok }
        if mode == "wipeguard" || mode == "all" { ok = AgentPaneProbe.wipeGuardCheck() && ok }
        if mode == "stablejson" || mode == "all" { ok = AgentPaneProbe.stableJSONCheck() && ok }
        if mode == "eventcoalesce" { ok = AgentPaneProbe.eventCoalesceCheck() && ok }
        if mode == "visualize" { ok = AgentVisualizationProbe.run() && ok }
        if mode == "markdownimage" { ok = AgentMarkdownImageProbe.run() && ok }
        if mode == "markdowndetails" { ok = AgentMarkdownDetailsProbe.run() && ok }
        if mode == "word" { ok = WordDocumentProbe.run() && ok }
        if mode == "agentlink" || mode == "all" { ok = AgentLinkProbe.run() && ok }
        if mode == "proseshot" { ok = AgentProseProbe.shot() && ok }
        if mode == "prose" || mode == "all" { ok = AgentProseProbe.run() && ok }
        if mode == "folderdel" || mode == "all" { ok = FolderDeleteProbe.run() && ok }
        if mode == "ctxmenu" || mode == "all" { ok = ContextMenuProbe.run() && ok }
        if mode == "grouptoggle" { ok = GroupToggleProbe.run() && ok }
        if mode == "newmenu" || mode == "all" { ok = NewMenuProbe.run() && ok }
        if mode == "sessionbar" || mode == "all" { ok = SessionTopBarProbe.run() && ok }
        if mode == "tuiview" { ok = TUIViewProbe.run() && ok }
        if mode == "remotename" || mode == "all" { ok = RemoteNameProbe.run() && ok }
        if mode == "submenubtn" || mode == "all" { ok = SubmenuButtonProbe.run() && ok }
        if mode == "suspend" || mode == "all" { ok = SuspendProbe.run() && ok }
        if mode == "suspendshot" { ok = SuspendProbe.shot() && ok }
        if mode == "realsidebar" { ok = RealSidebarProbe.run() && ok }
        if mode == "sidebarlag" { ok = SidebarLagProbe.run() && ok }
        if mode == "tagglyph" || mode == "all" { ok = TagGlyphProbe.run() && ok }
        if mode == "note" || mode == "all" { ok = NoteProbe.run() && ok }
        if mode == "appearance" || mode == "all" { ok = AppearanceProbe.run() && ok }
        if mode == "inbox" || mode == "all" { ok = AttentionInboxProbe.run() && ok }
        if mode == "attnplace" { ok = AttentionPlacementProbe.run() && ok }
        if mode == "inboxshot" { ok = AttentionInboxProbe.shot() && ok }
        if mode == "stall" { ok = StallProbe.run() && ok }
        if mode == "teardown" { ok = TeardownProbe.run() && ok }
        if mode != "web", mode != "webprofile", mode != "webauth", mode != "webform",
           mode != "download", mode != "dlshot", mode != "temporary", mode != "floatingterminal", mode != "terminaldrawer", mode != "floatingbrowser", mode != "floatingbrowser-chromium",
           mode != "sync", mode != "workspacesync", mode != "remotelayout", mode != "syncfailure", mode != "syncpublication", mode != "archive", mode != "synccheck", mode != "shot", mode != "shotside",
           mode != "settings", mode != "remoteinstall", mode != "macupdate", mode != "agenttools", mode != "agentlaunch", mode != "creationworkspace", mode != "feedback",
           mode != "restore", mode != "tabs", mode != "stale", mode != "scrollback",
           mode != "blank",
           mode != "history",
           mode != "webtabs",
           mode != "webcursor",
           mode != "peek", mode != "peekshot",
           mode != "files", mode != "mdbig",
           mode != "favicon", mode != "broker", mode != "remote", mode != "adoptremotes", mode != "remotescope",
           mode != "layout", mode != "rightpane", mode != "sidebarlag", mode != "tagglyph", mode != "rightshot", mode != "marks", mode != "iconmix", mode != "diricon", mode != "groupmark", mode != "agentshot", mode != "agentprogress", mode != "agentasyncinput", mode != "agentmcpapproval", mode != "agentapproval", mode != "agenttext", mode != "claudeshot", mode != "codexbrowser", mode != "claudeactivity", mode != "clauderedraw", mode != "opencodeshot", mode != "agentusage", mode != "agentsteer", mode != "agenteffort", mode != "ctxagenteffort", mode != "minimaxthinking", mode != "agentmodelmenu", mode != "agentimage", mode != "agentfiles", mode != "agentorder", mode != "panelsync", mode != "historyscroll", mode != "scrollrefresh", mode != "scrollbottom", mode != "scrollcontroller", mode != "manualbottom", mode != "scrolltop", mode != "panestate", mode != "panetail", mode != "panedeck", mode != "panedeckshot", mode != "panescroll", mode != "panescrollreal", mode != "panelayers", mode != "deckchurn", mode != "composerchurn", mode != "panestream", mode != "textkitshot", mode != "writeguard", mode != "wipeguard", mode != "stablejson", mode != "eventcoalesce", mode != "agentlink", mode != "visualize", mode != "markdownimage", mode != "prose", mode != "proseshot", mode != "folderdel", mode != "ctxmenu", mode != "grouptoggle", mode != "newmenu", mode != "sessionbar", mode != "tuiview", mode != "submenubtn", mode != "suspend", mode != "suspendshot", mode != "realsidebar",
           mode != "note", mode != "agenttodo", mode != "agentsubtasks", mode != "agentcomposer", mode != "agentinspector", mode != "savedprompts", mode != "backgroundtasks", mode != "markdowndetails", mode != "word",
           mode != "appearance", mode != "rich",
           mode != "inbox", mode != "inboxshot", mode != "attnplace", mode != "remotename", mode != "remotepage",
           mode != "workspace", mode != "wsshot", mode != "multiwindow", mode != "drag", mode != "draggap", mode != "draggapreal", mode != "newitem",
           mode != "omnibar", mode != "omnishot", mode != "ascii", mode != "imeplaceholder",
           mode != "stall", mode != "switchlag", mode != "wspanes", mode != "deckalign",
           mode != "teardown",
           mode != "scale", mode != "grid", mode != "bold",
           mode != "diff",
           mode != "agentbrowser", mode != "agentbrowserstream", mode != "chromium", mode != "cef-native", mode != "chromium-persist", mode != "webkit-persist", mode != "loadtime", mode != "webengine",
           mode != "all" {
            print("✗ 不认识的 TEXO_PROBE=\(mode)，"
                + "能填 web / chromium / webprofile / webauth / webform / download"
                + " / settings / restore / tabs / stale"
                + " / scrollback / blank / history / webtabs"
                + " / webcursor / peek"
                + " / files / favicon"
                + " / miniplayer / miniplayer-pip / miniplayer-playback / broker / remote / layout / rightpane / sidebarlag / tagglyph"
                + " / diff / marks / workspace / loadtime / webengine"
                + " / drag / newitem / omnibar / ascii / imeplaceholder / stall / inbox / ctxmenu / newmenu / sessionbar / tuiview / remotename / suspend"
                + " / teardown"
                + " / switchlag / scale / appearance / all")
            ok = false
        }
        exit(ok ? 0 : 1)
    }
}

///
enum SettingsProbe {
    @MainActor
    static func shotSidebar() -> Bool {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-shot-side-\(ProcessInfo.processInfo.processIdentifier)")
        setenv("TEXO_HOME", home.path, 1)
        defer { try? FileManager.default.removeItem(at: home) }


        let model = WorkspaceModel()
        if ProcessInfo.processInfo.environment["TEXO_SHOT_THEME"] != nil {
            var rows = [Session]()
            for (id, title, state, code) in [("cw0001", "批准访问项目目录", "waiting", 0),
                                              ("cf0002", "编译失败", "exited", 1),
                                              ("cr0003", "正在执行回归测试", "busy", 0),
                                              ("ci0004", "整理设计文档", "idle", 0)] {
                guard let row = ProbeSupport.fakeSession(id: id, socket: "/tmp/shot.sock", pid: 1,
                    kind: .agentStream(), title: title, state: state, code: Int32(code)) else { return false }
                rows.append(row)
            }
            var layout = SidebarLayout()
            layout.setPriority(.low, for: "cw0001")
            layout.setPriority(.high, for: "cf0002")
            layout.setPriority(.normal, for: "cr0003")
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            model.workspaces = Workspaces(list: [Workspace(id: "shot", name: "设计验收", layout: layout,
                                                           members: Set(rows.map(\.id)))])
            model.ingestForProbe(rows)
        }
        let width = Double(ProcessInfo.processInfo.environment["TEXO_SHOT_SIDEBAR_WIDTH"] ?? "") ?? 260
        let hosting = NSHostingView(rootView: SidebarView(model: model).frame(width: width))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 620)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.5))

        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-sidebar.png"
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        try? png.write(to: URL(fileURLWithPath: path))
        print("✓ 侧栏画在 \(path)")
        return true
    }

    ///
    @MainActor
    static func shot() -> Bool {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-shot-\(ProcessInfo.processInfo.processIdentifier)")
        setenv("TEXO_HOME", home.path, 1)
        defer { try? FileManager.default.removeItem(at: home) }

        let model = WorkspaceModel()
        if let seed = ProcessInfo.processInfo.environment["TEXO_SHOT_SEED"], seed.hasPrefix("arch") {
            let count = Int(seed.dropFirst(4)) ?? 0
            for index in 0..<count {
                guard var session = ProbeSupport.fakeSession(
                    id: String(format: "arch%04d", index), socket: "/tmp/probe.sock", pid: 1,
                    kind: .agentStream(),
                    title: "排查第 \(index) 号问题：归档列表打开卡顿的渲染量与归属查表",
                    createdAt: UInt64(1_790_000_000_000 - index * 86_400_000)
                ) else { print("SEED-FAIL at \(index)"); break }
                session.archived = true
                model.updateForProbe(session)
            }
            print("SEED-COUNT archivedSessions=\(model.archivedSessions.count)")
        }
        if ProcessInfo.processInfo.environment["TEXO_SHOT_PASSWORDS"] != nil {
            let vault = WebCredentialVault.shared
            vault.saveForm(
                WebCredential(user: "tester@example.com", password: "hunter2"),
                for: WebFormSite(profile: nil, scheme: "https", host: "github.com", port: nil)
            )
            vault.saveForm(
                WebCredential(user: "alice", password: "s3cret"),
                for: WebFormSite(profile: nil, scheme: "https", host: "git.example.org", port: nil)
            )
            vault.saveForm(
                WebCredential(user: "bob", password: "s3cret"),
                for: WebFormSite(profile: nil, scheme: "https", host: "git.example.org", port: nil)
            )
            vault.save(
                WebCredential(user: "admin", password: "letmein"),
                for: WebCredentialKey(
                    profile: nil, scheme: "http", host: "192.0.2.9", port: 8080, realm: "metrics"
                )
            )
            vault.blockForm(
                WebFormSite(profile: nil, scheme: "https", host: "bank.example", port: nil)
            )
        }
        if ProcessInfo.processInfo.environment["TEXO_SHOT_FORMBAR"] != nil {
            let pane = WebPane(sessionID: "shot", url: WebAddress.blank)
            let site = WebFormSite(profile: nil, scheme: "https", host: "github.com", port: nil)
            let insecure = WebFormSite(profile: nil, scheme: "http", host: "192.0.2.9", port: 8080)
            let stack = VStack(alignment: .leading, spacing: 16) {
                WebFormSaveBar(pane: pane, prompt: WebPane.FormSavePrompt(
                    site: site,
                    credential: WebCredential(user: "tester@example.com", password: "x"),
                    isUpdate: false
                ))
                WebFormSaveBar(pane: pane, prompt: WebPane.FormSavePrompt(
                    site: site,
                    credential: WebCredential(user: "tester@example.com", password: "x"),
                    isUpdate: true
                ))
                WebFormSaveBar(pane: pane, prompt: WebPane.FormSavePrompt(
                    site: insecure,
                    credential: WebCredential(user: "admin", password: "x"),
                    isUpdate: false
                ))
                WebFormPickerList(pane: pane, picker: WebPane.FormPicker(
                    site: site, anchor: .zero,
                    candidates: [
                        WebCredential(user: "alice", password: "a"),
                        WebCredential(user: "bob@example.com", password: "b"),
                    ], frame: .chromium(contextID: nil)
                ))
            }
            .padding(20)
            .background(AppTheme.canvas)
            let hosting = NSHostingView(rootView: stack.frame(width: 640))
            hosting.frame = NSRect(x: 0, y: 0, width: 640, height: hosting.fittingSize.height)
            let window = NSWindow(
                contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
            let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-formbar.png"
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("✓ 保存提示条画在 \(path)")
                }
            }
            return true
        }
        if ProcessInfo.processInfo.environment["TEXO_SHOT_CARD"] != nil {
            let card = RecoveryKey.generate()
            let sheet = NSHostingView(rootView: RecoveryCardSheet(key: card) {})
            sheet.frame = NSRect(x: 0, y: 0, width: 460, height: sheet.fittingSize.height)
            let window = NSWindow(
                contentRect: sheet.frame, styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = sheet
            window.makeKeyAndOrderFront(nil)
            sheet.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
            let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-card.png"
            if let rep = sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds) {
                sheet.cacheDisplay(in: sheet.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("✓ 恢复卡画在 \(path)")
                }
            }
            return true
        }
        let expand = ProcessInfo.processInfo.environment["TEXO_SHOT_EXPAND"] != nil
        let only = ProcessInfo.processInfo.environment["TEXO_SHOT_PAGE"].flatMap(SettingsPage.init(rawValue:))
        let base = (ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-settings.png")
            .replacingOccurrences(of: ".png", with: "")
        let height = ProcessInfo.processInfo.environment["TEXO_SHOT_HEIGHT"].flatMap(Double.init) ?? 660
        var ok = true
        for page in only.map({ [$0] }) ?? SettingsPage.allCases {
            let hosting = NSHostingView(
                rootView: SettingsView(model: model, expandSync: expand, page: page)
                    .frame(width: 900, height: height)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 900, height: height)
            let window = NSWindow(
                contentRect: hosting.frame, styleMask: [.titled],
                backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.4))

            let path = "\(base)-\(page.rawValue).png"
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                print("✗ \(page.title)：取不到位图")
                ok = false
                continue
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                print("✗ \(page.title)：编不出 PNG")
                ok = false
                continue
            }
            try? png.write(to: URL(fileURLWithPath: path))
            print("✓ \(page.title) 画在 \(path)")
            window.orderOut(nil)
        }
        return ok
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        if ProcessInfo.processInfo.environment["TEXO_PROBE"] == "settings", WebEngine.agentChromiumBundled {
            guard ProbeSupport.prepareBrowserProbeHost() else { return false }
            WebEngine.bootstrap(rootCache: home.appendingPathComponent("chromium").path)
        }
        let model = WorkspaceModel()
        check(model.settings.newTabURL == nil, "干净的 root 上没有默认页面")

        for page in SettingsPage.allCases {
            let pageWindow = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 660),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            let pageHosting = NSHostingView(rootView: SettingsView(model: model, page: page))
            pageWindow.contentView = pageHosting
            pageWindow.makeKeyAndOrderFront(nil)
            pageHosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
            check(
                pageHosting.fittingSize.height > 0 && pageHosting.fittingSize.width > 0,
                "设置「\(page.title)」页摆得出来", "fittingSize=\(pageHosting.fittingSize)"
            )
            pageWindow.orderOut(nil)
        }

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 660),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: SettingsView(model: model))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        check(
            hosting.fittingSize.height > 0 && hosting.fittingSize.width > 0,
            "设置窗摆得出来", "fittingSize=\(hosting.fittingSize)"
        )
        let root = hosting.descendants(SettingsRootView.self).first
        let openParts = root?.partCount ?? 0
        check(openParts > 0, "设置窗挂上了这一页的内容", "\(openParts) 块")

        window.isReleasedWhenClosed = false
        window.close()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        check(
            root?.visible == false && root?.partCount == 0,
            "关掉之后设置窗的内容撤下来了", "visible=\(String(describing: root?.visible)) 块=\(root?.partCount ?? -1)"
        )
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        check(
            root?.visible == true && root?.partCount == openParts,
            "重开之后设置窗画回来了", "块=\(root?.partCount ?? -1) 开着时 \(openParts)"
        )

        do {
            var asked: [String] = []
            var answer = false
            var clock = Date(timeIntervalSince1970: 1_000_000)
            let unlock = PasswordUnlock(
                authenticate: { reason, done in asked.append(reason); done(answer) },
                now: { clock }
            )
            var ran = 0
            unlock.run("显示已保存的密码") { ran += 1 }
            check(asked == ["显示已保存的密码"] && ran == 0, "没验过：先问系统，没通过就不给看", "asked=\(asked) ran=\(ran)")
            answer = true
            unlock.run("复制已保存的密码") { ran += 1 }
            check(asked.count == 2 && ran == 1, "验过了才办", "asked=\(asked.count) ran=\(ran)")
            clock += 4 * 60
            unlock.run("显示已保存的密码") { ran += 1 }
            check(asked.count == 2 && ran == 2, "5 分钟内不再问", "asked=\(asked.count) ran=\(ran)")
            clock += 2 * 60
            unlock.run("显示已保存的密码") { ran += 1 }
            check(asked.count == 3 && ran == 3, "过了 5 分钟重新问", "asked=\(asked.count) ran=\(ran)")
            var pending: (@MainActor (Bool) -> Void)?
            let slow = PasswordUnlock(authenticate: { _, done in asked.append("slow"); pending = done })
            slow.run("显示已保存的密码") { ran += 1 }
            slow.run("显示已保存的密码") { ran += 1 }
            check(asked.filter { $0 == "slow" }.count == 1, "等着验证时再点不弹第二个框")
            pending?(true)
            check(ran == 4, "验过之后只办一次", "ran=\(ran)")
        }

        model.settings.homePage = "localhost:3000"
        let file = home.appendingPathComponent("settings.json")
        check(SettingsPersistence.waitForPendingIO(timeout: 5) && FileManager.default.fileExists(atPath: file.path),
              "设置写入完成后文件存在", file.path)
        check(
            AppSettingsStore.load(from: file).homePage == "localhost:3000",
            "存的是他敲的原文，不是补全之后的地址"
        )
        check(
            model.settings.newTabURL == "http://localhost:3000",
            "用的时候才补 scheme，本机地址补 http",
            model.settings.newTabURL ?? "nil"
        )

        check(WorkspaceModel().settings.homePage == "localhost:3000", "重开之后还在")

        guard let page = WebProbe.writeProbePage() else {
            print("✗ 写不出探针页面")
            return false
        }
        model.settings.homePage = page.absoluteString
        let pane = WebPane(sessionID: "settings-probe", url: model.settings.newTabURL ?? "")
        window.contentView = pane.hostedView
        var finished = false
        pane.onLoadingChanged = { if !$0 { finished = true } }
        pane.start()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !finished {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        check(finished, "新 tab 打开了默认页面", "15 秒还没加载完")
        check(
            pane.currentURL.hasSuffix("probe.html"),
            "而且停在的确实是那一页", pane.currentURL
        )
        try? FileManager.default.removeItem(at: page.deletingLastPathComponent())

        model.settings.homePage = ""
        check(model.settings.newTabURL == nil, "清空之后又变回空白页")

        let profileHosting = NSHostingView(rootView: SettingsView(model: model, page: .profiles))
        window.contentView = profileHosting
        let profile = model.addWebProfile(name: "工作")
        profileHosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        check(
            profileHosting.fittingSize.height > 0 && profileHosting.fittingSize.width > 0,
            "有身份的设置窗也摆得出来", "fittingSize=\(profileHosting.fittingSize)"
        )
        check(
            WorkspaceModel().settings.webProfiles == [profile],
            "身份清单当场就落盘了，重开还在"
        )
        return ok
    }
}
