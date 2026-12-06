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

struct ServiceBilling: Decodable {
    let status, expiration, creation, terminationAction, terminationDate: String?
    let renewalType, terminationScheduled, terminationStateUnknown: Bool?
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

struct ServiceNetwork: Decodable {
    struct Rate: Decodable {
        let text: String?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let bps = try? container.decode(Double.self) {
                if bps >= 1_000_000_000 { text = "\((bps / 1_000_000_000).formatted()) Gbps" }
                else if bps >= 1_000_000 { text = "\((bps / 1_000_000).formatted()) Mbps" }
                else { text = "\(bps.formatted()) bps" }
            } else {
                let quantity = try container.decode(ServiceHardware.Quantity.self)
                text = quantity.text ?? quantity.value.map { $0.formatted() }
            }
        }
    }
    struct Bandwidth: Decodable {
        let OvhToInternet, InternetToOvh, OvhToOvh: Rate?
        let type: String?
    }
    struct Route: Decodable { let ip, gateway, network: String? }
    struct Routing: Decodable { let ipv4, ipv6: Route? }
    let bandwidth: Bandwidth?
    let connection: Rate?
    let routing: Routing?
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
                body: encoder.encode(DescriptionBody(description: description.isEmpty ? nil : description)), query: query)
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
        let result: TaskEnvelope = try await serviceRead(target, "tasks/\(id)", token: token)
        guard result.task.identifier == id, result.task.operation == "createSnapshot" else {
            throw PanelError.invalidResponse
        }
        return result.task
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
    func serviceMonitoring(_ target: ServiceTarget, token: String?) async throws -> Bool {
        let result: MonitoringEnvelope = try await serviceRead(target, "monitoring", token: token)
        return result.monitoring
    }
    func serviceOS(_ target: ServiceTarget, token: String?) async throws -> ServiceOS {
        try await serviceRead(target, "current-os", token: token)
    }
    func serviceTasks(_ target: ServiceTarget, token: String?) async throws -> ServiceTasks {
        try await serviceRead(target, "tasks", token: token)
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
