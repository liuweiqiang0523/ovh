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
    struct RescueApproval: Identifiable {
        let id = UUID()
        let target: ServiceTarget
        let accountLabel: String
        let action: ServiceRescueAction
        let status: ServiceRescueStatus
        let destinationBoot: Int64
        let exitReview: ExitReview?
    }
    struct ExitReview: Equatable {
        let current, disk: RescueExitBootCatalog.Boot
    }
    @Published private(set) var rescue = DashboardSection<ServiceRescueStatus>()
    @Published private(set) var rescueExitCatalog = DashboardSection<RescueExitBootCatalog>()
    @Published private(set) var isLoadingRescue = false
    @Published private(set) var rescuePreflightMessage: String?
    @Published private var rescueApprovalID: UUID?
    private var rescuePreflightID: UUID?
    func rescueReceipt(for target: ServiceTarget) -> ServiceReceipt? {
        guard let key = receiptKey(target) else { return nil }
        return try? journal.read(key)
    }
    enum SnapshotNotice: Equatable {
        case accepted(ServiceReceipt.Operation, taskID: String?)
        case changed, preflightFailed(PanelError), uncertain(PanelError)
        case reconciled(ServiceReceipt.Operation, taskID: String?, state: String?)
    }
    struct SnapshotApproval: Identifiable {
        let id = UUID()
        let target: ServiceTarget
        let accountLabel: String
        let action: VPSSnapshotAction
        let snapshot: VPSSnapshot?
    }

    @Published private(set) var snapshot = DashboardSection<VPSSnapshot?>()
    @Published private(set) var automatedBackup = DashboardSection<VPSAutomatedBackup?>()
    @Published private(set) var isLoadingSnapshot = false
    @Published private(set) var isLoadingBackup = false
    @Published private(set) var snapshotNotice: SnapshotNotice?
    @Published private var snapshotApprovalID: UUID?
    private var snapshotPreflightID: UUID?

    private static let storageMessage = "无法读取或保存本机写入回执。请解锁设备并刷新；若仍无法核实，请联系管理员。"

    private func receiptKey(_ target: ServiceTarget) -> ServiceReceiptJournal.Key? {
        guard let api, let origin = PanelAddress.origin(api.address) else { return nil }
        return .init(origin: origin, target: target)
    }

    func snapshotReceiptNotice(for target: ServiceTarget) -> SnapshotNotice? {
        guard let key = receiptKey(target), let receipt = try? journal.read(key) else { return nil }
        if let error = receipt.error { return .uncertain(error) }
        if receipt.responded { return .accepted(receipt.operation, taskID: receipt.taskID) }
        return .uncertain(.receiptOutcomeUnknown)
    }
    struct Approval: Identifiable {
        let id = UUID()
        let target: ServiceTarget
        let accountLabel: String
        let action: ServiceAction
        let bootModeLabel: String?
    }

    enum RenewalPricingState {
        case idle, loading, loaded(ServiceRenewalPricing), failed(PanelError)
    }

    @Published private(set) var renewalPricing: RenewalPricingState = .idle
    private var pricingRead = UUID()

    struct BurstVisit: Identifiable, Equatable {
        let id = UUID()
        fileprivate let target: ServiceTarget
    }

    enum BurstState {
        case idle, loading, loaded(ServiceBurst), failed(PanelError)
    }

    private var burstVisit: BurstVisit?
    @Published private var burst: BurstState = .idle

    func beginBurst(for target: ServiceTarget) -> BurstVisit? {
        guard target.kind == .dedicated, selected == target, summary(target) != nil, services.error == nil else { return nil }
        let visit = BurstVisit(target: target)
        burstVisit = visit
        burst = .idle
        return visit
    }

    func endBurst(_ visit: BurstVisit) {
        guard burstVisit == visit else { return }
        burstVisit = nil
        burst = .idle
    }

    func burstState(for visit: BurstVisit) -> BurstState? {
        burstVisit == visit ? burst : nil
    }

    func loadBurst(_ visit: BurstVisit) async {
        guard burstVisit == visit, !Task.isCancelled, let api else { return }
        if case .loading = burst { return }
        burst = .loading
        defer {
            if burstVisit == visit, case .loading = burst { burst = .idle }
        }
        let result = await attempt { try await api.serviceBurst(visit.target, token: token) }
        // Selection and session resets both clear the visit. Do not expire a newer
        // session or clear its loading state on behalf of a dismissed page.
        guard burstVisit == visit, !Task.isCancelled, !expired(result) else { return }
        switch result {
        case .success(let value): burst = .loaded(value)
        case .failure(let error): burst = .failed(error)
        }
    }

    struct VirtualInterfacesVisit: Identifiable, Equatable {
        let id = UUID()
        fileprivate let target: ServiceTarget
    }

    enum VirtualInterfacesState {
        case idle, loading, loaded(ServiceVirtualInterfaces), failed(PanelError)
    }

    private var virtualInterfacesVisit: VirtualInterfacesVisit?
    @Published private var virtualInterfaces: VirtualInterfacesState = .idle

    func beginVirtualInterfaces(for target: ServiceTarget) -> VirtualInterfacesVisit? {
        guard target.kind == .dedicated, selected == target, summary(target) != nil, services.error == nil else { return nil }
        let visit = VirtualInterfacesVisit(target: target)
        virtualInterfacesVisit = visit
        virtualInterfaces = .idle
        return visit
    }

    func endVirtualInterfaces(_ visit: VirtualInterfacesVisit) {
        guard virtualInterfacesVisit == visit else { return }
        virtualInterfacesVisit = nil
        virtualInterfaces = .idle
    }

    func virtualInterfacesState(for visit: VirtualInterfacesVisit) -> VirtualInterfacesState? {
        virtualInterfacesVisit == visit ? virtualInterfaces : nil
    }

    func loadVirtualInterfaces(_ visit: VirtualInterfacesVisit) async {
        guard virtualInterfacesVisit == visit, !Task.isCancelled, let api else { return }
        if case .loading = virtualInterfaces { return }
        virtualInterfaces = .loading
        defer {
            if virtualInterfacesVisit == visit, case .loading = virtualInterfaces { virtualInterfaces = .idle }
        }
        let result = await attempt { try await api.serviceVirtualInterfaces(visit.target, token: token) }
        // Selection and session resets invalidate the visit before a late reply can publish or expire auth.
        guard virtualInterfacesVisit == visit, !Task.isCancelled, !expired(result) else { return }
        switch result {
        case .success(let value): virtualInterfaces = .loaded(value)
        case .failure(let error): virtualInterfaces = .failed(error)
        }
    }

    struct VPSOptionsVisit: Identifiable, Equatable {
        let id = UUID()
        fileprivate let target: ServiceTarget
    }

    enum VPSOptionsState {
        case idle, loading, loaded(VPSOptions), failed(PanelError)
    }

    private var vpsOptionsVisit: VPSOptionsVisit?
    @Published private var vpsOptions: VPSOptionsState = .idle

    func beginVPSOptions(for target: ServiceTarget) -> VPSOptionsVisit? {
        guard target.kind == .vps, selected == target, summary(target) != nil else { return nil }
        let visit = VPSOptionsVisit(target: target)
        vpsOptionsVisit = visit
        vpsOptions = .idle
        return visit
    }

    func endVPSOptions(_ visit: VPSOptionsVisit) {
        guard vpsOptionsVisit == visit else { return }
        vpsOptionsVisit = nil
        vpsOptions = .idle
    }

    func vpsOptionsState(for visit: VPSOptionsVisit) -> VPSOptionsState? {
        vpsOptionsVisit == visit ? vpsOptions : nil
    }

    func loadVPSOptions(_ visit: VPSOptionsVisit) async {
        guard vpsOptionsVisit == visit, !Task.isCancelled, let api else { return }
        if case .loading = vpsOptions { return }
        vpsOptions = .loading
        defer {
            if vpsOptionsVisit == visit, case .loading = vpsOptions { vpsOptions = .idle }
        }
        let token = self.token
        let result = await attempt { try await api.vpsOptions(visit.target, token: token) }
        // Selection/session resets and dismissal all invalidate the exact visit before expiry or publication.
        guard vpsOptionsVisit == visit, !Task.isCancelled, !expired(result) else { return }
        switch result {
        case .success(let value): vpsOptions = .loaded(value)
        case .failure(let error): vpsOptions = .failed(error)
        }
    }

    enum SecondaryDNSState {
        case idle, loading, loaded(ServiceSecondaryDNS), failed(PanelError)
    }

    @Published private(set) var secondaryDNS: SecondaryDNSState = .idle
    struct SecondaryDNSVisit: Identifiable, Equatable {
        let id = UUID()
        fileprivate let target: ServiceTarget
    }

    private var secondaryDNSVisit: SecondaryDNSVisit?

    enum InterventionHistoryState {
        case idle, loading, loaded(ServiceInterventionHistory), failed(PanelError)
    }

    @Published private(set) var interventionHistory: InterventionHistoryState = .idle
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
    @Published private(set) var isLoadingNetwork = false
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
    private var interventionRead = UUID()
    @Published private var approvalID: UUID?
    private let expire: (PanelError) -> Void

    private let journal: ServiceReceiptJournal

    init(receiptStorage: (any ServiceReceiptStorage)? = nil, expire: @escaping (PanelError) -> Void) {
        journal = ServiceReceiptJournal(storage: receiptStorage ?? MemoryServiceReceiptStorage())
        self.expire = expire
    }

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
        renewalPricing = .idle
        burstVisit = nil
        burst = .idle
        virtualInterfacesVisit = nil
        virtualInterfaces = .idle
        vpsOptionsVisit = nil
        vpsOptions = .idle
        secondaryDNSVisit = nil
        secondaryDNS = .idle
        interventionHistory = .idle
        detail = .init()
        isLoadingDetail = false
        isLoadingNetwork = false
        isLoadingManagement = false
        isLoadingBootModes = false
        managementReady = false
        notice = nil
        approvalID = nil
        snapshot = .init()
        automatedBackup = .init()
        isLoadingSnapshot = false
        isLoadingBackup = false
        snapshotNotice = nil
        rescue = .init()
        rescueExitCatalog = .init()
        isLoadingRescue = false
        rescuePreflightMessage = nil
        invalidateSnapshotReview()
        invalidateRescueReview()
    }

    func invalidateSnapshotReview() {
        snapshotApprovalID = nil
        snapshotPreflightID = nil
    }

    func loadAccounts() async {
        guard let api, !isLoadingAccounts, !isWriting, !Task.isCancelled else { return }
        let generation = session
        isLoadingAccounts = true
        approvalID = nil
        invalidateSnapshotReview()
        invalidateRescueReview()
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
        invalidateSnapshotReview()
        invalidateRescueReview()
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
        guard selected == target, !isWriting, !isLoadingManagement, !isLoadingList, !isLoadingRescue else { return }
        let id = selection
        await reloadList()
        guard selection == id else { return }
        await reloadManagement(target)
        await reloadDetail(target)
    }

    private func reloadManagement(_ target: ServiceTarget) async {
        guard selected == target, !isLoadingManagement, !isLoadingRescue, !Task.isCancelled, let api else { return }
        let id = selection
        let token = self.token
        isLoadingManagement = true
        managementReady = false
        invalidateRescueReview()
        rescue = .init()
        rescueExitCatalog = .init()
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

    func refreshNetwork(_ target: ServiceTarget) async {
        guard target.kind == .dedicated, selected == target, summary(target) != nil,
              !isLoadingNetwork, !isWriting, !Task.isCancelled, let api else { return }
        let id = selection // Changed by service/account switches, close and session reset.
        let token = self.token
        isLoadingNetwork = true
        defer { if selection == id { isLoadingNetwork = false } }
        _ = await read(\.network, id: id) { try await api.serviceNetwork(target, token: token) }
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
            guard selection == id else { return }
            await refreshNetwork(target)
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
        if isLoadingRescue { return "正在核对救援状态。" }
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
            return rescuePendingReason(target) ?? dedicatedRebootBlocker()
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
            if let reason = rescuePendingReason(target) { return reason }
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
        if let reboot = boot.reboot, !Self.dedicatedFinishedStatesLowercased.contains(reboot.status?.lowercased() ?? "") {
            return "最近的重启任务未完成或状态未知，请刷新后核对任务。"
        }
        // boot-state can omit a failed hardReboot lookup. Check the independent task list too.
        return tasksBlocker(requireFailedCount: true)
    }

    private static let finishedStates: Set<String> = ["done", "cancelled", "error"]
    // Dedicated OVH tasks also report these terminal failures. Only "done" is success.
    private static let dedicatedFinishedStates = finishedStates.union(["ovhError", "customerError"])
    private static let dedicatedFinishedStatesLowercased = Set(dedicatedFinishedStates.map { $0.lowercased() })

    private func tasksBlocker(requireFailedCount: Bool) -> String? {
        guard detail.tasks.error == nil, let tasks = detail.tasks.value,
              (tasks.failed ?? (requireFailedCount ? -1 : 0)) == 0,
              tasks.tasks.allSatisfy({ $0.error == nil && !($0.status ?? "").isEmpty && $0.status?.lowercased() != "unknown" }) else {
            return "任务状态不完整，请刷新并核对最近任务。"
        }
        let terminalStates = selected?.kind == .dedicated ? Self.dedicatedFinishedStatesLowercased : Self.finishedStates
        return tasks.tasks.allSatisfy { terminalStates.contains($0.status?.lowercased() ?? "") }
            ? nil : "已有未结束或无法识别的任务。请先核对最近任务，待其结束后刷新。"
    }

    func prepare(_ action: ServiceAction) -> Approval? {
        guard allows(action), let selected, let account = accounts.value?.first(where: { $0.id == selected.accountID }) else { return nil }
        var bootModeLabel: String?
        if case .bootMode(let id) = action, let mode = detail.bootModes.value?.bootModes.first(where: { $0.id == id }) {
            bootModeLabel = [mode.title, mode.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let approval = Approval(target: selected, accountLabel: account.label, action: action, bootModeLabel: bootModeLabel)
        invalidateRescueReview()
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
        invalidateRescueReview()
        rescue = .init()
        rescueExitCatalog = .init()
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

    func invalidateRescueReview() {
        rescueApprovalID = nil
        rescuePreflightID = nil
    }

    private func rescuePendingReason(_ target: ServiceTarget) -> String? {
        guard let key = receiptKey(target) else { return Self.storageMessage }
        do {
            guard let receipt = try journal.read(key), receipt.terminalState == nil else { return nil }
            return "上次救援操作尚未核实。请刷新救援状态，不要重复提交或手动重启。"
        } catch { return Self.storageMessage }
    }

    private struct RescueReadback {
        let status: ServiceRescueStatus
        let boot: ServiceBoot
        let tasks: ServiceTasks
        let catalog: Result<RescueExitBootCatalog, PanelError>?
    }

    private func readRescue(_ target: ServiceTarget, api: PanelAPI, token: String?,
                            includeCatalog: Bool = true, validatingTaskIDs: Bool = false, whileCurrent: () -> Bool) async throws -> RescueReadback {
        let tasks = try await api.serviceTasks(target, token: token, validatingRescueTaskIDs: validatingTaskIDs)
        guard whileCurrent() else { throw CancellationError() }
        let boot = try await api.serviceBoot(target, token: token)
        guard whileCurrent() else { throw CancellationError() }
        let status = try await api.serviceRescue(target, token: token)
        guard whileCurrent(), boot.bootId == status.currentBoot,
              let type = boot.bootType, !["", "unknown", "n/a"].contains(type.lowercased()),
              (type == "rescue") == status.rescueConfigured else { throw PanelError.invalidResponse }
        let catalog: Result<RescueExitBootCatalog, PanelError>?
        if includeCatalog && status.rescueConfigured {
            let result = await attempt { try await api.rescueExitBootCatalog(target, token: token) }
            guard whileCurrent() else { throw CancellationError() }
            if case .failure(let error) = result, error == .invalidSession || error == .setupRequired { throw error }
            catalog = result.flatMap { value in
                value.currentBootId == status.currentBoot && value.currentRescue != nil ? .success(value) : .failure(.invalidResponse)
            }
        } else {
            catalog = nil
        }
        return RescueReadback(status: status, boot: boot, tasks: tasks, catalog: catalog)
    }

    private func applyRescueReadback(_ result: Result<RescueReadback, PanelError>) {
        rescue.apply(result.map(\.status))
        detail.boot.apply(result.map(\.boot))
        detail.tasks.apply(result.map(\.tasks))
        if case .success(let value) = result, let catalog = value.catalog {
            rescueExitCatalog.apply(catalog)
        } else {
            rescueExitCatalog = .init()
        }
    }

    func loadRescue(_ target: ServiceTarget) async {
        guard target.kind == .dedicated, selected == target, !isWriting, !isLoadingRescue, !isLoadingManagement,
              !isLoadingList, !Task.isCancelled, let api else { return }
        let id = selection
        let token = self.token
        invalidateRescueReview()
        approvalID = nil
        isLoadingRescue = true
        defer { if selection == id { isLoadingRescue = false } }
        if services.error != nil { await reloadList() }
        await reconcileRescue(target, selectionID: id, api: api, token: token)
    }

    private func reconcileRescue(_ target: ServiceTarget, selectionID: UUID, api: PanelAPI, token: String?) async {
        guard selection == selectionID, !Task.isCancelled, let key = receiptKey(target) else { return }
        let receipt = try? journal.read(key)
        let result = await attempt {
            try await readRescue(target, api: api, token: token,
                                 validatingTaskIDs: receipt?.taskID != nil) {
                self.selection == selectionID && !Task.isCancelled
            }
        }
        guard selection == selectionID, !Task.isCancelled, !expired(result) else { return }
        applyRescueReadback(result)
        guard case .success(let data) = result, let receipt, receipt.terminalState == nil,
              let taskID = receipt.taskID else { return }
        let matches = data.tasks.tasks.filter { $0.identifier == taskID }
        guard matches.count == 1, let task = matches.first, task.operation == "hardReboot", task.error == nil,
              let state = task.status, Self.dedicatedFinishedStates.contains(state) else { return }
        if state == "done" {
            guard data.status.currentBoot == receipt.destinationBoot,
                  receipt.operation == .rescueEnter
                    ? (data.status.rescueConfigured && receipt.proof?.matches([data.status.rescueMail]) == true)
                    : data.boot.bootType == "harddisk" else { return }
        }
        do { try journal.finish(key, id: receipt.id) { $0?.terminalState = state } }
        catch { rescuePreflightMessage = Self.storageMessage }
    }

    func rescueBlocker(for target: ServiceTarget) -> String? {
        guard target.kind == .dedicated, selected == target else { return "请重新选择独立服务器。" }
        if let reason = commonUnavailableReason() { return reason }
        if let reason = rescuePendingReason(target) { return reason }
        if isLoadingManagement { return "正在读取救援和电源状态。" }
        if summary(target)?.error != nil { return "面板未能读取此服务的状态，请刷新并检查 OVH 账户权限。" }
        guard rescue.error == nil, let status = rescue.value, detail.boot.error == nil,
              status.currentBoot == detail.boot.value?.bootId else { return "请先读取并核对救援状态。" }
        return dedicatedRebootBlocker()
    }

    func rescueDestination(_ action: ServiceRescueAction, for target: ServiceTarget) -> Int64? {
        guard rescueBlocker(for: target) == nil, let status = rescue.value else { return nil }
        switch action {
        case .enter(let id, let email):
            guard ServiceRescueAction.validEmail(email), status.boots.contains(where: { $0.id == id }) else { return nil }
            return id
        case .exit(let id):
            guard rescueExitCatalog.error == nil,
                  exitReview(for: id, status: status, catalog: rescueExitCatalog.value) != nil else { return nil }
            return id
        }
    }

    private func exitReview(for id: Int64, status: ServiceRescueStatus,
                            catalog: RescueExitBootCatalog?) -> ExitReview? {
        guard status.rescueConfigured, let catalog, let current = catalog.currentRescue,
              current.id == status.currentBoot, let disk = catalog.disks.first(where: { $0.id == id }) else { return nil }
        return ExitReview(current: current, disk: disk)
    }

    func prepareRescue(_ action: ServiceRescueAction, for target: ServiceTarget) -> RescueApproval? {
        guard let destination = rescueDestination(action, for: target), let status = rescue.value,
              let account = accounts.value?.first(where: { $0.id == target.accountID }) else { return nil }
        let review: ExitReview?
        if case .exit = action {
            review = exitReview(for: destination, status: status, catalog: rescueExitCatalog.value)
        } else {
            review = nil
        }
        let approval = RescueApproval(target: target, accountLabel: account.label, action: action,
                                      status: status, destinationBoot: destination, exitReview: review)
        approvalID = nil
        rescueApprovalID = approval.id
        rescuePreflightMessage = nil
        return approval
    }

    func cancelRescue(_ approval: RescueApproval) {
        if rescueApprovalID == approval.id { rescueApprovalID = nil }
        if rescuePreflightID == approval.id { rescuePreflightID = nil }
    }

    func canConfirmRescue(_ approval: RescueApproval) -> Bool {
        rescueApprovalID == approval.id && rescue.value == approval.status &&
            rescueDestination(approval.action, for: approval.target) == approval.destinationBoot
    }

    func confirmRescue(_ approval: RescueApproval) async {
        guard canConfirmRescue(approval), !Task.isCancelled, let api, let key = receiptKey(approval.target) else {
            cancelRescue(approval)
            return
        }
        let generation = session
        let id = selection
        let target = approval.target
        let token = self.token
        rescueApprovalID = nil
        rescuePreflightID = approval.id
        isWriting = true
        defer {
            if session == generation { isWriting = false }
            if rescuePreflightID == approval.id { rescuePreflightID = nil }
        }
        let preflight = await attempt {
            try await readRescue(target, api: api, token: token, includeCatalog: approval.exitReview != nil) {
                self.selection == id && self.rescuePreflightID == approval.id && !Task.isCancelled
            }
        }
        guard selection == id, rescuePreflightID == approval.id, !Task.isCancelled, !expired(preflight),
              !isLoadingAccounts, !isLoadingList else { return }
        applyRescueReadback(preflight)
        guard case .success(let data) = preflight else {
            if case .failure(let error) = preflight { rescuePreflightMessage = "无法复核救援状态，未提交。\(error.message)" }
            return
        }
        guard data.status == approval.status else {
            rescuePreflightMessage = "启动配置或救援选项已变化，未提交。请刷新后重新核对。"
            return
        }
        if let reviewed = approval.exitReview {
            guard let result = data.catalog, case .success(let catalog) = result,
                  exitReview(for: approval.destinationBoot, status: data.status, catalog: catalog) == reviewed else {
                rescuePreflightMessage = "无法复核已选硬盘或当前救援启动项，未提交。请重新读取并核对。"
                return
            }
        }
        if let reason = dedicatedRebootBlocker() {
            rescuePreflightMessage = "未提交。\(reason)"
            return
        }
        rescuePreflightID = nil
        var receipt = ServiceReceipt(id: approval.id, operation: .rescueExit, destinationBoot: approval.destinationBoot)
        if case .enter(_, let email) = approval.action {
            receipt = ServiceReceipt(id: approval.id, operation: .rescueEnter,
                                     destinationBoot: approval.destinationBoot, proof: ReceiptProof([email]))
        }
        do { try journal.reserve(receipt, for: key) }
        catch {
            rescuePreflightMessage = "未提交。" + (rescuePendingReason(target) ?? Self.storageMessage)
            return
        }
        rescue = .init()
        rescueExitCatalog = .init()
        detail.boot = .init()
        detail.bootModes = .init()
        detail.tasks = .init()
        let result = await attempt {
            try await api.applyRescue(approval.action, to: target, expectedBoot: approval.status.currentBoot,
                                      destinationBoot: approval.destinationBoot, token: token)
        }
        let saved = (try? journal.finish(key, id: approval.id) { record in
            switch result {
            case .failure(.rescueBootChanged): record = nil
            case .success(let taskID):
                record?.responded = true
                record?.taskID = taskID
            case .failure(let error):
                record?.responded = true
                record?.error = error
            }
        }) == true
        guard session == generation, !expired(result), selection == id, !Task.isCancelled else { return }
        if !saved { rescuePreflightMessage = Self.storageMessage }
        if case .failure(.rateLimited) = result { return }
        if saved, case .failure(.rescueBootChanged) = result { rescuePreflightMessage = PanelError.rescueBootChanged.message }
        await reconcileRescue(target, selectionID: id, api: api, token: token)
    }

    func loadSnapshots(_ target: ServiceTarget) async {
        guard selected == target, target.kind == .vps, !isLoadingSnapshot,
              !isWriting, !Task.isCancelled, let api else { return }
        invalidateSnapshotReview()
        let id = selection
        let token = self.token
        isLoadingSnapshot = true
        defer { if selection == id { isLoadingSnapshot = false } }
        if services.error != nil { await reloadList() }
        guard selection == id, !Task.isCancelled else { return }
        await readSnapshotAndReconcile(target, selectionID: id, api: api, token: token)
    }

    private func readSnapshotAndReconcile(_ target: ServiceTarget, selectionID: UUID, api: PanelAPI, token: String?) async {
        guard selection == selectionID, !Task.isCancelled, let key = receiptKey(target) else { return }
        let receipt = try? journal.read(key)
        var terminalState: String?
        if let taskID = receipt?.taskID {
            let result = await attempt { try await api.vpsSnapshotCreateTask(target, id: taskID, token: token) }
            guard selection == selectionID, !Task.isCancelled, !expired(result) else { return }
            if case .failure(.rateLimited) = result { return }
            if case .success(let task) = result, let state = task.status, Self.finishedStates.contains(state) {
                terminalState = state
            }
        }
        // Read the slot after the task check so a pre-completion read cannot unlock writes.
        let result = await attempt { try await api.vpsSnapshot(target, token: token) }
        guard selection == selectionID, !Task.isCancelled, !expired(result) else { return }
        snapshot.apply(result)
        guard let receipt, receipt.responded, case .success(let current) = result else { return }
        let observed: Bool
        switch receipt.operation {
        case .snapshotCreate:
            // The reviewed slot was empty. Matching a nonempty description is positive
            // evidence of the result, not proof of who created it.
            observed = current.map { receipt.proof?.matches([$0.description ?? ""]) == true } ?? false
        case .snapshotRename:
            observed = current.map {
                receipt.proof?.matches([$0.id, $0.creationDate, $0.description ?? ""]) == true
            } ?? false
        case .rescueEnter, .rescueExit: return
        }
        // A successful create task with an empty readback can still be propagating.
        // For a known task, do not override a pending or unreadable state with a guess.
        if receipt.taskID != nil {
            guard let terminalState, terminalState != "done" || current != nil else { return }
        } else {
            guard observed else { return }
        }
        do {
            guard try journal.finish(key, id: receipt.id, { $0 = nil }) else { return }
            snapshotNotice = .reconciled(receipt.operation, taskID: receipt.taskID, state: terminalState)
        } catch { snapshotNotice = .uncertain(.receiptStorageUnavailable) }
    }

    func clearRenewalPricing(for target: ServiceTarget) {
        guard target.kind == .dedicated, selected == target else { return }
        pricingRead = UUID()
        renewalPricing = .idle
    }

    func loadRenewalPricing(_ target: ServiceTarget) async {
        guard target.kind == .dedicated, selected == target, summary(target) != nil,
              !Task.isCancelled, let api else { return }
        if case .loading = renewalPricing { return }
        let id = selection
        let request = pricingRead
        renewalPricing = .loading
        let result = await attempt { try await api.serviceRenewalPricing(target, token: token) }
        // A dismissed page or stale selection cannot publish a quote or expire a session.
        guard selection == id, pricingRead == request else { return }
        if Task.isCancelled {
            renewalPricing = .idle
            return
        }
        guard !expired(result) else { return }
        switch result {
        case .success(let pricing): renewalPricing = .loaded(pricing)
        case .failure(let error): renewalPricing = .failed(error)
        }
    }

    func beginSecondaryDNS(for target: ServiceTarget) -> SecondaryDNSVisit? {
        guard target.kind == .dedicated, selected == target, summary(target) != nil else { return nil }
        let visit = SecondaryDNSVisit(target: target)
        secondaryDNSVisit = visit
        secondaryDNS = .idle
        return visit
    }

    func endSecondaryDNS(_ visit: SecondaryDNSVisit) {
        guard secondaryDNSVisit == visit else { return }
        secondaryDNSVisit = nil
        secondaryDNS = .idle
    }

    func secondaryDNSState(for visit: SecondaryDNSVisit) -> SecondaryDNSState? {
        secondaryDNSVisit == visit ? secondaryDNS : nil
    }

    func loadSecondaryDNS(_ visit: SecondaryDNSVisit) async {
        // A queued entry, refresh or Retry must already own this exact sheet visit.
        guard secondaryDNSVisit == visit, !Task.isCancelled, let api else { return }
        if case .loading = secondaryDNS { return }
        secondaryDNS = .loading
        defer {
            if secondaryDNSVisit == visit, case .loading = secondaryDNS { secondaryDNS = .idle }
        }
        let result = await attempt { try await api.serviceSecondaryDNS(visit.target, token: token) }
        guard secondaryDNSVisit == visit, !Task.isCancelled, !expired(result) else { return }
        switch result {
        case .success(let dns): secondaryDNS = .loaded(dns)
        case .failure(let error): secondaryDNS = .failed(error)
        }
    }

    func clearInterventions(for target: ServiceTarget) {
        guard target.kind == .dedicated, selected == target else { return }
        interventionRead = UUID()
        interventionHistory = .idle
    }

    func loadInterventions(_ target: ServiceTarget) async {
        guard target.kind == .dedicated, selected == target, summary(target) != nil,
              !Task.isCancelled, let api else { return }
        if case .loading = interventionHistory { return }
        let id = selection
        let request = interventionRead
        interventionHistory = .loading
        let result = await attempt { try await api.serviceInterventions(target, token: token) }
        // Check selection and page generation before handling even an authentication error.
        guard selection == id, interventionRead == request else { return }
        if Task.isCancelled {
            interventionHistory = .idle
            return
        }
        guard !expired(result) else { return }
        switch result {
        case .success(let history): interventionHistory = .loaded(history)
        case .failure(let error): interventionHistory = .failed(error)
        }
    }

    func loadAutomatedBackup(_ target: ServiceTarget) async {
        guard selected == target, target.kind == .vps, !isLoadingBackup,
              !Task.isCancelled, let api else { return }
        let id = selection
        isLoadingBackup = true
        defer { if selection == id { isLoadingBackup = false } }
        let result = await attempt { try await api.vpsAutomatedBackup(target, token: token) }
        guard selection == id, !Task.isCancelled, !expired(result) else { return }
        automatedBackup.apply(result)
    }

    func snapshotBlocker(for target: ServiceTarget) -> String? {
        guard target.kind == .vps, selected == target else { return "请重新选择 VPS。" }
        if let reason = commonUnavailableReason() { return reason }
        if isLoadingSnapshot { return "正在读取快照。" }
        guard let key = receiptKey(target) else { return Self.storageMessage }
        do {
            if try journal.read(key) != nil {
                return "上次快照写入尚未核实。请刷新核对任务或快照结果；不要重试提交。"
            }
        } catch { return Self.storageMessage }
        if snapshot.error != nil || snapshot.value == nil { return "无法确认快照状态，请刷新。" }
        if summary(target)?.lockStatus?.hasPrefix("locked") == true { return "VPS 已被 OVH 锁定。" }
        return nil
    }

    func prepareSnapshot(_ action: VPSSnapshotAction, for target: ServiceTarget) -> SnapshotApproval? {
        guard snapshotBlocker(for: target) == nil, let current = snapshot.value,
              let account = accounts.value?.first(where: { $0.id == target.accountID }) else { return nil }
        switch action {
        case .create: guard current == nil else { return nil }
        case .rename(let description):
            guard let current, !Self.exact(description, current.description ?? "") else { return nil }
        case .delete, .revert: return nil
        }
        let approval = SnapshotApproval(target: target, accountLabel: account.label, action: action, snapshot: current)
        approvalID = nil
        snapshotApprovalID = approval.id
        return approval
    }

    private static func exact(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

    func cancelSnapshot(_ approval: SnapshotApproval) {
        if snapshotApprovalID == approval.id { snapshotApprovalID = nil }
        if snapshotPreflightID == approval.id { snapshotPreflightID = nil }
    }

    func canConfirmSnapshot(_ approval: SnapshotApproval) -> Bool {
        !approval.action.destructive && snapshotApprovalID == approval.id && snapshotBlocker(for: approval.target) == nil
    }

    func confirmSnapshot(_ approval: SnapshotApproval) async {
        guard canConfirmSnapshot(approval), !Task.isCancelled,
              let api, let key = receiptKey(approval.target) else {
            cancelSnapshot(approval)
            return
        }
        let generation = session
        let id = selection
        let target = approval.target
        let token = self.token
        snapshotApprovalID = nil
        approvalID = nil
        snapshotPreflightID = approval.id
        snapshotNotice = nil
        isWriting = true
        defer {
            if session == generation { isWriting = false }
            if snapshotPreflightID == approval.id { snapshotPreflightID = nil }
        }
        // The server mutates the current snapshot, not an immutable snapshot URL.
        // Re-read immediately before writing; the API has no atomic compare-and-swap.
        let preflight = await attempt { try await api.vpsSnapshot(target, token: token) }
        guard selection == id, snapshotPreflightID == approval.id, !Task.isCancelled,
              !isLoadingAccounts, !isLoadingList, !expired(preflight) else { return }
        snapshot.apply(preflight)
        switch preflight {
        case .failure(let error): snapshotNotice = .preflightFailed(error); return
        case .success(let current):
            guard current == approval.snapshot else { snapshotNotice = .changed; return }
        }
        snapshotPreflightID = nil
        let receipt: ServiceReceipt
        let createsSnapshot: Bool
        switch approval.action {
        case .create(let description):
            createsSnapshot = true
            receipt = ServiceReceipt(id: approval.id, operation: .snapshotCreate,
                                     proof: description.isEmpty ? nil : ReceiptProof([description]))
        case .rename(let description):
            guard let previous = approval.snapshot else { return }
            createsSnapshot = false
            receipt = ServiceReceipt(id: approval.id, operation: .snapshotRename,
                                     proof: ReceiptProof([previous.id, previous.creationDate, description]))
        case .delete, .revert: return
        }
        do { try journal.reserve(receipt, for: key) }
        catch ReceiptStorageError.pending { return }
        catch { snapshotNotice = .preflightFailed(.receiptStorageUnavailable); return }
        snapshot = .init()
        if createsSnapshot {
            detail.tasks = .init()
            managementReady = false
        }
        let result = await attempt { try await api.applySnapshotAction(approval.action, to: target, token: token) }
        let outcome: SnapshotNotice
        switch result {
        case .success(let taskID):
            if createsSnapshot { outcome = .accepted(receipt.operation, taskID: taskID) }
            else { outcome = .reconciled(receipt.operation, taskID: nil, state: nil) } // synchronous PUT acknowledgment
        case .failure(let error): outcome = .uncertain(error)
        }
        let saved = (try? journal.finish(key, id: receipt.id) { record in
            switch result {
            case .success(let taskID):
                if createsSnapshot {
                    record?.responded = true
                    record?.taskID = taskID
                } else { record = nil }
            case .failure(let error):
                record?.responded = true
                record?.error = error
            }
        }) == true
        guard session == generation, !expired(result), selection == id else { return }
        snapshotNotice = saved ? outcome : .uncertain(.receiptStorageUnavailable)
        // A failed response may follow an accepted write; never replay it.
        guard !Task.isCancelled else { return }
        if case .failure(.rateLimited) = result { return }
        await readSnapshotAndReconcile(target, selectionID: id, api: api, token: token)
        if createsSnapshot, selection == id, snapshot.value != nil {
            await reloadManagement(target)
        }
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
