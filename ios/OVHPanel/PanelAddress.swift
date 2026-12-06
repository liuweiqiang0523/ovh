import Foundation

enum PanelAddress {
    static func parse(_ value: String) -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !text.contains("\\"),
              let parts = URLComponents(string: text),
              parts.query == nil, parts.fragment == nil,
              let url = parts.url, origin(url) != nil else { return nil }
        return url
    }

    static func sameOrigin(_ candidate: URL, as panel: URL) -> Bool {
        guard let origin = origin(candidate) else { return false }
        return origin == self.origin(panel)
    }

    static func isHTTPS(_ url: URL) -> Bool { origin(url) != nil }

    private struct Origin: Equatable {
        let host: String
        let port: Int
    }

    private static func origin(_ url: URL) -> Origin? {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil else { return nil }
        let port = url.port ?? 443
        guard (1...65535).contains(port) else { return nil }
        return Origin(host: host.lowercased(), port: port)
    }
}
