import AppKit
import Combine

enum TranscriptRefreshProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("scrollrefresh")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = AgentStreamModel(probeSessionID: "scrollrefresh")
        defer { model.detach() }
        model.ingestForProbe(#"{"type":"assistant_delta","seq":1,"item":"reply","text":"Original reply."}"#)
        model.park(at: 100)
        let original = model.snapshots
        var publications = 0
        var insideScrollCallback = false
        var reentrant = 0
        let subscription = model.objectWillChange.sink {
            publications += 1
            if insideScrollCallback { reentrant += 1 }
        }
        defer { subscription.cancel() }
        var ok = true
        func check(_ title: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(title)")
            ok = value && ok
        }

        for _ in 0..<100 {
            model.setScrollInteraction(active: true)
            model.setScrollInteraction(active: false)
        }
        ProbeSupport.settle(0.05)
        check("unchanged scroll/layout cycles publish nothing (\(publications))", publications == 0)

        model.setScrollInteraction(active: true)
        model.ingestForProbe(#"{"type":"assistant_delta","seq":2,"item":"reply","text":" More text."}"#)
        check("streaming keeps the visible rows during the gesture", model.snapshots == original)
        publications = 0
        insideScrollCallback = true
        model.setScrollInteraction(active: false)
        insideScrollCallback = false
        check("ending a gesture never publishes inside native layout", publications == 0 && reentrant == 0)
        ProbeSupport.settle(0.05)
        check("held messages refresh once after native layout", publications == 1 && model.snapshots != original)

        model.setScrollInteraction(active: true)
        model.ingestForProbe(#"{"type":"assistant_delta","seq":3,"item":"reply","text":" Deferred text."}"#)
        publications = 0
        model.setScrollInteraction(active: false)
        model.setScrollInteraction(active: true)
        ProbeSupport.settle(0.05)
        check("a new gesture cancels a queued refresh", publications == 0)
        model.setScrollInteraction(active: false)
        ProbeSupport.settle(0.05)
        check("the final gesture releases the held rows once", publications == 1)
        _ = model.snapshots
        publications = 0
        model.setScrollInteraction(active: true)
        model.setScrollInteraction(active: false)
        ProbeSupport.settle(0.05)
        check("quiet scrolling stays quiet after a streaming update", publications == 0)

        model.ingestForProbe(#"{"type":"reasoning_delta","seq":4,"item":"thought","text":"Reasoning."}"#)
        let folded = model.snapshots
        model.setScrollInteraction(active: true)
        model.toggleReasoning(4)
        let expanded = model.snapshots
        check("explicit expansion updates the held content immediately", expanded != folded)
        publications = 0
        model.setScrollInteraction(active: false)
        ProbeSupport.settle(0.05)
        check("a delivered expansion needs no duplicate refresh at gesture end", publications == 0 && model.snapshots == expanded)

        model.setScrollInteraction(active: true)
        model.ingestForProbe(#"{"type":"assistant_delta","seq":5,"item":"reply","text":" Late text."}"#)
        model.setScrollInteraction(active: false)
        model.detach()
        publications = 0
        ProbeSupport.settle(0.05)
        check("detaching cancels the queued refresh", publications == 0)
        return ok
    }
}
