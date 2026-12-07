import Combine
import Foundation

struct DashboardSection<Value> {
    private(set) var value: Value?
    private(set) var updatedAt: Date?
    private(set) var error: PanelError?

    mutating func apply(_ result: Result<Value, PanelError>) {
        switch result {
        case .success(let value):
            self.value = value
            updatedAt = Date()
            error = nil
        case .failure(let error):
            self.error = error
        }
    }
}

@MainActor
final class DashboardModel: ObservableObject {
    enum Access { case unconfigured, checking, setupRequired, loginRequired, ready }
    @Published private(set) var access: Access = .unconfigured
    @Published private(set) var connectionError: PanelError?
    @Published private(set) var isConnecting = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var monitor = DashboardSection<MonitorStatus>()
    @Published private(set) var subscriptions = DashboardSection<[Subscription]>()
    @Published private(set) var queue = DashboardSection<[QueueTask]>()
    @Published private(set) var timings = DashboardSection<QueueTimings>()
    @Published private(set) var isReadingTimings = false
    private var timingReadID = UUID()
    @Published private(set) var catalog = DashboardSection<Catalog>()
    enum ReadScope: Equatable { case all, stock, queue, monitoring, creation, accounts, history, logs, vps, vpsEngine, vpsModels(String), vpsHistory(String) }
    enum QueueNotice: Equatable { case saved, created(Int), uncertain(PanelError) }
    struct QueueApproval: Identifiable {
        fileprivate(set) var id = UUID()
        let task: QueueTask
        let action: QueueAction
    }

    struct CreationApproval: Identifiable {
        let id = UUID()
        let payload: QueueDraft.Payload
    }
    enum MonitorNotice: Equatable { case saved(pausedTasks: Int, heldTasks: Int), uncertain(PanelError) }
    struct MonitorApproval: Identifiable {
        let id = UUID()
        let subscription: Subscription.Identity
        let paused: Bool
    }
    @Published private(set) var monitorNotice: MonitorNotice?
    @Published private(set) var isChangingMonitor = false
    @Published private(set) var logs = DashboardSection<[PanelLog]>()
    @Published private(set) var vpsStatus = DashboardSection<MonitorStatus>()
    @Published private(set) var vpsSubscriptions = DashboardSection<[VPSSubscription]>()
    @Published private(set) var vpsCatalogs: [String: DashboardSection<[VPSModel]>] = [:]
    @Published private(set) var vpsHistories: [String: DashboardSection<[VPSHistory]>] = [:]
    @Published private(set) var vpsCheck = DashboardSection<VPSCheck>()
    @Published private(set) var vpsCheckPlan: String?
    @Published private(set) var vpsCheckSubsidiary: String?
    @Published private(set) var watchNoticeIsLogs = false
    @Published private(set) var isChangingWatch = false
    @Published private(set) var watchNotice: WatchNotice?
    @Published private(set) var watchApproval: WatchApproval?
    enum WatchNotice { case saved, retired, uncertain(PanelError) }
    struct WatchApproval: Identifiable {
        let id = UUID()
        let change: WatchChange
    }
    var isMutating: Bool { isChangingQueue || isChangingMonitor || isChangingWatch || management.isWriting }
    private let receiptStorage: (any ServiceReceiptStorage)?
    init(receiptStorage: (any ServiceReceiptStorage)? = nil) { self.receiptStorage = receiptStorage }

    private(set) lazy var management = ServiceManagementModel(receiptStorage: receiptStorage) { [weak self] error in
        _ = self?.invalidateSession(for: error)
    }
    private(set) lazy var support = SupportModel { [weak self] error in
        _ = self?.invalidateSession(for: error)
    }
    private(set) lazy var inventory = AccountInventoryModel { [weak self] error in
        _ = self?.invalidateSession(for: error)
    }
    @Published private(set) var history = DashboardSection<[PurchaseRecord]>()
    @Published private(set) var orders = DashboardSection<OrderList>()
    @Published private(set) var ordersAccountID: String?
    @Published private(set) var isReadingOrders = false
    private var orderReadID = UUID()
    @Published private(set) var accounts = DashboardSection<[PanelAccount]>()
    @Published private(set) var isChangingQueue = false
    @Published private(set) var queueNotice: QueueNotice?
    @Published private(set) var sessionID = UUID()
    private var approvalID: UUID?
    private var api: PanelAPI?
    private var token: String?
    var signedIn: Bool { token != nil }

    func disconnect() {
        resetSession()
        api = nil
        connectionError = nil
        access = .unconfigured
    }

    func connect(_ api: PanelAPI) async {
        // SwiftUI may cancel an address task before it is first scheduled.
        guard !Task.isCancelled else { return }
        resetSession()
        self.api = api
        access = .checking
        connectionError = nil
        isConnecting = true
        let generation = sessionID
        let result = await attempt { try await api.authStatus() }
        guard generation == sessionID else { return }
        isConnecting = false
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let status):
            if status.setupRequired { access = .setupRequired }
            else if status.authEnabled { access = .loginRequired }
            else {
                management.connect(api, token: nil)
                support.connect(api, token: nil)
                inventory.connect(api, token: nil)
                access = .ready
                await refresh()
            }
        case .failure(let error): connectionError = error
        }
    }

    func recheckConnection(expectedSession: UUID) async {
        guard expectedSession == sessionID, access != .ready, !isConnecting, let api else { return }
        await connect(api)
    }

    func signIn(username: String, password: String) async {
        guard !Task.isCancelled, access == .loginRequired, !isConnecting, let api else { return }
        isConnecting = true
        connectionError = nil
        let generation = sessionID
        let result = await attempt { try await api.signIn(username: username, password: password) }
        guard generation == sessionID else { return }
        isConnecting = false
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let token):
            self.token = token
            management.connect(api, token: token)
            support.connect(api, token: token)
            inventory.connect(api, token: token)
            access = .ready
            await refresh()
        case .failure(.setupRequired): access = .setupRequired
        case .failure(let error): connectionError = error
        }
    }

    func signOut() {
        resetSession()
        connectionError = nil
        access = api == nil ? .unconfigured : .loginRequired
    }

    func refresh(_ scope: ReadScope = .all) async {
        guard access == .ready, !isRefreshing, !isMutating, let api else { return }
        let generation = sessionID
        let token = self.token
        connectionError = nil
        isRefreshing = true
        defer { if generation == sessionID { isRefreshing = false } }
        approvalID = nil
        watchApproval = nil
        if scope == .all || scope == .queue {
            queueNotice = nil
        }
        if scope == .all || scope == .monitoring {
            monitorNotice = nil
            guard await load(\.monitor, generation: generation, { try await api.monitor(token) }),
                  await load(\.subscriptions, generation: generation, { try await api.subscriptions(token) }) else { return }
        }
        if scope == .all || scope == .queue {
            guard await load(\.queue, generation: generation, { try await api.queue(token) }) else { return }
            if scope == .queue {
                guard await load(\.history, generation: generation, { try await api.history(token) }) else { return }
            }
            // All timing reads share the same supersession and session checks.
            await readTimings()
            guard generation == sessionID, !Task.isCancelled else { return }
        }
        if scope == .logs {
            _ = await load(\.logs, generation: generation) { try await api.logs(token) }
        }
        if scope == .vps || scope == .vpsEngine {
            guard await load(\.vpsStatus, generation: generation, { try await api.vpsStatus(token) }) else { return }
            if scope == .vps {
                _ = await load(\.vpsSubscriptions, generation: generation) { try await api.vpsSubscriptions(token) }
            }
        }
        switch scope {
        case .vpsModels(let subsidiary):
            await loadVPSDetail(\.vpsCatalogs, key: subsidiary, generation: generation) { try await api.vpsModels(subsidiary, token: token) }
        case .vpsHistory(let id):
            await loadVPSDetail(\.vpsHistories, key: id, generation: generation) { try await api.vpsHistory(id, token: token) }
        default: break
        }
        if scope == .history {
            _ = await load(\.history, generation: generation) { try await api.history(token) }
        }
        if scope == .accounts {
            _ = await load(\.accounts, generation: generation) { try await api.accounts(token) }
        }
        if scope == .creation {
            guard await load(\.accounts, generation: generation, { try await api.accounts(token) }),
                  await load(\.queue, generation: generation, { try await api.queue(token) }) else { return }
        }
        if scope == .all || scope == .stock {
            _ = await load(\.catalog, generation: generation) { try await api.catalog(token) }
        }
    }

    func refreshOnEntry(_ scope: ReadScope) async {
        let generation = sessionID
        while (isRefreshing || isMutating) && generation == sessionID {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
        }
        guard generation == sessionID, !Task.isCancelled, connectionError != .rateLimited else { return }
        await refresh(scope)
    }

    func pollWatch(_ scope: ReadScope, seconds: UInt64) async {
        let generation = sessionID
        while !Task.isCancelled && generation == sessionID && access == .ready {
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard generation == sessionID, !Task.isCancelled else { return }
            if watchApproval == nil && approvalID == nil && connectionError != .rateLimited { await refresh(scope) }
        }
    }

    private func loadVPSDetail<Value>(_ sections: ReferenceWritableKeyPath<DashboardModel, [String: DashboardSection<Value>]>,
                                      key: String, generation: UUID, fetch: () async throws -> Value) async {
        guard !Task.isCancelled else { return }
        let result = await attempt(fetch)
        guard generation == sessionID, !Task.isCancelled else { return }
        if case .failure(let error) = result {
            if invalidateSession(for: error) { return }
            if error == .rateLimited { connectionError = error }
        }
        self[keyPath: sections][key, default: .init()].apply(result)
    }

    var canManageWatch: Bool { access == .ready && !isRefreshing && !isMutating && connectionError == nil }

    func prepareWatch(_ change: WatchChange) -> WatchApproval? {
        guard canManageWatch else { return nil }
        let subs = vpsSubscriptions.error == nil ? vpsSubscriptions.value : nil
        let engine = vpsStatus.error == nil ? vpsStatus.value : nil
        switch change {
        case .clearLogs:
            guard logs.error == nil, logs.value?.isEmpty == false else { return nil }
        case .clearVPS:
            guard subs?.isEmpty == false else { return nil }
        case .deleteVPS(let id):
            guard QueueAction.allowsID(id), subs?.contains(where: { $0.id == id }) == true else { return nil }
        case .vpsRunning(let running):
            guard let engine, engine.running != running else { return nil }
        case .vpsInterval(let seconds):
            guard let engine, engine.checkInterval != seconds, VPSConfig.intervalValid(seconds) else { return nil }
        case .checkVPS(let plan, let subsidiary):
            guard QueueAction.allowsID(plan), VPSConfig.region(subsidiary) != nil else { return nil }
        case .saveVPS(let id, let plan, let config):
            guard let subs, config.valid, QueueAction.allowsID(plan),
                  !subs.contains(where: { $0.id != id && $0.planCode == plan && $0.ovhSubsidiary.uppercased() == config.ovhSubsidiary }) else { return nil }
            if let id {
                guard QueueAction.allowsID(id), subs.contains(where: { $0.id == id && $0.planCode == plan }) else { return nil }
            }
            if config.autoOrder {
                guard accounts.error == nil, let account = accounts.value?.first(where: { $0.id == config.autoOrderAccountId }),
                      VPSConfig.region(account.zone.uppercased()) == VPSConfig.region(config.ovhSubsidiary) else { return nil }
            }
        }
        approvalID = nil
        let approval = WatchApproval(change: change)
        watchApproval = approval
        return approval
    }

    func cancelWatch(_ approval: WatchApproval) {
        if watchApproval?.id == approval.id { watchApproval = nil }
    }

    @discardableResult
    func confirmWatch(_ approval: WatchApproval) async -> Bool {
        guard watchApproval?.id == approval.id else { return false }
        watchApproval = nil
        guard canManageWatch, !Task.isCancelled, let api else { return false }
        approvalID = nil
        let generation = sessionID
        let token = self.token
        isChangingWatch = true
        watchNotice = nil
        if case .clearLogs = approval.change { watchNoticeIsLogs = true } else { watchNoticeIsLogs = false }
        defer { if generation == sessionID { isChangingWatch = false } }
        if case .checkVPS(let plan, let subsidiary) = approval.change {
            vpsCheckPlan = plan
            vpsCheckSubsidiary = subsidiary
            vpsCheck = .init()
            _ = await load(\.vpsCheck, generation: generation) { try await api.checkVPS(plan: plan, subsidiary: subsidiary, token: token) }
            return false
        }
        let result = await attempt { try await api.changeWatch(approval.change, token: token) }
        guard generation == sessionID else { return false }
        let staleError: PanelError
        switch result {
        case .success(let retired):
            watchNotice = retired ? .retired : .saved
            staleError = .offline
        case .failure(let error):
            if invalidateSession(for: error) { return false }
            watchNotice = .uncertain(error)
            staleError = error
        }
        switch approval.change {
        case .clearLogs: logs.apply(.failure(staleError))
        default:
            vpsStatus.apply(.failure(staleError))
            vpsSubscriptions.apply(.failure(staleError))
            if case .clearVPS = approval.change { vpsHistories.removeAll() }
            if case .deleteVPS(let id) = approval.change { vpsHistories[id] = nil }
        }
        if staleError == .rateLimited { connectionError = staleError; return false }
        switch approval.change {
        case .clearLogs: _ = await load(\.logs, generation: generation) { try await api.logs(token) }
        default:
            guard await load(\.vpsStatus, generation: generation, { try await api.vpsStatus(token) }) else { return false }
            _ = await load(\.vpsSubscriptions, generation: generation) { try await api.vpsSubscriptions(token) }
        }
        guard generation == sessionID, case .success = result else { return false }
        return true
    }

    func readOrders(accountID: String) async {
        guard access == .ready, let api, accounts.error == nil,
              accounts.value?.contains(where: { $0.id == accountID }) == true else { return }
        let session = sessionID
        let request = UUID()
        orderReadID = request
        if ordersAccountID != accountID { orders = .init() }
        ordersAccountID = accountID
        isReadingOrders = true
        defer { if session == sessionID && request == orderReadID { isReadingOrders = false } }
        let result = await attempt { try await api.orders(accountID: accountID, token: token) }
        guard session == sessionID, request == orderReadID, !Task.isCancelled else { return }
        if case .failure(let error) = result, invalidateSession(for: error) { return }
        orders.apply(result)
    }

    /// Read-only timing refresh. A newer request supersedes an older one, and a
    /// result that arrives after a session change is discarded.
    func readTimings() async {
        guard access == .ready, let api, connectionError != .rateLimited else { return }
        let session = sessionID
        let request = UUID()
        timingReadID = request
        isReadingTimings = true
        defer { if session == sessionID && request == timingReadID { isReadingTimings = false } }
        let result = await attempt { try await api.timings(token) }
        guard session == sessionID, request == timingReadID, !Task.isCancelled else { return }
        if case .failure(let error) = result {
            if invalidateSession(for: error) { return }
            if error == .rateLimited { connectionError = error }
        }
        timings.apply(result)
    }

    var canManageMonitor: Bool {
        access == .ready && !isRefreshing && !isMutating && connectionError == nil && subscriptions.error == nil
    }

    func prepareMonitorToggle(_ id: Subscription.Identity) -> MonitorApproval? {
        let matches = subscriptions.value?.filter { $0.id == id }
        guard canManageMonitor, QueueAction.allowsID(id.planCode), id.options.allSatisfy({ !$0.isEmpty && !$0.contains(",") }),
              let matches, matches.count == 1 else { return nil }
        watchApproval = nil
        let approval = MonitorApproval(subscription: id, paused: matches[0].paused != true)
        approvalID = approval.id
        return approval
    }

    func cancelMonitorToggle(_ approval: MonitorApproval) {
        if approvalID == approval.id { approvalID = nil }
    }

    func confirmMonitorToggle(_ approval: MonitorApproval) async {
        guard approvalID == approval.id else { return }
        approvalID = nil
        guard canManageMonitor, !Task.isCancelled, let api else { return }
        let session = sessionID
        let token = self.token
        isChangingMonitor = true
        monitorNotice = nil
        queueNotice = nil
        defer { if session == sessionID { isChangingMonitor = false } }
        let result = await attempt { try await api.setMonitorPaused(approval.subscription, paused: approval.paused, token: token) }
        guard session == sessionID else { return }
        switch result {
        case .success(let receipt):
            monitorNotice = .saved(pausedTasks: receipt.pausedTasks, heldTasks: receipt.heldTaskIds?.count ?? 0)
        case .failure(let error):
            if invalidateSession(for: error) { return }
            monitorNotice = .uncertain(error)
            if error == .rateLimited {
                subscriptions.apply(.failure(error))
                queue.apply(.failure(error))
                connectionError = error
                return
            }
        }
        // Pause can change the queue even when the subscription save fails.
        subscriptions.apply(.failure(.offline))
        queue.apply(.failure(.offline))
        guard await load(\.subscriptions, generation: session, { try await api.subscriptions(token) }) else { return }
        _ = await load(\.queue, generation: session) { try await api.queue(token) }
    }

    var canManageQueue: Bool {
        access == .ready && !isRefreshing && !isMutating && queue.error == nil && connectionError == nil
    }

    func prepare(_ action: QueueAction, for id: String) -> QueueApproval? {
        guard canManageQueue, let task = queue.value?.first(where: { $0.id == id }), action.allowed(for: task) else { return nil }
        watchApproval = nil
        let approval = QueueApproval(task: task, action: action)
        approvalID = approval.id
        return approval
    }

    func cancel(_ approval: QueueApproval) {
        if approvalID == approval.id { approvalID = nil }
    }

    var canCreateQueue: Bool {
        canManageQueue && queue.value != nil && accounts.error == nil && accounts.value != nil
    }

    func prepareCreation(_ payload: QueueDraft.Payload) -> CreationApproval? {
        guard canCreateQueue, let accounts = accounts.value,
              Set(payload.account_ids).isSubset(of: Set(accounts.map(\.id))) else { return nil }
        watchApproval = nil
        let approval = CreationApproval(payload: payload)
        approvalID = approval.id
        return approval
    }

    func cancelCreation(_ approval: CreationApproval) {
        if approvalID == approval.id { approvalID = nil }
    }

    func confirmCreation(_ approval: CreationApproval) async {
        guard canCreateQueue else { cancelCreation(approval); return }
        await mutateQueue(approval.id) { api, token in
            .created(try await api.createQueue(approval.payload, token: token))
        }
    }

    func confirm(_ approval: QueueApproval) async {
        await mutateQueue(approval.id) { api, token in
            try await api.changeQueue(approval.task, action: approval.action, token: token)
            return .saved
        }
    }

    private func mutateQueue(_ id: UUID, write: (PanelAPI, String?) async throws -> QueueNotice) async {
        guard approvalID == id else { return }
        approvalID = nil
        guard canManageQueue, !Task.isCancelled, let api else { return }
        let generation = sessionID
        let token = self.token
        isChangingQueue = true
        queueNotice = nil
        defer { if generation == sessionID { isChangingQueue = false } }
        let result = await attempt { try await write(api, token) }
        guard generation == sessionID else { return }
        switch result {
        case .success(let notice): queueNotice = notice
        case .failure(let error):
            if invalidateSession(for: error) { return }
            queueNotice = .uncertain(error)
            if error == .rateLimited {
                queue.apply(.failure(error))
                return
            }
        }
        // Even an error can mean the server changed state before responding.
        if Task.isCancelled {
            queue.apply(.failure(.offline))
            return
        }
        let reloaded = await load(\.queue, generation: generation) { try await api.queue(token) }
        if !reloaded, Task.isCancelled, generation == sessionID, queue.error == nil {
            queue.apply(.failure(.offline))
        }
    }

    private func load<Value>(_ section: ReferenceWritableKeyPath<DashboardModel, DashboardSection<Value>>,
                             generation: UUID, _ fetch: () async throws -> Value) async -> Bool {
        guard !Task.isCancelled else { return false }
        let result = await attempt(fetch)
        guard generation == sessionID, !Task.isCancelled else { return false }
        self[keyPath: section].apply(result)
        if case .failure(let error) = result {
            if invalidateSession(for: error) { return false }
            if error == .rateLimited {
                connectionError = error
                return false
            }
        }
        return true
    }

    private func invalidateSession(for error: PanelError) -> Bool {
        switch error {
        case .invalidSession:
            signOut()
            connectionError = error
        case .setupRequired:
            signOut()
            access = .setupRequired
        default: return false
        }
        return true
    }

    private func resetSession() {
        management.reset()
        support.disconnect()
        inventory.disconnect()
        sessionID = UUID()
        approvalID = nil
        isChangingQueue = false
        isChangingMonitor = false
        isChangingWatch = false
        watchNotice = nil
        watchApproval = nil
        logs = .init()
        vpsStatus = .init()
        vpsSubscriptions = .init()
        vpsCatalogs = [:]
        vpsHistories = [:]
        vpsCheck = .init()
        vpsCheckPlan = nil
        vpsCheckSubsidiary = nil
        watchNoticeIsLogs = false
        monitorNotice = nil
        queueNotice = nil
        token = nil
        isConnecting = false
        isRefreshing = false
        monitor = .init()
        subscriptions = .init()
        queue = .init()
        timings = .init()
        isReadingTimings = false
        timingReadID = UUID()
        catalog = .init()
        accounts = .init()
        history = .init()
        orders = .init()
        ordersAccountID = nil
        isReadingOrders = false
    }

    private func attempt<Value>(_ fetch: () async throws -> Value) async -> Result<Value, PanelError> {
        do { return .success(try await fetch()) }
        catch { return .failure(error as? PanelError ?? .invalidResponse) }
    }
}
