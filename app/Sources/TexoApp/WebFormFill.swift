import TexoCore
import Foundation

///
///
///
///
///
///
enum WebFormScript {
    static let messageName = "ctxForm"
    static let world = "ctxForms"

    ///
    ///
    static let source = """
    (function () {
      if (window.__ctxForms) return;

      function post(message) {
        var serialized = JSON.stringify(message);
        try {
          if (typeof window.\(messageName) === "function") {
            window.\(messageName)(serialized);
          } else {
            window.webkit.messageHandlers.\(messageName).postMessage(serialized);
          }
        } catch (e) {}
      }

      function visible(el) {
        if (!el || el.disabled || el.readOnly) return false;
        if (el.type === "hidden") return false;
        var rect = el.getBoundingClientRect();
        if (rect.width < 2 || rect.height < 2) return false;
        var style = window.getComputedStyle(el);
        return style.visibility !== "hidden" && style.display !== "none";
      }

      function passwordField() {
        var all = document.querySelectorAll("input[type=password]");
        for (var i = 0; i < all.length; i++) {
          if (visible(all[i])) return all[i];
        }
        return null;
      }

      function isUsername(el) {
        return (el.getAttribute("autocomplete") || "").toLowerCase().split(/\\s+/)
          .indexOf("username") !== -1;
      }

      function textField(el) {
        return ["text", "email", "tel"].indexOf(el.type) !== -1;
      }

      function usernameStep() {
        var all = document.querySelectorAll("input[autocomplete]");
        var found = null;
        for (var i = 0; i < all.length; i++) {
          if (!isUsername(all[i]) || !textField(all[i]) || !visible(all[i])) continue;
          if (found) return null;
          found = all[i];
        }
        return found;
      }

      function userField(pw) {
        var scope = pw.form || document;
        var all = scope.querySelectorAll("input");
        var found = null;
        var named = null;
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (el === pw) break;
          if (isUsername(el) && (textField(el) || el.type === "hidden")) named = el;
          if (!textField(el)) continue;
          if (!visible(el)) continue;
          found = el;
        }
        return named || found;
      }

      function target() {
        var pw = passwordField();
        var user = pw ? userField(pw) : usernameStep();
        return pw || user ? { pw: pw, user: user } : null;
      }

      var rememberedUser = "";
      function account(t) { return t && t.user ? t.user.value : rememberedUser; }

      function rectOf(el) {
        if (!el) return null;
        var r = el.getBoundingClientRect();
        return { x: r.left, y: r.top, width: r.width, height: r.height };
      }

      function setValue(el, value) {
        try {
          var desc = Object.getOwnPropertyDescriptor(
            Object.getPrototypeOf(el), "value"
          );
          if (desc && desc.set) { desc.set.call(el, value); } else { el.value = value; }
        } catch (e) { el.value = value; }
        el.dispatchEvent(new Event("input", { bubbles: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
      }

      var lastScan = "";
      function scan() {
        var t = target();
        var payload = {
          op: "scan",
          present: !!t,
          hasUser: !!(t && t.user),
          user: t ? account(t) : "",
          rect: t ? rectOf(visible(t.user) ? t.user : t.pw) : null
        };
        var serialized = JSON.stringify(payload);
        if (serialized === lastScan) return;
        lastScan = serialized;
        post(payload);
      }

      var lastCapture = "";
      var watching = null;
      function capture() {
        var t = target();
        if (!t) return;
        if (t.user) rememberedUser = t.user.value;
        if (!t.pw || !t.pw.value) return;
        var user = account(t);
        var serialized = JSON.stringify({ u: user, p: t.pw.value });
        if (serialized === lastCapture) return;
        lastCapture = serialized;
        post({ op: "submit", user: user, password: t.pw.value });
        watchForSuccess();
      }

      function watchForSuccess() {
        if (watching) clearInterval(watching);
        var ticks = 0;
        watching = setInterval(function () {
          ticks++;
          if (!target()) {
            clearInterval(watching);
            watching = null;
            post({ op: "gone" });
          } else if (ticks > 20) {
            clearInterval(watching);
            watching = null;
          }
        }, 500);
      }

      document.addEventListener("submit", capture, true);
      document.addEventListener("click", function (e) {
        var el = e.target;
        for (var i = 0; i < 4 && el; i++) {
          var tag = (el.tagName || "").toLowerCase();
          var type = (el.getAttribute && (el.getAttribute("type") || "")).toLowerCase();
          if (tag === "button" || type === "submit" || el.getAttribute("role") === "button") {
            capture();
            return;
          }
          el = el.parentElement;
        }
      }, true);
      document.addEventListener("keydown", function (e) {
        if (e.key === "Enter") capture();
      }, true);
      window.addEventListener("pagehide", capture);

      document.addEventListener("focusin", function (e) {
        scheduleScan();
        var t = target();
        if (!t) return;
        if (e.target !== t.pw && e.target !== t.user) return;
        post({ op: "focus", user: visible(t.user) ? "" : account(t), rect: rectOf(e.target) });
      }, true);

      var timer = null;
      function scheduleScan() {
        if (timer !== null) return;
        timer = setTimeout(function () { timer = null; scan(); }, 200);
      }
      new MutationObserver(scheduleScan).observe(document, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ["type", "autocomplete", "readonly", "disabled", "hidden", "class", "style"]
      });
      window.addEventListener("load", scheduleScan);

      var filledUser = false;
      var filledPassword = false;
      window.__ctxForms = {
        fill: function (user, password, automatic) {
          var t = target();
          if (!t) return false;
          var current = account(t);
          if (current && current !== user && (automatic || !visible(t.user))) return false;
          var filled = false;
          if (visible(t.user) && user && (!automatic || (!filledUser && !t.user.value))) {
            setValue(t.user, user);
            if (t.user.value === user) {
              rememberedUser = user;
              filledUser = true;
              filled = true;
            }
            t = target();
          }
          if (t && t.pw && (!automatic || (!filledPassword && !t.pw.value))) {
            current = account(t);
            if (current && current !== user) return filled;
            setValue(t.pw, password);
            if (t.pw.value === password) { filledPassword = true; filled = true; }
          }
          return filled;
        },
        hasLogin: function () { return !!target(); }
      };

      scan();
    })();
    """
}

///
struct WebFormMessage: Decodable {
    var op: String
    var present: Bool?
    var hasUser: Bool?
    var user: String?
    var password: String?
    var rect: Rect?

    struct Rect: Decodable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }
}

enum WebFormFrame {
    case chromium(contextID: Int?)
}

struct WebFormOrigin {
    var scheme: String
    var host: String
    var port: Int?
    var isMainFrame: Bool

    init(scheme: String, host: String, port: Int?, isMainFrame: Bool) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.isMainFrame = isMainFrame
    }

    init?(chromiumOrigin: String, isMainFrame: Bool) {
        guard let url = URL(string: chromiumOrigin), let scheme = url.scheme, let host = url.host,
              !host.isEmpty
        else { return nil }
        self.init(scheme: scheme, host: host, port: url.port, isMainFrame: isMainFrame)
    }

    func site(profile: String?) -> WebFormSite {
        WebFormSite(profile: profile, scheme: scheme, host: host, port: port)
    }

    ///
    func canFill(mainFrame page: URL?) -> Bool {
        if isMainFrame { return true }
        guard let page, let scheme = page.scheme?.lowercased(), let host = page.host?.lowercased()
        else { return false }
        let pagePort = page.port ?? (scheme == "http" ? 80 : 443)
        let mine = port ?? (self.scheme.lowercased() == "http" ? 80 : 443)
        return scheme == self.scheme.lowercased() && host == self.host.lowercased()
            && pagePort == mine
    }
}
