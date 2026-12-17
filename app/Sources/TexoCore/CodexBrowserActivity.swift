import Foundation

public enum CodexBrowserActivity {
    private static let prefix = "::browser-complete{".unicodeScalars

    public static func title(_ text: String) -> String? {
        guard mayBeDirective(text) else { return nil }
        return LayoutKernel.reduceOptional("agent_browser_complete_parse", ["text": text])
    }

    static func mayBeDirective(_ text: String) -> Bool {
        var scalars = text.unicodeScalars[...]
        while let first = scalars.first, first.properties.isWhitespace { scalars = scalars.dropFirst() }
        return scalars.starts(with: prefix)
    }

    public static func title(text: String, phase: String?, agent: String?) -> String? {
        guard agent == "codex", phase == nil || phase == "commentary" else { return nil }
        return title(text)
    }

    public static func title(event: [String: Any], agent: String?) -> String? {
        guard event["streaming"] as? Bool != true, let text = event["text"] as? String else { return nil }
        return title(text: text, phase: event["phase"] as? String, agent: agent)
    }
}
