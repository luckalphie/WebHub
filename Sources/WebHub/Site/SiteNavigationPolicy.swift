import Foundation
import WebKit

enum SiteNavigationPolicy {
    private static let redirectParamNames: Set<String> = [
        "url", "u", "link", "target", "to", "goto", "redirect",
        "redirect_uri", "redirect_url", "next", "q", "dest", "destination"
    ]

    static func normalizedHost(_ host: String) -> String {
        var result = host.lowercased()
        while result.hasSuffix(".") { result.removeLast() }
        return result
    }

    static func isSameSite(_ host: String, homeHost: String, supportedDomains: [String]) -> Bool {
        let target = normalizedHost(host)
        let site = normalizedHost(homeHost)
        guard !target.isEmpty else { return false }
        if !site.isEmpty && target == site { return true }
        return supportedDomains.contains { rawDomain in
            let domain = normalizedHost(rawDomain)
            if domain == "*" { return true }
            return !domain.isEmpty && (target == domain || target.hasSuffix(".\(domain)"))
        }
    }

    private static func redirectTarget(of url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        for item in components.queryItems ?? [] {
            guard redirectParamNames.contains(item.name.lowercased()),
                  let raw = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  let inner = URL(string: raw),
                  let scheme = inner.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = inner.host, !host.isEmpty else { continue }
            return inner
        }
        return nil
    }

    static func unwrapRedirects(_ url: URL) -> URL {
        var current = url
        var visited: Set<String> = [url.absoluteString]
        for _ in 0..<3 {
            guard let next = redirectTarget(of: current),
                  !visited.contains(next.absoluteString) else { break }
            visited.insert(next.absoluteString)
            current = next
        }
        return current
    }

    static func externalDestination(
        for url: URL,
        homeHost: String,
        supportedDomains: [String],
        unwrapRedirects: Bool = true
    ) -> URL? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        if scheme != "http" && scheme != "https" {
            if WKWebView.handlesURLScheme(scheme) || scheme == "blob" { return nil }
            return url
        }
        let target = unwrapRedirects ? Self.unwrapRedirects(url) : url
        guard let host = target.host, !host.isEmpty else { return nil }
        return isSameSite(
            host,
            homeHost: homeHost,
            supportedDomains: supportedDomains
        ) ? nil : target
    }
}
