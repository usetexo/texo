import Foundation

public struct AgentVisualization: Hashable, Sendable {
    public let path: String
    public let wide: Bool

    public static func parse(_ line: String) -> Self? {
        let prefix = "\u{e200}visualize\u{e202}"
        let suffix = "\u{e201}"
        guard line.hasPrefix(prefix), line.hasSuffix(suffix),
              let data = String(line.dropFirst(prefix.count).dropLast(suffix.count)).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["path"] as? String,
              path.hasPrefix("/"), !path.contains("\0"),
              ["html", "htm"].contains((path as NSString).pathExtension.lowercased())
        else { return nil }
        return Self(path: path, wide: object["mode"] as? String == "wide")
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var url: URL { URL(fileURLWithPath: path) }

    public static let byteLimit = 8 * 1024 * 1024

    public func readHTML() throws -> String {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw PreviewError.notAFile }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = Self.byteLimit
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw PreviewError.tooLarge }
        guard let html = String(data: data, encoding: .utf8) else { throw PreviewError.notUTF8 }
        return html
    }

    public static func decodeHTML(_ data: Data) throws -> String {
        guard data.count <= byteLimit else { throw PreviewError.tooLarge }
        guard let html = String(data: data, encoding: .utf8) else { throw PreviewError.notUTF8 }
        return html
    }

    public enum PreviewError: LocalizedError {
        case notAFile, tooLarge, notUTF8
        public var errorDescription: String? {
            switch self {
            case .notAFile: "预览路径不是普通文件"
            case .tooLarge: "HTML 超过 8 MB，无法内嵌预览"
            case .notUTF8: "HTML 文件不是 UTF-8 文本"
            }
        }
    }

    public static func document(html: String) -> String {
        let frame = """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' https:; style-src 'unsafe-inline' https:; img-src data: blob: https:; font-src data: https:; connect-src https:; media-src data: blob: https:; base-uri 'none'; form-action 'none'">
        <style>
        :root{color-scheme:light dark;--color-text-primary:light-dark(#222,#eee);--color-text-secondary:light-dark(#666,#aaa);--color-background-primary:light-dark(#fff,#202123);--color-background-secondary:light-dark(#f5f5f5,#292a2c);--color-border-primary:light-dark(#ddd,#444);--font-sans:-apple-system,BlinkMacSystemFont,sans-serif;--font-mono:ui-monospace,monospace}
        body{margin:0;padding:12px;box-sizing:border-box;font:14px/1.5 var(--font-sans);color:var(--color-text-primary)}
        *,*::before,*::after{box-sizing:border-box}button,input,select,textarea{font:inherit}
        .texo-visualization-variants{display:flex;flex-wrap:wrap;gap:6px;margin:0 0 12px}
        .texo-visualization-variants button{padding:6px 12px;border:1px solid var(--color-border-primary)!important;border-radius:6px;background:var(--color-background-primary)!important;color:inherit;cursor:pointer}
        .texo-visualization-variants button[aria-pressed=true]{background:var(--color-background-secondary)!important;font-weight:600;box-shadow:inset 0 -2px currentColor}
        .viz-carousel>[data-variant][hidden]{display:none!important}
        </style></head><body>\(html)
        <script>
        document.querySelectorAll('.viz-carousel').forEach(root=>{
          const panels=Array.from(root.children).filter(el=>el.hasAttribute('data-variant'));
          if(panels.length<2)return;
          const nav=document.createElement('nav');nav.className='texo-visualization-variants';
          nav.setAttribute('aria-label',root.getAttribute('aria-label')||'切换方案');
          const choices=panels.map((panel,index)=>{
            const button=document.createElement('button');button.type='button';
            button.textContent=panel.dataset.variant;button.dataset.ctxVariant=String(index);
            button.addEventListener('click',()=>select(index));nav.append(button);return button;
          });
          function select(index){
            panels.forEach((panel,i)=>{panel.hidden=i!==index;choices[i].setAttribute('aria-pressed',String(i===index));});
            root.dataset.activeVariant=panels[index].dataset.variant;
          }
          root.prepend(nav);select(0);
        });
        </script></body></html>
        """
        let escaped = frame.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <style>:root{color-scheme:light dark}html,body{margin:0;width:100%;height:100%;overflow:hidden}iframe{display:block;width:100%;height:100%;border:0}</style>
        </head><body><iframe title="交互预览" sandbox="allow-scripts" referrerpolicy="no-referrer" srcdoc="\(escaped)"></iframe></body></html>
        """
    }
}
