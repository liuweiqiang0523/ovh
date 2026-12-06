import Combine
import Foundation

struct ServiceDetailSnapshot {
    var hardware = DashboardSection<ServiceHardware>()
    var billing = DashboardSection<ServiceBilling>()
    var ips = DashboardSection<[ServiceIP]>()
    var interfaces = DashboardSection<ServiceInterfaces>()
    var network = DashboardSection<ServiceNetwork>()
    var boot = DashboardSection<ServiceBoot>()
    var monitoring = DashboardSection<Bool>()
    var os = DashboardSection<ServiceOS>()
    var tasks = DashboardSection<ServiceTasks>()
}

@MainActor
final class ServiceManagementModel: ObservableObject {
    enum Notice: Equatable { case accepted, uncertain(PanelError) }
    struct Approval: Identifiable {
        let id = UUID()
        let target: ServiceTarget
        let accountLabel: String
        let action: ServiceAction
    }

    @Published private(set) var accounts = DashboardSection<[PanelAccount]>()
    @Published private(set) var services = DashboardSection<[ManagedService]>()
    @Published private(set) var aliases = DashboardSection<[String: String]>()
    @Published private(set) var detail = ServiceDetailSnapshot()
    @Published private(set) var accountID: String?
    @Published private(set) var kind: ServiceKind = .dedicated
    @Published private(set) var selected: ServiceTarget?
    @Published private(set) var isLoadingAccounts = false
    @Published private(set) var isLoadingList = false
    @Published private(set) var isLoadingDetail = false
    @Published private(set) var isWriting = false
    @Published private(set) var notice: Notice?

    private var api: PanelAPI?
    private var token: String?
    private var session = UUID()
    private var scope = UUID()
    private var selection = UUID()
    private var approvalID: UUID?
    private let expire: (PanelError) -> Void

    init(expire: @escaping (PanelError) -> Void) { self.expire = expire }

    func connect(_ api: PanelAPI, token: String?) {
        reset()
        self.api = api
        self.token = token
    }

    func reset() {
        session = UUID()
        api = nil
        token = nil
        accounts = .init()
        accountID = nil
        kind = .dedicated
        isLoadingAccounts = false
        isWriting = false
        clearScope()
    }

    private func clearScope() {
        scope = UUID()
        services = .init()
        aliases = .init()
        isLoadingList = false
        clearSelection()
    }

    private func clearSelection() {
        selection = UUID()
        selected = nil
        detail = .init()
        isLoadingDetail = false
        notice = nil
        approvalID = nil
    }

    func loadAccounts() async {
        guard let api, !isLoadingAccounts, !isWriting, !Task.isCancelled else { return }
        let generation = session
        isLoadingAccounts = true
        approvalID = nil
        defer { if session == generation { isLoadingAccounts = false } }
        let result = await attempt { try await api.accounts(token) }
        guard session == generation, !Task.isCancelled, !expired(result) else { return }
        accounts.apply(result)
        guard case .success(let values) = result else { return }
        let available = values.filter { QueueAction.allowsID($0.id) }
        let candidate = available.first { $0.id == accountID } ?? available.first { $0.isDefault == true } ?? available.first
        if let candidate { await select(accountID: candidate.id, kind: kind) }
        else {
            accountID = nil
            clearScope()
        }
    }

    func select(accountID: String, kind: ServiceKind) async {
        guard !Task.isCancelled, accounts.error == nil, accounts.value?.contains(where: { $0.id == accountID }) == true,
              QueueAction.allowsID(accountID) else { return }
        if self.accountID != accountID || self.kind != kind {
            clearScope()
            self.accountID = accountID
            self.kind = kind
        }
        await reloadList()
    }

    func reloadList() async {
        guard let api, let accountID, !isLoadingList, !Task.isCancelled else { return }
        let scopeID = scope
        let kind = self.kind
        let token = self.token
        isLoadingList = true
        approvalID = nil
        defer { if scope == scopeID { isLoadingList = false } }
        let result = await attempt { try await api.ownedServices(kind, accountID: accountID, token: token) }
        guard scope == scopeID, !Task.isCancelled, !expired(result) else { return }
        services.apply(result)
        if let selected, case .success(let rows) = result, !rows.contains(where: { $0.id == selected.name }) { clearSelection() }
        let names = await attempt { try await api.serviceAliases(accountID: accountID, token: token) }
        guard scope == scopeID, !Task.isCancelled, !expired(names) else { return }
        aliases.apply(names)
    }

    func target(for name: String) -> ServiceTarget? {
        guard let accountID, ServiceTarget.allowsName(name), services.value?.contains(where: { $0.id == name }) == true else { return nil }
        return ServiceTarget(accountID: accountID, kind: kind, name: name)
    }

    func summary(_ target: ServiceTarget) -> ManagedService? {
        guard self.target(for: target.name) == target else { return nil }
        return services.value?.first { $0.id == target.name }
    }

    func displayName(_ row: ManagedService) -> String {
        [aliases.value?[row.id], row.displayName, row.name].compactMap { $0 }.first { !$0.isEmpty } ?? row.id
    }

    func close(_ target: ServiceTarget) {
        if selected == target { clearSelection() }
    }

    func open(_ target: ServiceTarget) async {
        guard summary(target) != nil, !Task.isCancelled else { return }
        if selected != target {
            clearSelection()
            selected = target
        }
        await reloadDetail(target)
    }

    func refresh(_ target: ServiceTarget) async {
        guard selected == target, !isWriting else { return }
        await reloadList()
        await reloadDetail(target)
    }

    private func reloadDetail(_ target: ServiceTarget) async {
        guard selected == target, !isLoadingDetail, !Task.isCancelled, let api else { return }
        let id = selection
        let token = self.token
        isLoadingDetail = true
        approvalID = nil
        defer { if selection == id { isLoadingDetail = false } }
        // Check identity before each request and again after it returns. An ordinary section
        // error leaves other sections available and preserves the previous snapshot.
        guard await read(\.billing, id: id, { try await api.serviceBilling(target, token: token) }),
              await read(\.ips, id: id, { try await api.serviceIPs(target, token: token) }),
              await read(\.tasks, id: id, { try await api.serviceTasks(target, token: token) }) else { return }
        if target.kind == .dedicated {
            guard await read(\.boot, id: id, { try await api.serviceBoot(target, token: token) }),
                  await read(\.monitoring, id: id, { try await api.serviceMonitoring(target, token: token) }),
                  await read(\.hardware, id: id, { try await api.serviceHardware(target, token: token) }),
                  await read(\.interfaces, id: id, { try await api.serviceInterfaces(target, token: token) }) else { return }
            _ = await read(\.network, id: id) { try await api.serviceNetwork(target, token: token) }
        } else {
            _ = await read(\.os, id: id) { try await api.serviceOS(target, token: token) }
        }
    }

    private func read<Value>(_ key: WritableKeyPath<ServiceDetailSnapshot, DashboardSection<Value>>, id: UUID,
                             _ fetch: () async throws -> Value) async -> Bool {
        guard selection == id, !Task.isCancelled else { return false }
        let result = await attempt(fetch)
        guard selection == id, !Task.isCancelled, !expired(result) else { return false }
        detail[keyPath: key].apply(result)
        return true
    }

    func allows(_ action: ServiceAction) -> Bool {
        guard api != nil, let target = selected, let row = summary(target),
              !isWriting, !isLoadingAccounts, !isLoadingList, !isLoadingDetail,
              accounts.error == nil, services.error == nil else { return false }
        if case .alias(let alias) = action {
            return aliases.error == nil && aliases.value != nil && alias.count <= 64 &&
                alias == alias.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !alias.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) && alias != (aliases.value?[row.id] ?? "")
        }
        guard row.error == nil else { return false }
        if target.kind == .vps, let lock = row.lockStatus, lock.hasPrefix("locked") { return false }
        switch action {
        case .reboot:
            if target.kind == .vps { return row.state == "running" && vpsTasksAllowPower }
            let boot = detail.boot.value
            return detail.boot.error == nil && boot?.effect != "rebooting" &&
                ["poweron", "on", "running"].contains(boot?.powerState?.lowercased() ?? "") &&
                !["todo", "doing", "init"].contains(boot?.reboot?.status?.lowercased() ?? "")
        case .start: return target.kind == .vps && row.state == "stopped" && vpsTasksAllowPower
        case .stop: return target.kind == .vps && row.state == "running" && vpsTasksAllowPower
        case .monitoring(let enabled):
            return target.kind == .dedicated && detail.monitoring.error == nil && detail.monitoring.value == !enabled
        case .alias: return false
        }
    }

    private var vpsTasksAllowPower: Bool {
        guard detail.tasks.error == nil, let tasks = detail.tasks.value, (tasks.failed ?? 0) == 0 else { return false }
        return tasks.tasks.allSatisfy {
            $0.error == nil && ["done", "cancelled", "error"].contains($0.status?.lowercased() ?? "")
        }
    }

    func prepare(_ action: ServiceAction) -> Approval? {
        guard allows(action), let selected, let account = accounts.value?.first(where: { $0.id == selected.accountID }) else { return nil }
        let approval = Approval(target: selected, accountLabel: account.label, action: action)
        approvalID = approval.id
        return approval
    }

    func cancel(_ approval: Approval) {
        if approvalID == approval.id { approvalID = nil }
    }

    func confirm(_ approval: Approval) async {
        guard approvalID == approval.id else { return }
        approvalID = nil
        guard selected == approval.target, allows(approval.action), !Task.isCancelled, let api else { return }
        let generation = session
        let selectionID = selection
        let scopeID = scope
        isWriting = true
        notice = nil
        defer { if session == generation { isWriting = false } }
        let result = await attempt { try await api.applyServiceAction(approval.action, to: approval.target, token: token) }
        guard session == generation, !expired(result) else { return }
        if selectionID == selection {
            switch result {
            case .success: notice = .accepted
            case .failure(let error): notice = .uncertain(error)
            }
        }
        // Both a receipt and a transport failure can follow a state change. Never replay.
        // Mark prior data stale first, including when the readback cannot complete.
        guard scopeID == scope else { return }
        if case .alias = approval.action { aliases.apply(.failure(.invalidResponse)) }
        else { services.apply(.failure(.invalidResponse)) }
        if selectionID == selection {
            detail.tasks.apply(.failure(.invalidResponse))
            if approval.target.kind == .dedicated {
                detail.boot.apply(.failure(.invalidResponse))
                detail.monitoring.apply(.failure(.invalidResponse))
            }
        }
        guard !Task.isCancelled else { return }
        if case .failure(.rateLimited) = result { return }
        await reloadList()
        if selectionID == selection { await reloadDetail(approval.target) }
    }

    private func expired<T>(_ result: Result<T, PanelError>) -> Bool {
        if case .failure(let error) = result, error == .invalidSession || error == .setupRequired {
            reset()
            expire(error)
            return true
        }
        return false
    }

    private func attempt<Value>(_ fetch: () async throws -> Value) async -> Result<Value, PanelError> {
        do { return .success(try await fetch()) }
        catch { return .failure(error as? PanelError ?? .invalidResponse) }
    }
}
