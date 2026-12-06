import Foundation
import Darwin

struct PanelLog: Decodable, Identifiable {
    let id: String
    let timestamp: String
    let level: String
    let message: String
    let source: String

    func display(masked: Bool) -> (message: String, source: String) {
        guard masked else { return (message, source) }
        return (Self.mask(message), Self.mask(source))
    }

    // Filter/search the displayed text so hidden addresses aren't exposed via match counts.
    func matches(_ query: String, level filter: String, masked: Bool) -> Bool {
        guard filter.isEmpty || level == filter else { return false }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = display(masked: masked)
        return needle.isEmpty || "\(text.message) \(text.source)".localizedCaseInsensitiveContains(needle)
    }

    private static let ipv6Candidates = try! NSRegularExpression(pattern: #"[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*"#)
    private static func mask(_ raw: String) -> String {
        var text = raw
        for match in ipv6Candidates.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)).reversed() {
            let candidate = (raw as NSString).substring(with: match.range)
            let ip = candidate.replacingOccurrences(of: #"\.+$"#, with: "", options: .regularExpression)
            var bytes = in6_addr()
            if inet_pton(AF_INET6, ip, &bytes) == 1,
               let range = Range(NSRange(location: match.range.location, length: ip.utf16.count), in: text) {
                text.replaceSubrange(range, with: "ipv6:****")
            }
        }
        return text
            .replacingOccurrences(of: #"(?<![\w.-])(?:[\w-]+\.)*ip-\d{1,3}(?:-\d{1,3}){2,3}(?:\.[a-z][a-z0-9-]*)*|ip[-.]\d{1,3}(?:[-.]\d{1,3}){3}|\bvps-[a-z0-9-]+\.vps\.ovh\.net\b"#,
                                  with: "[host hidden]", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"(?<![0-9a-f])(?:[0-9a-f]{2}:){5}[0-9a-f]{2}(?![0-9a-f])|(?<![0-9a-f])(?:[0-9a-f]{2}-){5}[0-9a-f]{2}(?![0-9a-f])"#,
                                  with: "[MAC hidden]", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"(?<!\d)\d{1,3}(?:\.\d{1,3}){3}(?!\d)"#, with: "***.***.***.***", options: .regularExpression)
    }
}

struct VPSModel: Decodable, Identifiable {
    let planCode: String
    let name: String
    let generation: String
    let price: String?
    let location: String?
    let datacenters: [String]?
    let osChoices: [String]?
    var id: String { planCode }
}

struct VPSSubscription: Decodable, Identifiable {
    let id: String
    let planCode: String
    let ovhSubsidiary: String
    let datacenters: [String]
    let monitorLinux: Bool
    let monitorWindows: Bool
    let notifyAvailable: Bool
    let notifyUnavailable: Bool
    let lastStatus: [String: String]
    let createdAt: String
    let retired: Bool?
    let autoOrder: Bool?
    let autoOrderAccountId: String?
    let quantity: Int?
    let os: String?
    let autoPay: Bool?
    let duration: String?

    var config: VPSConfig {
        VPSConfig(ovhSubsidiary: ovhSubsidiary.uppercased(), datacenters: datacenters, monitorLinux: monitorLinux,
                  monitorWindows: monitorWindows, notifyAvailable: notifyAvailable, notifyUnavailable: notifyUnavailable,
                  autoOrder: autoOrder == true, autoOrderAccountId: autoOrderAccountId ?? "", quantity: max(1, quantity ?? 1),
                  os: os ?? "", autoPay: autoPay == true, duration: duration ?? "P1M")
    }
}

struct VPSConfig: Encodable {
    var ovhSubsidiary: String
    var datacenters: [String] = []
    var monitorLinux = true
    var monitorWindows = true
    var notifyAvailable = true
    var notifyUnavailable = false
    var autoOrder = false
    var autoOrderAccountId = ""
    var quantity = 1
    var os = ""
    var autoPay = false
    var duration = "P1M"

    static let european = "CZ DE ES EU FI FR GB IE IT LT MA NL PL PT SN TN".components(separatedBy: " ")
    static let canadian = "ASIA AU CA IN QC SG WE WS".components(separatedBy: " ")
    static let subsidiaries = european + canadian + ["US"]
    static func region(_ subsidiary: String) -> String? {
        if european.contains(subsidiary) { return "EU" }
        if canadian.contains(subsidiary) { return "CA" }
        return subsidiary == "US" ? "US" : nil
    }
    static func intervalValid(_ seconds: Int) -> Bool {
        // Server converts seconds to a signed 64-bit duration in nanoseconds.
        seconds >= 60 && Int64(seconds) <= Int64.max / 1_000_000_000
    }
    var valid: Bool {
        let term = duration.dropFirst().dropLast()
        return Self.region(ovhSubsidiary) != nil && Set(datacenters).count == datacenters.count &&
            datacenters.allSatisfy(QueueAction.allowsID) && (1...20).contains(quantity) &&
            duration.first == "P" && duration.last == "M" && term.utf8.allSatisfy { (48...57).contains($0) } &&
            Int(term).map { (1...120).contains($0) } == true &&
            (autoOrder ? QueueAction.allowsID(autoOrderAccountId) : !autoPay && autoOrderAccountId.isEmpty && os.isEmpty)
    }
}

struct VPSHistory: Decodable {
    let timestamp: String
    let datacenter: String
    let datacenterCode: String?
    let status: String
    let changeType: String
    let oldStatus: String?
}

struct VPSCheck: Decodable {
    struct Stock: Decodable {
        struct Site: Decodable {
            let code: String?
            let name: String?
            let datacenter: String?
            let status: String?
            let linuxStatus: String?
            let windowsStatus: String?
            let daysBeforeDelivery: Int?
        }
        let datacenters: [Site]
    }
    let status: String
    let ovhSubsidiary: String
    let region: String
    let data: Stock
}

enum WatchChange {
    case clearLogs, clearVPS, deleteVPS(String), vpsRunning(Bool), vpsInterval(Int)
    case saveVPS(id: String?, plan: String, config: VPSConfig)
    case checkVPS(plan: String, subsidiary: String)
}
