import Foundation

public enum WebSiteRule {
    public static func host(of url: String) -> String? {
        LayoutKernel.reduceOptional("web_site_host", ["url": url])
    }

    public static func matches(host: String?, sites: [String]) -> Bool {
        guard let host else { return false }
        return LayoutKernel.reduce("web_site_matches", ["host": host, "sites": sites])
    }

    public static func matches(url: String, sites: [String]) -> Bool {
        LayoutKernel.reduce("web_site_matches", ["url": url, "sites": sites])
    }
}
