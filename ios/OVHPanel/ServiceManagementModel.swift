import Combine
import Foundation

struct ServiceDetailSnapshot {
    var hardware = DashboardSection<ServiceHardware>()
    var billing = DashboardSection<ServiceBilling>()
    var ips = DashboardSection<[ServiceIP]>()
    var interfaces = DashboardSection<ServiceInterfaces>()
    var network = DashboardSection<ServiceNetwork>()
    var boot = DashboardSection<ServiceBoot>()
    var bootModes = DashboardSection<ServiceBootModes>()
    var monitoring = DashboardSection<Bool>()
    var os = DashboardSection<ServiceOS>()
    var tasks = DashboardSection<ServiceTasks>()
}

@MainActor
final class ServiceManagementModel: ObservableObject {
    enum Notice: Equatable { case accepted(ServiceAction, taskID: String?), uncertain(PanelError) }
    struct Approval: Identifiable {
        let id = UUID()
        let target: ServiceTarget
        let accountLabel: String
        let action: ServiceAction
        let bootModeLabel: String?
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
    @Published private(set) var isLoadingManagement = false
    @Published private(set) var isLoadingBootModes = false
    @Published private(set) var managementReady = false
    @Published private(set) var isWriting = false
    @Published private(set) var notice: Notice?

    private var api: PanelAPI?
    private var token: String?
    private var session = UUID()
    private var scope = UUID()
    private var selection = UUID()
    private var bootRead = UUID()
    @Published private var approvalID: UUID?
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
        isLoadingManagement = false
        isLoadingBootModes = false
        managementReady = false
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
        guard !isWriting else { return }
        await reloadManagement(target)
        await reloadDetail(target)
    }

    func refresh(_ target: ServiceTarget) async {
        guard selected == target, !isWriting, !isLoadingManagement, !isLoadingList else { return }
        let id = selection
        await reloadList()
        guard selection == id else { return }
        await reloadManagement(target)
        await reloadDetail(target)
    }

    private func reloadManagement(_ target: ServiceTarget) async {
        guard selected == target, !isLoadingManagement, !Task.isCancelled, let api else { return }
        let id = selection
        let token = self.token
        isLoadingManagement = true
        managementReady = false
        bootRead = UUID()
        isLoadingBootModes = false
        detail.bootModes = .init()
        approvalID = nil
        defer { if selection == id { isLoadingManagement = false } }
        guard await read(\.tasks, id: id, { try await api.serviceTasks(target, token: token) }) else { return }
        if target.kind == .dedicated {
            guard await read(\.boot, id: id, { try await api.serviceBoot(target, token: token) }),
                  await read(\.monitoring, id: id, { try await api.serviceMonitoring(target, token: token) }) else { return }
        }
        managementReady = true
    }

    func loadBootModes(_ target: ServiceTarget) async {
        guard selected == target, target.kind == .dedicated, managementReady, !isLoadingManagement,
              !isLoadingList, !isLoadingBootModes, !isWriting, !Task.isCancelled, let api else { return }
        let id = selection
        let request = UUID()
        bootRead = request
        let token = self.token
        isLoadingBootModes = true
        approvalID = nil
        detail.bootModes = .init()
        defer { if selection == id, bootRead == request { isLoadingBootModes = false } }
        let result = await attempt { try await api.serviceBootModes(target, token: token) }
        guard selection == id, bootRead == request, !Task.isCancelled, !expired(result) else { return }
        detail.bootModes.apply(result)
    }

    private func reloadDetail(_ target: ServiceTarget) async {
        guard selected == target, !isLoadingDetail, !Task.isCancelled, let api else { return }
        let id = selection
        let token = self.token
        isLoadingDetail = true
        defer { if selection == id { isLoadingDetail = false } }
        // Check identity before each request and again after it returns. An ordinary section
        // error leaves other sections available and preserves the previous snapshot.
        guard await read(\.billing, id: id, { try await api.serviceBilling(target, token: token) }),
              await read(\.ips, id: id, { try await api.serviceIPs(target, token: token) }) else { return }
        if target.kind == .dedicated {
            guard await read(\.hardware, id: id, { try await api.serviceHardware(target, token: token) }),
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

    func allows(_ action: ServiceAction) -> Bool { unavailableReason(action) == nil }

    func commonUnavailableReason() -> String? {
        guard api != nil, let target = selected, summary(target) != nil,
              accounts.value?.contains(where: { $0.id == target.accountID }) == true else {
            return "请重新选择账户与服务。"
        }
        if isWriting { return "正在提交操作并核对状态。" }
        if isLoadingAccounts || isLoadingList { return "正在刷新账户或服务列表。" }
        if let error = accounts.error ?? services.error { return "无法验证账户或服务列表。\(error.message) 请刷新。" }
        return nil
    }

    func aliasUnavailableReason() -> String? {
        if let reason = commonUnavailableReason() { return reason }
        if aliases.error != nil || aliases.value == nil { return "无法验证当前面板别名，请刷新。" }
        return nil
    }

    func unavailableReason(_ action: ServiceAction) -> String? {
        if let reason = commonUnavailableReason() { return reason }
        guard let target = selected, let row = summary(target) else { return "请重新选择服务。" }
        if case .alias(let alias) = action {
            if let reason = aliasUnavailableReason() { return reason }
            if !ServiceAction.validAlias(alias) { return "别名须不超过 64 个字符，且不得含控制字符或首尾空白。" }
            return alias == (aliases.value?[row.id] ?? "") ? "别名未改变。" : nil
        }
        if isLoadingManagement { return "正在读取管理状态。" }
        if !managementReady { return "未取得最新管理状态，请刷新。" }
        if row.error != nil { return "面板未能读取此服务的状态，请刷新并检查 OVH 账户权限。" }
        if target.kind == .vps, row.lockStatus?.hasPrefix("locked") == true { return "VPS 已被 OVH 锁定，请在 OVH 控制台查看。" }
        switch action {
        case .reboot where target.kind == .dedicated:
            return dedicatedRebootBlocker()
        case .start, .stop, .reboot:
            guard target.kind == .vps else { return "该操作仅适用于 VPS。" }
            let requiredState = action == .start ? "stopped" : "running"
            guard row.state == requiredState else {
                return "此操作要求 VPS 状态为 \(requiredState)，当前：\(row.state ?? "未知")。请刷新状态。"
            }
            return tasksBlocker(requireFailedCount: false)
        case .monitoring(let enabled):
            guard target.kind == .dedicated else { return "该操作仅适用于独立服务器。" }
            guard detail.monitoring.error == nil, let current = detail.monitoring.value else {
                return "无法验证当前 OVH 监控状态，请刷新。"
            }
            return current == enabled ? "OVH 监控已处于此状态。" : nil
        case .bootMode(let id):
            guard target.kind == .dedicated else { return "该操作仅适用于独立服务器。" }
            guard !isLoadingBootModes, detail.bootModes.error == nil, let modes = detail.bootModes.value,
                  detail.boot.error == nil, let boot = detail.boot.value, let current = boot.bootId, current > 0,
                  modes.currentBootId == current, modes.bootModes.filter(\.active).map(\.id) == [current] else {
                return "无法确认当前启动项，请刷新后重新读取启动选项。"
            }
            if id == current { return "已配置为下次启动项。" }
            guard let mode = modes.bootModes.first(where: { $0.id == id }), id > 0, mode.error == nil,
                  let type = mode.bootType, !["unknown", "n/a", ""].contains(type.lowercased()) else {
                return "此启动项不可用，请重新读取启动选项。"
            }
            if boot.effect == "rebooting" { return "已有重启任务，请等待完成后刷新。" }
            return tasksBlocker(requireFailedCount: true)
        case .alias:
            return nil
        }
    }

    private func dedicatedRebootBlocker() -> String? {
        guard detail.boot.error == nil, let boot = detail.boot.value else { return "无法读取电源与启动状态，请刷新。" }
        if boot.effect == "rebooting" { return "已有重启任务，请等待完成后刷新。" }
        guard ["poweron", "on", "running"].contains(boot.powerState?.lowercased() ?? "") else {
            return "仅在确认已开机时允许重启；当前电源状态：\(boot.powerState ?? "未知")。请刷新。"
        }
        if let reboot = boot.reboot, !Self.finishedStates.contains(reboot.status?.lowercased() ?? "") {
            return "最近的重启任务未完成或状态未知，请刷新后核对任务。"
        }
        // boot-state can omit a failed hardReboot lookup. Check the independent task list too.
        return tasksBlocker(requireFailedCount: true)
    }

    private static let finishedStates: Set<String> = ["done", "cancelled", "error"]

    private func tasksBlocker(requireFailedCount: Bool) -> String? {
        guard detail.tasks.error == nil, let tasks = detail.tasks.value,
              (tasks.failed ?? (requireFailedCount ? -1 : 0)) == 0,
              tasks.tasks.allSatisfy({ $0.error == nil && !($0.status ?? "").isEmpty && $0.status?.lowercased() != "unknown" }) else {
            return "任务状态不完整，请刷新并核对最近任务。"
        }
        return tasks.tasks.allSatisfy { Self.finishedStates.contains($0.status?.lowercased() ?? "") }
            ? nil : "已有未结束或无法识别的任务。请先核对最近任务，待其结束后刷新。"
    }

    func prepare(_ action: ServiceAction) -> Approval? {
        guard allows(action), let selected, let account = accounts.value?.first(where: { $0.id == selected.accountID }) else { return nil }
        var bootModeLabel: String?
        if case .bootMode(let id) = action, let mode = detail.bootModes.value?.bootModes.first(where: { $0.id == id }) {
            bootModeLabel = [mode.title, mode.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let approval = Approval(target: selected, accountLabel: account.label, action: action, bootModeLabel: bootModeLabel)
        approvalID = approval.id
        return approval
    }

    func cancel(_ approval: Approval) {
        if approvalID == approval.id { approvalID = nil }
    }

    func canConfirm(_ approval: Approval) -> Bool {
        approvalID == approval.id && selected == approval.target && allows(approval.action)
    }

    func confirm(_ approval: Approval) async {
        guard canConfirm(approval), !Task.isCancelled, let api else {
            cancel(approval)
            return
        }
        approvalID = nil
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
            case .success(let taskID): notice = .accepted(approval.action, taskID: taskID)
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
                detail.bootModes = .init()
                detail.boot.apply(.failure(.invalidResponse))
                detail.monitoring.apply(.failure(.invalidResponse))
            }
        }
        guard !Task.isCancelled else { return }
        if case .failure(.rateLimited) = result { return }
        await reloadList()
        if selectionID == selection { await reloadManagement(approval.target) }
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
