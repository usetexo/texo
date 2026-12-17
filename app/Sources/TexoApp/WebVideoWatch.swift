import Foundation
import OSLog

///
///
///
///
///
///
///
///
///
enum WebVideoScript {
    static let messageName = "ctxVideo"
    static let world = "ctxVideo"

    ///
    ///
    ///
    ///
    static let source = script(manual: false)
    static let playerSource = script(manual: true)

    private static func script(manual: Bool) -> String { """
    (function () {
      if (window.__ctxVideo) return;
      var TOKEN = Math.random().toString(36).slice(2) + Date.now().toString(36);
      function post(message) {
        message.frame = TOKEN;
        try {
          var serialized = JSON.stringify(message);
          if (typeof window.\(messageName) === 'function') {
            window.\(messageName)(serialized);
          } else if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageName)) {
            window.webkit.messageHandlers.\(messageName).postMessage(serialized);
          }
        } catch (e) {}
      }
      var MIN_WIDTH = 200, MIN_HEIGHT = 100;
      function area(video) {
        var rect = video.getBoundingClientRect();
        \(manual ? "if (rect.width <= 0 || rect.height <= 0) return 0;" : "if (rect.width < MIN_WIDTH || rect.height < MIN_HEIGHT) return 0;")
        return rect.width * rect.height;
      }
      function eligible(video) {
        \(manual ? "" : "if (video.paused || video.ended) return false; if (video.muted || video.volume === 0) return false;")
        if (video.readyState < 2 || !video.videoWidth) return false;
        if (video.disablePictureInPicture) return false;
        return area(video) > 0;
      }
      function best() {
        var all = document.querySelectorAll('video');
        var top = null, topArea = 0;
        for (var i = 0; i < all.length; i++) {
          if (!eligible(all[i])) continue;
          var a = area(all[i]);
          if (a > topArea) { top = all[i]; topArea = a; }
        }
        return top ? { video: top, area: topArea } : null;
      }

      var last = null, timer = null;
      function report() {
        timer = null;
        var b = best();
        var state = { type: 'state', candidate: !!b, area: b ? Math.round(b.area) : 0 };
        if (last && last.candidate === state.candidate && last.area === state.area) return;
        last = state;
        post(state);
      }
      function schedule() { if (!timer) { timer = setTimeout(report, 150); } }
      var events = ['play', 'playing', 'pause', 'ended', 'emptied', 'volumechange', 'loadeddata', 'canplay'];
      for (var i = 0; i < events.length; i++) {
        document.addEventListener(events[i], function (e) {
          if (e.target && e.target.tagName === 'VIDEO') schedule();
        }, true);
      }
      window.addEventListener('pagehide', function () {
        if (timer) { clearTimeout(timer); timer = null; }
        last = { type: 'state', candidate: false, area: 0 };
        post(last);
      });
      window.addEventListener('pageshow', schedule);

      var ours = null;      // The video we put into picture-in-picture
      var exiting = false;  // We initiated the exit from picture-in-picture.
      document.addEventListener('enterpictureinpicture', function (e) {
        post({ type: 'pip', state: 'entered', byUs: e.target === ours });
      }, true);
      document.addEventListener('leavepictureinpicture', function (e) {
        var video = e.target;
        var mine = video === ours;
        ours = null;
        if (exiting) {
          exiting = false;
          post({ type: 'pip', state: 'left', byUs: true, mine: mine, playing: !video.paused && !video.ended });
          return;
        }
        setTimeout(function () {
          post({
            type: 'pip', state: 'left', byUs: false, mine: mine,
            playing: !video.paused && !video.ended,
            hidden: document.visibilityState === 'hidden'
          });
        }, 300);
      }, true);

      function failure(err) {
        return { ok: false, reason: ((err && err.name) || 'Error') + ': ' + ((err && err.message) || '') };
      }
      window.__ctxVideo = {
        enter: function () {
          var b = best();
          if (!b) return Promise.resolve({ ok: false, reason: 'no-candidate' });
          if (document.pictureInPictureElement) {
            return Promise.resolve({ ok: false, reason: 'already-in-picture-in-picture' });
          }
          ours = b.video;
          return b.video.requestPictureInPicture().then(
            function () { return { ok: true }; },
            function (err) { ours = null; return failure(err); }
          );
        },
        exit: function () {
          var current = document.pictureInPictureElement;
          if (!current) { ours = null; return Promise.resolve({ ok: true, already: true }); }
          if (current !== ours) return Promise.resolve({ ok: false, reason: 'not-ours' });
          var wasPlaying = !current.paused && !current.ended;
          exiting = true;
          return document.exitPictureInPicture().then(
            function () {
              \(manual ? "if (wasPlaying && current.paused) { return current.play().then(function () { return { ok: true }; }, failure); }" : "")
              return { ok: true };
            },
            function (err) { exiting = false; return failure(err); }
          );
        },
        state: function () {
          return {
            candidate: !!best(),
            inPictureInPicture: !!document.pictureInPictureElement,
            ours: !!ours,
            visibility: document.visibilityState
          };
        }
      };
      schedule();
    })();
    """ }
}

struct WebVideoMessage: Decodable {
    enum Kind: String, Decodable {
        case state
        case pip
    }

    let type: Kind
    var candidate: Bool?
    var area: Double?
    /// The `pip` states are `entered` and `left`.
    var state: String?
    var byUs: Bool?
    var mine: Bool?
    var playing: Bool?
    var frame: String?
}

///
@MainActor
final class WebAutoPictureInPicture {
    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "WebAutoPictureInPicture"
    )

    struct Frame {
        var candidate: Bool
        var area: Double
        var updated: Date
    }

    typealias Evaluate = (
        _ script: String, _ context: Int, _ asUserGesture: Bool,
        _ completion: @escaping @MainActor (Any?, Error?) -> Void
    ) -> Void

    var enabled = true
    private(set) var shown = true
    private(set) var frames: [Int: Frame] = [:]
    private(set) var activeContext: Int?
    private(set) var lastFailure: String?

    var evaluate: Evaluate?
    var onActiveChanged: ((Bool) -> Void)?
    var onReturnToTab: (() -> Void)?
    var onFailure: ((String) -> Void)?

    var isActive: Bool { activeContext != nil }
    var hasCandidate: Bool { frames.values.contains { $0.candidate } }
    let controls = WebPictureInPictureControls()

    private var inFlight = false
    private var attempted: Set<Int> = []
    private var dismissedThisHide = false
    private var generation = 0

    func receive(_ message: WebVideoMessage, context: Int) {
        switch message.type {
        case .state:
            frames[context] = Frame(
                candidate: message.candidate ?? false, area: message.area ?? 0, updated: Date()
            )
        case .pip:
            guard message.state == "left" else { return }
            let mine = activeContext == context && (message.mine ?? true)
            if mine {
                controls.detach()
                activeContext = nil
                onActiveChanged?(false)
            }
            guard message.byUs != true else { return }
            dismissedThisHide = true
            if mine, !shown, message.playing == true {
                onReturnToTab?()
            }
        }
    }

    func setShown(_ shown: Bool) {
        guard shown != self.shown else { return }
        self.shown = shown
        attempted = []
        dismissedThisHide = false
        reconcile()
    }

    /// WebKit asks for the hidden page before it can animate out of PiP. Waiting
    /// for leavepictureinpicture here deadlocks that return, especially paused.
    func returnToTab() {
        guard !shown, activeContext != nil else { return }
        setShown(true)
        onReturnToTab?()
    }

    func pageChanged() {
        controls.detach()
        generation += 1
        inFlight = false
        frames = [:]
        attempted = []
        dismissedThisHide = false
        if activeContext != nil {
            activeContext = nil
            onActiveChanged?(false)
        }
    }

    private func reconcile() {
        guard !inFlight else { return }
        if shown {
            if activeContext != nil { exit() }
            return
        }
        guard enabled, activeContext == nil, !dismissedThisHide else { return }
        let pick = frames
            .filter { $0.value.candidate && !attempted.contains($0.key) }
            .max { $0.value.area < $1.value.area }
        guard let pick else { return }
        enter(context: pick.key)
    }

    private func enter(context: Int) {
        guard let evaluate else { return }
        let presentation = controls.prepare()
        inFlight = true
        attempted.insert(context)
        let generation = generation
        evaluate(
            "window.__ctxVideo ? window.__ctxVideo.enter() : { ok: false, reason: 'not-installed' }",
            context, true
        ) { [weak self] result, error in
            guard let self, generation == self.generation else { return }
            inFlight = false
            let reply = result as? [String: Any]
            if reply?["ok"] as? Bool == true {
                lastFailure = nil
                activeContext = context
                controls.onReturnToTab = { [weak self] in self?.returnToTab() }
                controls.attach(after: presentation)
                onActiveChanged?(true)
            } else {
                controls.detach()
                let reason = (reply?["reason"] as? String) ?? error?.localizedDescription ?? "没有回复"
                lastFailure = reason
                Self.logger.notice("Picture-in-picture refused: \(reason, privacy: .public)")
                onFailure?(reason)
            }
            reconcile()
        }
    }

    private func exit() {
        guard let evaluate, let context = activeContext else { return }
        inFlight = true
        let generation = generation
        evaluate(
            "window.__ctxVideo ? window.__ctxVideo.exit() : { ok: false, reason: 'not-installed' }",
            context, false
        ) { [weak self] result, _ in
            guard let self, generation == self.generation else { return }
            inFlight = false
            if activeContext == context {
                controls.detach()
                activeContext = nil
                onActiveChanged?(false)
            }
            if let reply = result as? [String: Any], reply["ok"] as? Bool != true {
                Self.logger.notice(
                    "Leaving picture-in-picture failed: \(reply["reason"] as? String ?? "?", privacy: .public)"
                )
            }
            reconcile()
        }
    }
}
