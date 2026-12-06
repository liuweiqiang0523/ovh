import Foundation

enum ServiceKind: String, CaseIterable, Identifiable {
    case dedicated, vps
    var id: Self { self }
    var title: String { self == .dedicated ? "独立服务器" : "VPS" }
    var path: String { self == .dedicated ? "/api/server-control" : "/api/vps-control" }
}

struct ServiceTarget: Hashable {
    let accountID: String
    let kind: ServiceKind
    let name: String

    static func allowsName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) &&
        ![".", "..", "list", "aliases", "order-mapping", "vps"].contains(name.lowercased()) &&
        name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }
}

struct ManagedService: Decodable, Identifiable {
    let serviceName: String
    let name, displayName, state, datacenter, rack, zone, cluster, commercialRange, model: String?
    let ip, reverse, os, netbootMode, lockStatus: String?
    let vcore, memoryMB, diskGB: Int?
    let error, svcInfoError: String?
    var id: String { serviceName }
}

struct ServiceBurst: Decodable {
    enum Status { case active, inactive, locked, unknown, unsupported }

    struct Capacity: Decodable {
        let value: Double
        let unit: String

        var isRecognized: Bool {
            value.isFinite && value >= 0 && ["bps", "Kbps", "Mbps", "Gbps", "Tbps", "kb/s", "Mb/s", "Gb/s", "Tb/s", "bit/s", "kbit/s", "Mbit/s", "Gbit/s", "Tbit/s"].contains(unit)
        }
    }

    let status: Status
    let capacity: Capacity?

    fileprivate init(status: Status) {
        self.status = status
        capacity = nil
    }

    private enum Key: CodingKey { case status, capacity }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        switch try? fields.decode(String.self, forKey: .status) {
        case "active": status = .active
        case "inactive": status = .inactive
        case "inactiveLocked": status = .locked
        default: status = .unknown
        }
        let quantity = try? fields.decode(Capacity.self, forKey: .capacity)
        capacity = quantity.flatMap { $0.isRecognized ? $0 : nil }
    }
}

struct ServiceBilling: Decodable {
    let status, expiration, creation, terminationAction, terminationDate: String?
    let renewalType, terminationScheduled, terminationStateUnknown: Bool?
}

struct ServiceRenewalPricing: Decodable {
    enum Quote<Value> {
        case unavailable, unreadable, quoted(Value)
    }

    struct Renewal: Decodable {
        let amount, base: Decimal
        let currency, duration: String
        let interval: Int64
        let options: Int
        let partial: Bool
    }

    struct Installation: Decodable {
        let amount, tax: Decimal
        let currency: String
        let partial: Bool
    }

    enum InstallationQuote {
        case unavailable, unreadable, unconfirmedZero, quoted(Installation)
    }

    let planCode: String
    let renewal: Quote<Renewal>
    let installation: InstallationQuote

    private enum Key: CodingKey { case planCode, renewal, installation }
    private enum SetupKey: CodingKey { case ok, amount, tax, currency, partial }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        planCode = try fields.decode(String.self, forKey: .planCode)
        if !fields.contains(.renewal) { renewal = .unavailable }
        else if let quote = try? fields.decode(Renewal.self, forKey: .renewal),
                !quote.amount.isNaN, !quote.base.isNaN, Self.validCurrency(quote.currency),
                quote.interval >= 0, quote.options >= 0 {
            renewal = .quoted(quote)
        } else { renewal = .unreadable }

        if !fields.contains(.installation) { installation = .unavailable }
        else if let setup = try? fields.nestedContainer(keyedBy: SetupKey.self, forKey: .installation),
                let ok = try? setup.decode(Bool.self, forKey: .ok) {
            if !ok && ![SetupKey.amount, .tax, .currency, .partial].contains(where: { setup.contains($0) }) {
                installation = .unavailable // Upstream reason is not safe to display.
            } else if ok, let quote = try? fields.decode(Installation.self, forKey: .installation),
                      !quote.amount.isNaN, !quote.tax.isNaN, Self.validCurrency(quote.currency) {
                // The legacy handler returns zeroes even when no installation price row matched.
                installation = quote.amount == 0 && quote.tax == 0 ? .unconfirmedZero : .quoted(quote)
            } else { installation = .unreadable }
        } else { installation = .unreadable }
    }

    private static func validCurrency(_ code: String) -> Bool {
        code.utf8.count == 3 && code.utf8.allSatisfy { (65...90).contains($0) }
    }
}

struct ServiceHardware: Decodable {
    struct Quantity: Decodable {
        let value: Double?
        let unit: String?
        var text: String? {
            guard let value, let unit, !unit.isEmpty else { return nil }
            return "\(value.formatted()) \(unit)"
        }
    }
    struct Disk: Decodable {
        let numberOfDisks: Int?
        let diskType: String?
        let diskSize: Quantity?
    }
    let processorName, processorArchitecture, motherboard, formFactor: String?
    let coresPerProcessor, threadsPerProcessor, numberOfProcessors: Int?
    let memorySize: Quantity?
    let diskGroups: [Disk]?
}

struct ServiceIP: Decodable {
    let ip, ipAddress, type, description, routedTo, version, reverse, gateway, geolocation, macAddress: String?
    var address: String? { ipAddress ?? ip }
}

struct ServiceInterfaces: Decodable {
    struct Interface: Decodable {
        let mac: String
        let linkType, virtualNetworkInterface, _detailError: String?
    }
    let interfaces: [Interface]
    let failedCount: Int?
}

// Network specifications are a vendor projection. A field with a missing or
// unexpected value must not discard the other fields or imply unsupported/zero.
private extension KeyedDecodingContainer {
    func networkField<T: Decodable>(_ key: Key) -> T? { try? decode(T.self, forKey: key) }
}

struct ServiceNetwork: Decodable {
    struct Rate: Decodable {
        let text: String?
        let unitIsPrivate: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let bps = try? container.decode(Double.self), bps >= 0, bps.isFinite {
                unitIsPrivate = false
                if bps >= 1_000_000_000 { text = "\((bps / 1_000_000_000).formatted()) Gbps" }
                else if bps >= 1_000_000 { text = "\((bps / 1_000_000).formatted()) Mbps" }
                else { text = "\(bps.formatted()) bps" }
            } else {
                let quantity = try container.decode(ServiceHardware.Quantity.self)
                let units = ["bps", "Kbps", "Mbps", "Gbps", "Tbps", "kb/s", "Mb/s", "Gb/s", "Tb/s", "bit/s", "kbit/s", "Mbit/s", "Gbit/s", "Tbit/s"]
                unitIsPrivate = quantity.unit.map { !$0.isEmpty && !units.contains($0) } ?? false
                text = quantity.value.flatMap { $0 >= 0 && $0.isFinite ? quantity.text ?? $0.formatted() : nil }
            }
        }
    }
    struct TrafficSize: Decodable {
        let text: String?
        let unitIsPrivate: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let bytes = try? container.decode(Decimal.self), bytes >= 0 {
                unitIsPrivate = false
                text = "\(bytes.formatted()) B"
            } else {
                let quantity = try container.decode(ServiceHardware.Quantity.self)
                let units = ["B", "KB", "MB", "GB", "TB", "PB", "KiB", "MiB", "GiB", "TiB", "PiB"]
                unitIsPrivate = quantity.unit.map { !units.contains($0) } ?? false
                text = quantity.value.flatMap { $0 >= 0 && $0.isFinite ? quantity.text : nil }
            }
        }
    }
    struct Bandwidth: Decodable {
        let OvhToInternet, InternetToOvh, OvhToOvh: Rate?
        let type: String?
        private enum Keys: CodingKey { case OvhToInternet, InternetToOvh, OvhToOvh, type }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            OvhToInternet = fields.networkField(.OvhToInternet)
            InternetToOvh = fields.networkField(.InternetToOvh)
            OvhToOvh = fields.networkField(.OvhToOvh)
            type = fields.networkField(.type)
        }
    }
    struct Route: Decodable {
        let ip, gateway, network: String?
        private enum Keys: CodingKey { case ip, gateway, network }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            ip = fields.networkField(.ip)
            gateway = fields.networkField(.gateway)
            network = fields.networkField(.network)
        }
    }
    struct Routing: Decodable {
        let ipv4, ipv6: Route?
        private enum Keys: CodingKey { case ipv4, ipv6 }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            ipv4 = fields.networkField(.ipv4)
            ipv6 = fields.networkField(.ipv6)
        }
    }
    struct Switching: Decodable { let name: String? }
    struct OLA: Decodable {
        let available: Bool?
        let supportedModes: [String]?
        private enum Keys: CodingKey { case available, supportedModes }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            available = fields.networkField(.available)
            supportedModes = fields.networkField(.supportedModes)
        }
    }
    struct VMAC: Decodable {
        let supported: Bool?
        let quota: Int?
        private enum Keys: CodingKey { case supported, quota }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            supported = fields.networkField(.supported)
            let value: Int? = fields.networkField(.quota)
            quota = value.flatMap { $0 >= 0 ? $0 : nil }
        }
    }
    struct VRack: Decodable {
        let bandwidth: Rate?
        let type: String?
        private enum Keys: CodingKey { case bandwidth, type }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            bandwidth = fields.networkField(.bandwidth)
            type = fields.networkField(.type)
        }
    }
    struct Traffic: Decodable {
        let inputQuotaSize, outputQuotaSize: TrafficSize?
        let isThrottled: Bool?
        let resetQuotaDate: String?
        private enum Keys: CodingKey { case inputQuotaSize, outputQuotaSize, isThrottled, resetQuotaDate }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            inputQuotaSize = fields.networkField(.inputQuotaSize)
            outputQuotaSize = fields.networkField(.outputQuotaSize)
            isThrottled = fields.networkField(.isThrottled)
            resetQuotaDate = fields.networkField(.resetQuotaDate)
        }
    }

    let bandwidth: Bandwidth?
    let connection: Rate?
    let routing: Routing?
    let switching: Switching?
    let ola: OLA?
    let vmac: VMAC?
    let vrack: VRack?
    let traffic: Traffic?

    private enum Keys: CodingKey { case bandwidth, connection, routing, switching, ola, vmac, vrack, traffic }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        bandwidth = fields.networkField(.bandwidth)
        connection = fields.networkField(.connection)
        routing = fields.networkField(.routing)
        switching = fields.networkField(.switching)
        ola = fields.networkField(.ola)
        vmac = fields.networkField(.vmac)
        vrack = fields.networkField(.vrack)
        traffic = fields.networkField(.traffic)
    }

    var hasValues: Bool {
        let strings = [connection?.text, bandwidth?.type, bandwidth?.OvhToInternet?.text,
                       bandwidth?.InternetToOvh?.text, bandwidth?.OvhToOvh?.text,
                       routing?.ipv4?.ip, routing?.ipv4?.gateway, routing?.ipv4?.network,
                       routing?.ipv6?.ip, routing?.ipv6?.gateway, routing?.ipv6?.network,
                       switching?.name, vrack?.type, vrack?.bandwidth?.text,
                       traffic?.inputQuotaSize?.text, traffic?.outputQuotaSize?.text, traffic?.resetQuotaDate]
        return strings.compactMap { $0 }.contains { !$0.isEmpty && $0 != "N/A" } ||
            ola?.available != nil || ola?.supportedModes != nil || vmac?.supported != nil ||
            vmac?.quota != nil || traffic?.isThrottled != nil
    }
}

struct ServiceBoot: Decodable {
    struct Reboot: Decodable { let status: String? }
    let bootId: Int64?
    let powerState, bootType, effect, description: String?
    let reboot: Reboot?
}

struct ServiceBootModes: Decodable {
    struct Mode: Decodable, Identifiable {
        let id: Int64
        let bootType, description, error: String?
        let active: Bool
        var title: String { "\(bootType ?? "未知") · #\(id)" }
    }
    let currentBootId: Int64?
    let bootModes: [Mode]
    let failed: Int?
}

struct ServiceOS: Decodable {
    struct Image: Decodable { let name: String? }
    let currentOS: Image?
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        currentOS = try fields.decode(Image?.self, forKey: .currentOS)
    }
    private enum CodingKeys: CodingKey { case currentOS }
}

struct ServiceVirtualInterfaces: Decodable {
    private struct Row: Decodable {
        let uuid: String
        let detailFailed: Bool

        private enum Keys: String, CodingKey { case uuid, detailError = "_detailError" }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            uuid = try fields.decode(String.self, forKey: .uuid)
            detailFailed = fields.contains(.detailError)
        }
    }

    let ids: [String]
    let failedCount: Int

    private enum Keys: CodingKey { case interfaces, partial, failedCount }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let rows = try fields.decode([Row].self, forKey: .interfaces)
        let parsed = Set(rows.compactMap { UUID(uuidString: $0.uuid) })
        failedCount = try fields.decode(Int.self, forKey: .failedCount)
        let partial = try fields.decode(Bool.self, forKey: .partial)
        // The handler can emit key-only rows without a diagnostic when detail is null.
        guard parsed.count == rows.count, partial == (failedCount > 0),
              (rows.filter(\.detailFailed).count...rows.count).contains(failedCount) else {
            throw PanelError.invalidResponse
        }
        ids = rows.map(\.uuid)
    }

    @MainActor func identifier(at index: Int, privacy: NetworkPrivacy) -> String? {
        privacy.identifier(ids[index])
    }
}

struct VPSOptions: Decodable {
    struct Row: Decodable {
        let option: String
        let state: String?
        let manageEndpointsAvailable: Bool?
        let isUSRestriction: Bool

        private enum Keys: CodingKey { case option, state, manageEndpointsAvailable, region }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            option = try fields.decode(String.self, forKey: .option)
            guard !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PanelError.invalidResponse }
            let reportedState = try? fields.decode(String.self, forKey: .state)
            state = reportedState.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            manageEndpointsAvailable = try? fields.decode(Bool.self, forKey: .manageEndpointsAvailable)
            isUSRestriction = manageEndpointsAvailable == false && (try? fields.decode(String.self, forKey: .region)) == "US"
        }

        @MainActor func displayOption(_ privacy: NetworkPrivacy) -> String { privacy.identifier(option) ?? "—" }
        @MainActor func displayState(_ privacy: NetworkPrivacy) -> String? { privacy.identifier(state) }
    }

    let rows: [Row]
    var hasUnknownDetails: Bool { rows.contains { $0.state == nil || $0.manageEndpointsAvailable == nil } }

    private enum Keys: CodingKey { case options }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        rows = try fields.decode([Row].self, forKey: .options)
        guard Set(rows.map { Data($0.option.utf8) }).count == rows.count else { throw PanelError.invalidResponse }
    }
}

struct ServiceSecondaryDNS: Decodable {
    struct Domain: Decodable {
        let domain: String
        let dns: String?
        let detailFailed: Bool

        private enum CodingKeys: String, CodingKey { case domain, dns, detailError = "_detailError" }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            domain = try fields.decode(String.self, forKey: .domain)
            dns = try fields.decodeIfPresent(String.self, forKey: .dns)
            detailFailed = fields.contains(.detailError)
            guard !domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !detailFailed || !fields.contains(.dns) else { throw PanelError.invalidResponse }
        }
    }

    let domains: [Domain]
    let failedCount: Int

    private enum CodingKeys: CodingKey { case domains, partial, failedCount }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        domains = try fields.decode([Domain].self, forKey: .domains)
        failedCount = try fields.decode(Int.self, forKey: .failedCount)
        let partial = try fields.decode(Bool.self, forKey: .partial)
        // Go keeps the domain key even when the detail returns null with no error marker.
        // A missing nameserver alone does not identify which unmarked rows failed.
        guard partial == (failedCount > 0),
              domains.filter(\.detailFailed).count <= failedCount,
              failedCount <= domains.filter({ $0.dns == nil }).count,
              Set(domains.map { Data($0.domain.utf8) }).count == domains.count else {
            throw PanelError.invalidResponse
        }
    }
}

struct ServiceInterventionHistory: Decodable {
    struct Entry: Decodable {
        private struct WireID: Decodable {
            let text: String
            init(from decoder: Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let string = try? value.decode(String.self) { text = string }
                else { text = String(try value.decode(Int64.self)) }
            }
        }

        private let id, interventionId: WireID?
        let type, status, description, expectedEndDate: String?

        var displayID: String? {
            [interventionId?.text, id?.text].compactMap { $0 }.first { !$0.isEmpty }
        }
    }

    let interventions: [Entry]
    let failed: Int?
    var partial: Bool { failed != nil }

    private enum CodingKeys: CodingKey { case interventions, partial, failed, error }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        interventions = try fields.decode([Entry].self, forKey: .interventions)
        if fields.contains(.partial) {
            let partial = try fields.decode(Bool.self, forKey: .partial)
            let count = try fields.decode(Int.self, forKey: .failed)
            guard partial, count > 0, !interventions.isEmpty else { throw PanelError.invalidResponse }
            failed = count
        } else {
            guard !fields.contains(.failed), !fields.contains(.error) else { throw PanelError.invalidResponse }
            failed = nil
        }
        // The partial response's upstream diagnostic may contain identifiers. Never retain it.
    }
}

struct ServiceTasks: Decodable {
    struct Entry: Decodable {
        let identifier: String
        let operation, status, date, error: String?

        private enum Keys: String, CodingKey { case id, taskId, function, type, status, state, startDate, date, error }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            let key: Keys = fields.contains(.taskId) ? .taskId : .id
            if let id = try? fields.decode(Int64.self, forKey: key) { identifier = String(id) }
            else { identifier = try fields.decode(String.self, forKey: key) }
            operation = try fields.decodeIfPresent(String.self, forKey: .function) ?? fields.decodeIfPresent(String.self, forKey: .type)
            status = try fields.decodeIfPresent(String.self, forKey: .status) ?? fields.decodeIfPresent(String.self, forKey: .state)
            date = try fields.decodeIfPresent(String.self, forKey: .startDate) ?? fields.decodeIfPresent(String.self, forKey: .date)
            error = try fields.decodeIfPresent(String.self, forKey: .error)
        }
    }
    let tasks: [Entry]
    let failed: Int?
}

struct ServiceRescueStatus: Decodable, Equatable {
    struct Boot: Decodable, Equatable, Identifiable {
        let bootId: Int64
        let bootType: String
        let kernel, description: String?
        var id: Int64 { bootId }
        var title: String { ["#\(id)", kernel, description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
    }
    let currentBoot: Int64
    let rescueConfigured: Bool
    let rescueMail: String
    let boots: [Boot]
}

struct RescueExitBootCatalog: Decodable {
    struct Boot: Decodable, Equatable, Identifiable {
        let id: Int64
        let bootType: String
        let description, kernel, error: String?
        let isCurrent: Bool
        var title: String { ["#\(id)", kernel, description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
    }
    let currentBootId: Int64
    let boots: [Boot]

    var currentRescue: Boot? {
        boots.first { $0.isCurrent && $0.id == currentBootId && $0.error == nil && $0.bootType == "rescue" }
    }
    var disks: [Boot] {
        boots.filter { !$0.isCurrent && $0.id != currentBootId && $0.error == nil && $0.bootType == "harddisk" }
    }
}

enum ServiceRescueAction: Equatable {
    case enter(bootID: Int64, email: String)
    case exit(bootID: Int64)

    var title: String {
        switch self {
        case .exit: return "退出救援并重启"
        case .enter: return "进入救援并重启"
        }
    }

    static func validEmail(_ email: String) -> Bool {
        // Accept a conservative bare-address subset of Go's net/mail parser.
        email.utf8.count <= 254 && email.range(
            of: #"\A[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+\z"#,
            options: .regularExpression) != nil
    }
}

enum ServiceAction: Equatable {
    case reboot, start, stop, monitoring(Bool), alias(String), bootMode(Int64)

    static func validAlias(_ alias: String) -> Bool {
        alias.unicodeScalars.count <= 64 && alias == alias.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !alias.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    var title: String {
        switch self {
        case .reboot: return "重启"
        case .start: return "开机"
        case .bootMode: return "更改下次启动模式"
        case .stop: return "关机"
        case .monitoring(let enabled): return enabled ? "开启 OVH 监控" : "关闭 OVH 监控"
        case .alias(let alias): return alias.isEmpty ? "清除面板别名" : "保存面板别名"
        }
    }

    var isPowerAction: Bool { self == .start || self == .stop || self == .reboot }

    var effect: String {
        switch self {
        case .reboot: return "重启期间机器上的服务将暂时中断，并按当前启动配置启动。"
        case .start: return "OVH 将提交开机任务。请求受理不代表机器已经启动。"
        case .bootMode(let id): return "将下次启动项设为 #\(id)。此操作不会重启；更改只在下次启动时生效。"
        case .stop: return "机器上的服务将停止。关机不会停止 VPS 计费。"
        case .monitoring(let enabled): return enabled ? "这将开启 OVH 对此独立服务器的监控。" : "这将关闭 OVH 对此独立服务器的监控，可能不再收到相关告警。"
        case .alias(let alias): return alias.isEmpty ? "恢复默认名称，不会修改主机名。" : "面板将显示“\(alias)”，不会修改主机名。"
        }
    }
}

struct VPSSnapshot: Decodable, Equatable {
    let id: String
    let creationDate: String
    let description, region: String?

    private enum Keys: CodingKey { case id, creationDate, description, region }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        if let raw = try? fields.decode(String.self, forKey: .id) { id = raw }
        else { id = String(try fields.decode(Int64.self, forKey: .id)) }
        creationDate = try fields.decode(String.self, forKey: .creationDate)
        description = try fields.decodeIfPresent(String.self, forKey: .description)
        region = try fields.decodeIfPresent(String.self, forKey: .region)
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !creationDate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PanelError.invalidResponse }
    }
}

enum VPSSnapshotAction: Equatable {
    case create(String), rename(String), delete, revert

    var title: String {
        switch self {
        case .create: return "创建快照"
        case .rename: return "修改快照描述"
        case .delete: return "删除快照"
        case .revert: return "回滚到此快照"
        }
    }

    var description: String? {
        switch self {
        case .create(let description), .rename(let description): return description
        case .delete, .revert: return nil
        }
    }

    var destructive: Bool { self == .delete || self == .revert }

    var effect: String {
        switch self {
        case .create: return "创建快照期间 VPS 可能暂停，网络和服务可能暂时中断。"
        case .rename: return "仅修改描述，不改变快照内容或 VPS 当前状态。面板无法锁定快照 ID；若其他客户端在核对后替换快照，可能会改到新快照的描述。"
        case .delete: return "永久删除此恢复点，无法撤销。不会改变 VPS 当前磁盘内容，也不会触发回滚。"
        case .revert: return "文件系统恢复到快照创建时的状态。此后的所有磁盘改动将丢失，无法撤销。VPS 将自动重启，重启期间服务不可用。"
        }
    }
}

struct VPSAutomatedBackup: Decodable {
    let rotation: Int
    let schedule, state: String
}

extension PanelAPI {
    private struct SnapshotEnvelope: Decodable {
        let snapshot: VPSSnapshot?
        private enum Keys: CodingKey { case snapshot }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            snapshot = try fields.decode(VPSSnapshot?.self, forKey: .snapshot)
        }
    }

    private struct DescriptionBody: Encodable { let description: String? }

    func applySnapshotAction(_ action: VPSSnapshotAction, to target: ServiceTarget, token: String?) async throws -> String? {
        guard target.kind == .vps else { throw PanelError.invalidResponse }
        let query = try scope(target.accountID)
        let path = try servicePath(target, "snapshot")
        let encoder = JSONEncoder()
        let response: ServiceEnvelope<PowerAck>
        switch action {
        case .create(let description):
            response = try await send(path, token: token, method: "POST",
                body: encoder.encode(DescriptionBody(description: description.isEmpty ? nil : description)), query: query,
                inspect: { _, data in
                    let fields = try Self.rescueJSONFields(data)
                    let top = fields["taskId"]
                    let nested = (fields["task"] as? [String: Any])?["id"]
                    let ids = [top, nested].compactMap { $0 }.filter { !($0 is NSNull) }
                    let exact = ids.compactMap(Self.snapshotTaskID)
                    guard exact.count == ids.count, Set(exact).count <= 1 else { throw PanelError.invalidResponse }
                })
        case .rename(let description):
            response = try await send(path, token: token, method: "PUT",
                body: encoder.encode(DescriptionBody(description: description)), query: query)
        case .delete, .revert:
            // The server would mutate whichever snapshot currently occupies the slot.
            throw PanelError.invalidResponse
        }
        return response.value.identifier
    }

    private struct BackupEnvelope: Decodable {
        let automatedBackup: VPSAutomatedBackup?
        private enum Keys: CodingKey { case automatedBackup }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            automatedBackup = try fields.decode(VPSAutomatedBackup?.self, forKey: .automatedBackup)
        }
    }

    func vpsSnapshot(_ target: ServiceTarget, token: String?) async throws -> VPSSnapshot? {
        guard target.kind == .vps else { throw PanelError.invalidResponse }
        let result: SnapshotEnvelope = try await serviceRead(target, "snapshot", token: token)
        return result.snapshot
    }

    private struct TaskEnvelope: Decodable { let task: ServiceTasks.Entry }

    func vpsSnapshotCreateTask(_ target: ServiceTarget, id: String, token: String?) async throws -> ServiceTasks.Entry {
        guard target.kind == .vps, let number = Int64(id), number > 0, String(number) == id else {
            throw PanelError.invalidResponse
        }
        let result: ServiceEnvelope<TaskEnvelope> = try await send(servicePath(target, "tasks/\(id)"),
            token: token, query: scope(target.accountID), inspect: { _, data in
                let fields = try Self.rescueJSONFields(data)
                guard let task = fields["task"] as? [String: Any] else { throw PanelError.invalidResponse }
                let ids = [task["taskId"], task["id"]].compactMap { $0 }
                guard !ids.isEmpty, ids.allSatisfy({ Self.snapshotTaskID($0) == id }) else {
                    throw PanelError.invalidResponse
                }
            })
        guard result.value.task.identifier == id, result.value.task.operation == "createSnapshot",
              result.value.task.error == nil else {
            throw PanelError.invalidResponse
        }
        return result.value.task
    }

    func vpsAutomatedBackup(_ target: ServiceTarget, token: String?) async throws -> VPSAutomatedBackup? {
        guard target.kind == .vps else { throw PanelError.invalidResponse }
        let result: BackupEnvelope = try await serviceRead(target, "automated-backup", token: token)
        return result.automatedBackup
    }

    private struct ServiceEnvelope<Value: Decodable>: Decodable {
        let value: Value
        private enum Keys: String, CodingKey { case success }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            guard try fields.decode(Bool.self, forKey: .success) else { throw PanelError.invalidResponse }
            value = try Value(from: decoder)
        }
    }
    private struct DedicatedList: Decodable { let servers: [ManagedService] }
    private struct VPSList: Decodable { let vps: [ManagedService] }
    private struct HardwareEnvelope: Decodable { let hardware: ServiceHardware }
    private struct NetworkEnvelope: Decodable { let network: ServiceNetwork }
    private struct BillingEnvelope: Decodable { let serviceInfo: ServiceBilling }
    private struct IPEnvelope: Decodable { let ips: [ServiceIP] }
    private struct MonitoringEnvelope: Decodable { let monitoring: Bool }
    private struct PowerAck: Decodable {
        struct ID: Decodable {
            let value: String
            init(from decoder: Decoder) throws {
                let field = try decoder.singleValueContainer()
                if let id = try? field.decode(Int64.self), id > 0 { value = String(id) }
                else {
                    let raw = try field.decode(String.self)
                    guard let id = Int64(raw), id > 0, raw == String(id) else { throw PanelError.invalidResponse }
                    value = raw
                }
            }
        }
        struct Task: Decodable {
            let id: ID?
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Keys.self)
                id = try? fields.decode(ID.self, forKey: .id)
            }
            private enum Keys: CodingKey { case id }
        }
        let identifier: String?
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            identifier = (try? fields.decode(ID.self, forKey: .taskId))?.value ??
                (try? fields.decode(Task.self, forKey: .task))?.id?.value
        }
        private enum Keys: CodingKey { case taskId, task }
    }
    private struct Ack: Decodable {}
    private struct AliasAck: Decodable { let status, service_name, alias: String }
    private struct MonitoringBody: Encodable { let enabled: Bool }
    private struct AliasBody: Encodable { let alias: String }
    private struct BootModeBody: Codable { let bootId: Int64 }

    private func scope(_ accountID: String) throws -> [URLQueryItem] {
        guard QueueAction.allowsID(accountID) else { throw PanelError.invalidResponse }
        return [URLQueryItem(name: "account", value: accountID)]
    }

    private func servicePath(_ target: ServiceTarget, _ route: String, kind: ServiceKind? = nil) throws -> String {
        guard ServiceTarget.allowsName(target.name) else { throw PanelError.invalidResponse }
        return "\((kind ?? target.kind).path)/\(target.name)/\(route)"
    }

    private func serviceRead<Value: Decodable>(_ target: ServiceTarget, _ route: String, token: String?) async throws -> Value {
        let response: ServiceEnvelope<Value> = try await send(servicePath(target, route), token: token, query: scope(target.accountID))
        return response.value
    }

    func ownedServices(_ kind: ServiceKind, accountID: String, token: String?) async throws -> [ManagedService] {
        let query = try scope(accountID)
        let services: [ManagedService]
        switch kind {
        case .dedicated:
            let response: ServiceEnvelope<DedicatedList> = try await send(kind.path + "/list", token: token, query: query)
            services = response.value.servers
        case .vps:
            let response: ServiceEnvelope<VPSList> = try await send(kind.path + "/list", token: token, query: query)
            services = response.value.vps
        }
        guard services.allSatisfy({ ServiceTarget.allowsName($0.id) }),
              Set(services.map { $0.id.lowercased() }).count == services.count else { throw PanelError.invalidResponse }
        return services
    }

    func serviceAliases(accountID: String, token: String?) async throws -> [String: String] {
        try await send(ServiceKind.dedicated.path + "/aliases", token: token, query: scope(accountID))
    }

    func serviceHardware(_ target: ServiceTarget, token: String?) async throws -> ServiceHardware {
        let result: HardwareEnvelope = try await serviceRead(target, "hardware", token: token)
        return result.hardware
    }
    func serviceBilling(_ target: ServiceTarget, token: String?) async throws -> ServiceBilling {
        let result: BillingEnvelope = try await serviceRead(target, "serviceinfo", token: token)
        return result.serviceInfo
    }
    func serviceNetwork(_ target: ServiceTarget, token: String?) async throws -> ServiceNetwork {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        let result: NetworkEnvelope = try await serviceRead(target, "network-specs", token: token)
        return result.network
    }
    func serviceIPs(_ target: ServiceTarget, token: String?) async throws -> [ServiceIP] {
        let result: IPEnvelope = try await serviceRead(target, "ips", token: token)
        guard result.ips.allSatisfy({ !($0.address ?? "").isEmpty }) else { throw PanelError.invalidResponse }
        return result.ips
    }
    func serviceInterfaces(_ target: ServiceTarget, token: String?) async throws -> ServiceInterfaces {
        try await serviceRead(target, "network-interfaces", token: token)
    }
    func serviceBoot(_ target: ServiceTarget, token: String?) async throws -> ServiceBoot {
        try await serviceRead(target, "boot-state", token: token)
    }
    func serviceBootModes(_ target: ServiceTarget, token: String?) async throws -> ServiceBootModes {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        let result: ServiceBootModes = try await serviceRead(target, "boot-mode", token: token)
        guard Set(result.bootModes.map(\.id)).count == result.bootModes.count else { throw PanelError.invalidResponse }
        return result
    }
    private struct RescueBody: Encodable {
        let confirm = true
        let expectedBoot: Int64
        let bootId: Int64
        let email: String
    }

    private struct RescueExitBody: Encodable {
        let confirm = true
        let expectedBoot, bootId: Int64
    }

    private struct RescueExitAck: Decodable {
        let success, bootChanged: Bool
        let bootId: Int64
        let code: String?
        let task: TaskID?
        struct TaskID: Decodable { let taskId: Int64 }
    }

    func rescueExitBootCatalog(_ target: ServiceTarget, token: String?) async throws -> RescueExitBootCatalog {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        let catalog: RescueExitBootCatalog = try await serviceRead(target, "boot", token: token)
        guard catalog.currentBootId > 0, Set(catalog.boots.map(\.id)).count == catalog.boots.count,
              catalog.boots.allSatisfy({ $0.id > 0 && $0.isCurrent == ($0.id == catalog.currentBootId) }) else {
            throw PanelError.invalidResponse
        }
        return catalog
    }

    private struct RescueAck: Decodable {
        let bootId: Int64
        let task: TaskID?
        struct TaskID: Decodable {
            let taskId: Int64
        }
    }

    func serviceRescue(_ target: ServiceTarget, token: String?) async throws -> ServiceRescueStatus {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        let status: ServiceRescueStatus = try await serviceRead(target, "rescue", token: token)
        guard status.currentBoot > 0, status.boots.allSatisfy({ $0.id > 0 && $0.bootType == "rescue" }),
              Set(status.boots.map(\.id)).count == status.boots.count,
              status.rescueConfigured == status.boots.contains(where: { $0.id == status.currentBoot }) else {
            throw PanelError.invalidResponse
        }
        return status
    }

    func applyRescue(_ action: ServiceRescueAction, to target: ServiceTarget, expectedBoot: Int64,
                     destinationBoot: Int64, token: String?) async throws -> String? {
        guard target.kind == .dedicated, expectedBoot > 0, destinationBoot > 0 else { throw PanelError.invalidResponse }
        if case .exit(let id) = action {
            guard id == destinationBoot, id != expectedBoot else { throw PanelError.invalidResponse }
            return try await applyRescueExit(to: target, expectedBoot: expectedBoot, bootID: id, token: token)
        }
        guard case .enter(let id, let email) = action, id == destinationBoot,
              ServiceRescueAction.validEmail(email) else { throw PanelError.invalidResponse }
        let body = RescueBody(expectedBoot: expectedBoot, bootId: id, email: email)
        let response: ServiceEnvelope<RescueAck> = try await send(servicePath(target, "rescue"), token: token,
            method: "POST", body: JSONEncoder().encode(body), query: scope(target.accountID),
            inspect: { _, data in
                let fields = try Self.rescueJSONFields(data)
                guard Self.rescuePositiveInteger(fields["bootId"]) == destinationBoot else { throw PanelError.invalidResponse }
                if let task = fields["task"] as? [String: Any] {
                    guard Self.rescuePositiveInteger(task["taskId"]) != nil else { throw PanelError.invalidResponse }
                }
            }, mapHTTPError: { status, code, _ in
                // Only this operation's explicit prewrite check carries the no-write guarantee.
                (status == 409 || status == 502) && code == "RESCUE_BOOT_CHANGED" ? .rescueBootChanged : nil
            })
        guard response.value.bootId == destinationBoot else { throw PanelError.invalidResponse }
        return response.value.task.map { String($0.taskId) }
    }

    private func applyRescueExit(to target: ServiceTarget, expectedBoot: Int64, bootID: Int64, token: String?) async throws -> String {
        let body = RescueExitBody(expectedBoot: expectedBoot, bootId: bootID)
        let ack: RescueExitAck = try await send(servicePath(target, "rescue/exit/v2"), token: token,
            method: "POST", body: JSONEncoder().encode(body), query: scope(target.accountID),
            inspect: { response, data in
                guard response.statusCode == 200 else { throw PanelError.invalidResponse }
                let fields = try Self.rescueJSONFields(data)
                guard Self.rescuePositiveInteger(fields["bootId"]) == bootID else { throw PanelError.invalidResponse }
                if let task = fields["task"] as? [String: Any] {
                    guard Self.rescuePositiveInteger(task["taskId"]) != nil else { throw PanelError.invalidResponse }
                }
            }, mapHTTPError: { status, code, data in
                switch (status, code) {
                case (404, _): return .rescueExitUnavailable
                case (400, "RESCUE_EXIT_INVALID_REQUEST"), (412, "NO_OVH_ACCOUNT"),
                     (409, "RESCUE_EXIT_BOOT_CHANGED"), (409, "RESCUE_EXIT_SOURCE_NOT_RESCUE"),
                     (409, "RESCUE_EXIT_TARGET_NOT_HARDDISK"), (502, "RESCUE_EXIT_PREFLIGHT_FAILED"):
                    return .rescueBootChanged
                case (502, "RESCUE_EXIT_BOOT_WRITE_FAILED"): return .rescueExitBootWriteFailed
                case (502, "RESCUE_EXIT_REBOOT_UNTRACKABLE"), (502, "RESCUE_EXIT_REBOOT_FAILED"):
                    guard let receipt = try? JSONDecoder().decode(RescueExitAck.self, from: data),
                          let fields = try? Self.rescueJSONFields(data), Self.rescuePositiveInteger(fields["bootId"]) == bootID,
                          !receipt.success, receipt.bootChanged, receipt.bootId == bootID, receipt.task == nil else {
                        return .invalidResponse
                    }
                    return code == "RESCUE_EXIT_REBOOT_UNTRACKABLE" ? .rescueExitUntrackable : .rescueExitRebootFailed
                default: return nil
                }
            })
        guard ack.success, ack.bootChanged, ack.bootId == bootID else { throw PanelError.invalidResponse }
        if ack.code == "RESCUE_EXIT_REBOOT_ALREADY_REQUESTED", ack.task == nil { throw PanelError.rescueExitAlreadyRequested }
        guard ack.code == nil, let id = ack.task?.taskId, id > 0 else { throw PanelError.invalidResponse }
        return String(id)
    }

    private static func rescueJSONFields(_ data: Data) throws -> [String: Any] {
        guard let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw PanelError.invalidResponse
        }
        return fields
    }

    private static func rescuePositiveInteger(_ field: Any?) -> Int64? {
        // JSONDecoder can round non-integer number tokens when decoding Int64.
        // Check the JSON number's representation before accepting its exact value.
        guard let number = field as? NSNumber, ["s", "i", "l", "q", "S", "I", "L", "Q"].contains(String(cString: number.objCType)),
              let value = Int64(number.stringValue), value > 0 else { return nil }
        return value
    }

    private static func snapshotTaskID(_ field: Any) -> String? {
        if let text = field as? String {
            guard let id = Int64(text), id > 0, String(id) == text else { return nil }
            return text
        }
        return rescuePositiveInteger(field).map(String.init)
    }

    func serviceMonitoring(_ target: ServiceTarget, token: String?) async throws -> Bool {
        let result: MonitoringEnvelope = try await serviceRead(target, "monitoring", token: token)
        return result.monitoring
    }
    func serviceOS(_ target: ServiceTarget, token: String?) async throws -> ServiceOS {
        try await serviceRead(target, "current-os", token: token)
    }
    func serviceRenewalPricing(_ target: ServiceTarget, token: String?) async throws -> ServiceRenewalPricing {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        return try await serviceRead(target, "pricing", token: token)
    }

    func serviceBurst(_ target: ServiceTarget, token: String?) async throws -> ServiceBurst {
        struct Envelope: Decodable {
            let success: Bool
            let burst: ServiceBurst?
            private enum Key: CodingKey { case success, burst }
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                success = try fields.decode(Bool.self, forKey: .success)
                guard fields.contains(.burst) else { throw PanelError.invalidResponse }
                burst = try fields.decodeIfPresent(ServiceBurst.self, forKey: .burst)
            }
        }
        struct Unavailable: Decodable { let success, notAvailable: Bool }
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        do {
            // The scoped handler makes a single SDK GET with a 60-second upstream timeout.
            let result: Envelope = try await send(servicePath(target, "burst"), token: token, query: scope(target.accountID),
                mapHTTPError: { status, code, data in
                    guard status == 404, code == "EA43E3E3C",
                          let body = try? JSONDecoder().decode(Unavailable.self, from: data),
                          !body.success, body.notAvailable else { return nil }
                    return .burstUnsupported
                }, timeout: 70)
            guard result.success else { throw PanelError.invalidResponse }
            return result.burst ?? ServiceBurst(status: .unknown)
        } catch PanelError.burstUnsupported {
            return ServiceBurst(status: .unsupported)
        }
    }

    func serviceVirtualInterfaces(_ target: ServiceTarget, token: String?) async throws -> ServiceVirtualInterfaces {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        // The list and each wave of up to ten upstream detail GETs have separate timeouts.
        let result: ServiceEnvelope<ServiceVirtualInterfaces> = try await send(
            servicePath(target, "virtual-network-interface"), token: token, query: scope(target.accountID), timeout: 130)
        return result.value
    }

    func vpsOptions(_ target: ServiceTarget, token: String?) async throws -> VPSOptions {
        guard target.kind == .vps else { throw PanelError.invalidResponse }
        // Allow a 60-second list GET plus one wave of up to eight detail GETs.
        let result: ServiceEnvelope<VPSOptions> = try await send(
            servicePath(target, "options"), token: token, query: scope(target.accountID), timeout: 130)
        return result.value
    }

    func serviceSecondaryDNS(_ target: ServiceTarget, token: String?) async throws -> ServiceSecondaryDNS {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        // Budget for the list and one wave of detail requests. More waves can take longer.
        let result: ServiceEnvelope<ServiceSecondaryDNS> = try await send(
            servicePath(target, "secondary-dns"), token: token, query: scope(target.accountID), timeout: 130)
        return result.value
    }

    func serviceInterventions(_ target: ServiceTarget, token: String?) async throws -> ServiceInterventionHistory {
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        return try await serviceRead(target, "interventions", token: token)
    }

    func serviceTasks(_ target: ServiceTarget, token: String?, validatingRescueTaskIDs: Bool = false) async throws -> ServiceTasks {
        guard validatingRescueTaskIDs else { return try await serviceRead(target, "tasks", token: token) }
        guard target.kind == .dedicated else { throw PanelError.invalidResponse }
        let result: ServiceEnvelope<ServiceTasks> = try await send(servicePath(target, "tasks"), token: token, query: scope(target.accountID),
            inspect: { _, data in
                let fields = try Self.rescueJSONFields(data)
                guard let rows = fields["tasks"] as? [[String: Any]],
                      rows.allSatisfy({ Self.rescuePositiveInteger($0["taskId"]) != nil }) else { throw PanelError.invalidResponse }
            })
        return result.value
    }

    func applyServiceAction(_ action: ServiceAction, to target: ServiceTarget, token: String?) async throws -> String? {
        let query = try scope(target.accountID)
        let route: String
        switch action {
        case .alias(let alias):
            guard ServiceAction.validAlias(alias) else { throw PanelError.invalidResponse }
            let result: AliasAck = try await send(servicePath(target, "alias", kind: .dedicated), token: token, method: "PUT",
                                                  body: JSONEncoder().encode(AliasBody(alias: alias)), query: query)
            guard result.status == "success", result.service_name == target.name, result.alias == alias else { throw PanelError.invalidResponse }
            return nil
        case .monitoring(let enabled):
            guard target.kind == .dedicated else { throw PanelError.invalidResponse }
            let _: ServiceEnvelope<Ack> = try await send(servicePath(target, "monitoring"), token: token, method: "PUT",
                                                        body: JSONEncoder().encode(MonitoringBody(enabled: enabled)), query: query)
            return nil
        case .bootMode(let id):
            guard target.kind == .dedicated, id > 0 else { throw PanelError.invalidResponse }
            let response: ServiceEnvelope<BootModeBody> = try await send(servicePath(target, "boot-mode"), token: token, method: "PUT",
                body: JSONEncoder().encode(BootModeBody(bootId: id)), query: query)
            guard response.value.bootId == id else { throw PanelError.invalidResponse }
            return nil
        case .start, .stop:
            guard target.kind == .vps else { throw PanelError.invalidResponse }
            route = action == .start ? "start" : "stop"
        case .reboot: route = "reboot"
        }
        let response: ServiceEnvelope<PowerAck> = try await send(servicePath(target, route), token: token, method: "POST", query: query)
        return response.value.identifier
    }
}
