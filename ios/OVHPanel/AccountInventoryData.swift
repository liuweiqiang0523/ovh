import Darwin
import Foundation

// Read-only account administration inventory.
//
// Contracts (source-audited against web/src/hooks/use-accounts.ts and
// server/internal/handlers/accounts.go + proxy.go):
//
//   GET /api/accounts              -> {"accounts":[OVHAccount...],"total":N}
//   GET /api/accounts/proxy-status -> {"success":true,"accounts":[...],"profiles":[...]}
//
// The panel masks AppKey/AppSecret/ConsumerKey and scrubs the proxy password
// before responding. This model does not retain even those masked strings: it
// reduces them to presence flags while decoding, so no credential text can be
// rendered, copied or included in a diagnostic description.
//
// There is no persisted verification state on either endpoint. The web only
// shows the transient result of its per-account verification action, which is
// outside this read-only slice. The inventory therefore reports "not recorded"
// and never invents a verification result.

enum AccountCredentialState: Equatable {
    case reportedPresent
    case reportedEmpty
    case unknown
}

struct ProxySummary: Equatable {
    let scheme: String
    let host: String
    let port: Int

    var display: String {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(hostPart):\(port)"
    }
}

enum AccountEgressMode: Equatable {
    case noReadableProxy
    case proxy(ProxySummary)
    /// A nonempty proxy value was reported but cannot be parsed safely.
    /// The raw value is never retained or shown.
    case unreadableProxy
}

// Match the built-ins in server/internal/netfp/netfp.go, not arbitrary wire strings.
enum AccountFingerprintID: String, Equatable {
    case `default`
    case chrome = "chrome-like"
    case firefox = "firefox-like"
    case legacy = "legacy-http1"
}

enum InventoryTimestamp {
    // The creation field is normally types.NowISO (panel wall time, no
    // zone). Preserve its components without assuming the phone's time zone.
    enum Creation: Equatable {
        case panelLocal(Date)
        case instant(Date)

        var label: String {
            switch self {
            case .panelLocal(let date): return String(date.ISO8601Format().dropLast()) + "（面板本地时间）"
            case .instant(let date): return date.ISO8601Format()
            }
        }
    }

    static func creation(_ value: String?) -> Creation? {
        if let date = parse(value) { return .instant(date) }
        guard let value, let date = parse(value + "Z") else { return nil }
        return .panelLocal(date)
    }

    static func parse(_ value: String?) -> Date? {
        // Foundation's formatter alone can accept trailing text or normalize invalid days.
        guard let value, value.range(of: #"\A[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,9})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])\z"#,
                                     options: .regularExpression) != nil else { return nil }
        let fields = value.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard fields.count == 3 else { return nil }
        let (year, month, day) = (fields[0], fields[1], fields[2])
        guard year > 0 else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= days[month - 1] else { return nil }
        let formatter = ISO8601DateFormatter()
        if value.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
        return formatter.date(from: value)
    }
}

struct InventoryAccount: Identifiable, Equatable, Decodable {
    let id: String
    let name: String?
    let zone: String?
    let endpoint: String?
    let iam: String?
    let createdAt: InventoryTimestamp.Creation?
    /// nil means the field was absent; it is not treated as "not default".
    let isDefault: Bool?
    let credentials: AccountCredentialState
    let egress: AccountEgressMode
    private let fingerprint: AccountFingerprintID?
    private let hasUnknownFingerprint: Bool

    var displayName: String {
        guard let name, !name.isEmpty else { return "未命名账户" }
        return name
    }

    func credentialLabel() -> String {
        switch credentials {
        case .reportedPresent: return "面板报告三项均非空（未验证）"
        case .reportedEmpty: return "面板报告至少一项为空（可能缺失或无法解密）"
        case .unknown: return "未提供（无法判断）"
        }
    }

    func egressLabel(hidden: Bool) -> String {
        switch egress {
        case .noReadableProxy:
            return "未报告可读代理（不代表直连）"
        case .proxy(let proxy):
            return hidden ? "代理 · 主机已隐藏（\(proxy.scheme)）" : "代理 · \(proxy.display)"
        case .unreadableProxy:
            return "报告了代理值 · 地址无法解析"
        }
    }

    func fingerprintLabel(profiles: [AccountFingerprintID]?) -> String {
        if hasUnknownFingerprint { return "未知指纹（未显示原值）" }
        guard let fingerprint else { return "default（未指定）" }
        guard let profiles, !profiles.isEmpty else { return "指纹未确认（清单不可用）" }
        guard profiles.contains(fingerprint) else { return "指纹未列出（无法确认）" }
        return fingerprint.rawValue
    }

    enum CodingKeys: String, CodingKey {
        case id, name, zone, endpoint, iam, createdAt, isDefault
        case appKey, appSecret, consumerKey, proxyUrl, fingerprint
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let id = try fields.decode(String.self, forKey: .id)
        guard !id.isEmpty else { throw PanelError.invalidResponse }
        self.id = id
        name = Self.trimmed(try fields.decodeIfPresent(String.self, forKey: .name))
        // Match handlers.knownEndpoints and ovh.KnownSubsidiary. IAM is
        // free-form on the wire; only the panel's generated names are shown.
        zone = Self.allowed(try fields.decodeIfPresent(String.self, forKey: .zone), in: Self.zones)
        endpoint = Self.allowed(try fields.decodeIfPresent(String.self, forKey: .endpoint), in: Self.endpoints)
        iam = Self.allowed(try fields.decodeIfPresent(String.self, forKey: .iam), in: Self.generatedIAM)
        createdAt = InventoryTimestamp.creation(try fields.decodeIfPresent(String.self, forKey: .createdAt))
        isDefault = try fields.decodeIfPresent(Bool.self, forKey: .isDefault)
        credentials = Self.credentialState(
            appKey: try fields.decodeIfPresent(String.self, forKey: .appKey),
            appSecret: try fields.decodeIfPresent(String.self, forKey: .appSecret),
            consumerKey: try fields.decodeIfPresent(String.self, forKey: .consumerKey))
        egress = Self.egressMode(from: try fields.decodeIfPresent(String.self, forKey: .proxyUrl))
        let profile = Self.trimmed(try fields.decodeIfPresent(String.self, forKey: .fingerprint))
        fingerprint = profile.flatMap(AccountFingerprintID.init(rawValue:))
        hasUnknownFingerprint = profile != nil && fingerprint == nil
    }

    private static let endpoints: Set<String> = ["ovh-eu", "ovh-ca", "ovh-us", "kimsufi-eu", "kimsufi-ca", "soyoustart-eu", "soyoustart-ca"]
    private static let zones: Set<String> = ["CZ", "DE", "ES", "EU", "FI", "FR", "GB", "IE", "IT", "LT",
                                             "MA", "NL", "PL", "PT", "SN", "TN", "ASIA", "AU", "CA", "IN",
                                             "QC", "SG", "WE", "WS", "US"]
    private static let generatedIAM = Set(zones.map { "go-ovh-" + $0.lowercased() })

    private static func allowed(_ raw: String?, in values: Set<String>) -> String? {
        guard let raw, let index = values.firstIndex(of: raw) else { return nil }
        return values[index]
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func credentialState(appKey: String?, appSecret: String?, consumerKey: String?) -> AccountCredentialState {
        let values = [appKey, appSecret, consumerKey]
        // Report empty if a field was explicitly empty, even if a sibling
        // was omitted. The response does not establish why it was empty.
        if values.contains(where: { value in
            guard let value else { return false }
            return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return .reportedEmpty
        }
        if values.contains(where: { $0 == nil }) { return .unknown }
        return .reportedPresent
    }

    private static func egressMode(from raw: String?) -> AccountEgressMode {
        guard let value = trimmed(raw) else { return .noReadableProxy }
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !value.contains("\\"),
              let separator = value.range(of: "://", options: .literal),
              let parts = URLComponents(string: value), parts.url != nil,
              let scheme = parts.scheme?.lowercased(),
              ["http", "https", "socks5", "socks5h"].contains(scheme) else { return .unreadableProxy }

        // Inspect the raw authority, not Foundation's decoded host. In
        // particular, escaped delimiters must never become display text.
        // Valid escapes in discarded userinfo/path/query/fragment are fine.
        let authority = String(value[separator.upperBound...].unicodeScalars.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        let userAndHost = authority.split(separator: "@", omittingEmptySubsequences: false)
        guard userAndHost.count <= 2, let hostPort = userAndHost.last,
              let colon = hostPort.lastIndex(of: ":") else { return .unreadableProxy }
        let portText = hostPort[hostPort.index(after: colon)...]
        guard !portText.isEmpty, portText.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(portText), (1...65535).contains(port), port == parts.port else { return .unreadableProxy }
        let rawHost = hostPort[..<colon]
        let host: String
        if rawHost.hasPrefix("["), rawHost.hasSuffix("]") {
            host = String(rawHost.dropFirst().dropLast()).lowercased()
            var address = in6_addr()
            guard !host.contains("%"), inet_pton(AF_INET6, host, &address) == 1 else { return .unreadableProxy }
        } else {
            guard validProxyHost(rawHost) else { return .unreadableProxy }
            host = rawHost.lowercased()
        }
        return .proxy(ProxySummary(scheme: scheme, host: host, port: port))
    }

    private static func validProxyHost(_ host: Substring) -> Bool {
        let domain = host.hasSuffix(".") ? host.dropLast() : host
        guard !domain.isEmpty, domain.utf8.count <= 253 else { return false }
        if domain.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            var address = in_addr()
            return inet_pton(AF_INET, String(domain), &address) == 1
        }
        return domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }
}

struct AccountInventoryEnvelope: Decodable {
    let accounts: [InventoryAccount]
    let total: Int?
}

struct AccountHealth: Equatable {
    let fails: Int
    let tripped: Bool
    let trippedAt: Date?
    let lastFailAt: Date?
}

struct ProxyHealthSnapshot: Equatable {
    let profiles: [AccountFingerprintID]?
    let health: [String: AccountHealth]
}

struct ProxyHealthRow: Decodable {
    let id: String
    let fails: Int
    let tripped: Bool
    let trippedAt: Date?
    let lastFailAt: Date?

    enum CodingKeys: String, CodingKey { case id, fails, tripped, trippedAt, lastFailAt }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        // fails and tripped are required: a missing counter must not be read
        // as "healthy". A missing row leaves health unknown instead.
        fails = try fields.decode(Int.self, forKey: .fails)
        tripped = try fields.decode(Bool.self, forKey: .tripped)
        trippedAt = InventoryTimestamp.parse(try fields.decodeIfPresent(String.self, forKey: .trippedAt))
        lastFailAt = InventoryTimestamp.parse(try fields.decodeIfPresent(String.self, forKey: .lastFailAt))
    }
}

struct ProxyHealthEnvelope: Decodable {
    let success: Bool
    let accounts: [ProxyHealthRow]
    let profiles: [String]?
}

enum AccountHealthPresentation {
    static func label(_ health: AccountHealth?, readFailed: Bool) -> String {
        guard let health else {
            return readFailed ? "未知（读取失败，不代表正常）" : "未知（未返回该账户）"
        }
        if health.tripped {
            var text = "已跳闸（连续失败 \(health.fails) 次）"
            if let at = health.trippedAt { text += "，自 \(at.ISO8601Format())" }
            return text
        }
        if health.fails > 0 {
            var text = "连续失败 \(health.fails) 次"
            if let at = health.lastFailAt { text += "，最近 \(at.ISO8601Format())" }
            return text
        }
        return "当前失败计数为 0（非连通性检测）"
    }
}

extension PanelAPI {
    func accountInventory(_ token: String?) async throws -> [InventoryAccount] {
        let envelope: AccountInventoryEnvelope = try await send("/api/accounts", token: token)
        let rows = envelope.accounts
        guard Set(rows.map(\.id)).count == rows.count,
              rows.filter({ $0.isDefault == true }).count <= 1,
              envelope.total.map({ $0 == rows.count }) ?? true else {
            throw PanelError.invalidResponse
        }
        return rows
    }

    func accountProxyHealth(_ token: String?) async throws -> ProxyHealthSnapshot {
        let envelope: ProxyHealthEnvelope = try await send("/api/accounts/proxy-status", token: token)
        guard envelope.success else { throw PanelError.invalidResponse }
        var health: [String: AccountHealth] = [:]
        for row in envelope.accounts {
            guard !row.id.isEmpty, health[row.id] == nil, row.fails >= 0,
                  !(row.tripped && row.fails == 0) else {
                throw PanelError.invalidResponse
            }
            health[row.id] = AccountHealth(fails: row.fails, tripped: row.tripped,
                                           trippedAt: row.trippedAt, lastFailAt: row.lastFailAt)
        }
        if let profiles = envelope.profiles {
            guard !profiles.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  Set(profiles).count == profiles.count else {
                throw PanelError.invalidResponse
            }
        }
        return ProxyHealthSnapshot(profiles: envelope.profiles?.compactMap(AccountFingerprintID.init(rawValue:)), health: health)
    }
}
