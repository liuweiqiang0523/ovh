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
    @Published private(set) var catalog = DashboardSection<Catalog>()
    enum ReadScope { case all, stock, queue, monitoring, creation, accounts, history }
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
    var isMutating: Bool { isChangingQueue || isChangingMonitor }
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
        resetSession()
        self.api = api
        access = .checking
        connectionError = nil
        isConnecting = true
        let generation = sessionID
        let result = await attempt { try await api.authStatus() }
        guard generation == sessionID else { return }
        isConnecting = false
        switch result {
        case .success(let status):
            if status.setupRequired { access = .setupRequired }
            else if status.authEnabled { access = .loginRequired }
            else {
                access = .ready
                await refresh()
            }
        case .failure(let error): connectionError = error
        }
    }

    func signIn(username: String, password: String) async {
        guard access == .loginRequired, !isConnecting, let api else { return }
        isConnecting = true
        connectionError = nil
        let generation = sessionID
        let result = await attempt { try await api.signIn(username: username, password: password) }
        guard generation == sessionID else { return }
        isConnecting = false
        switch result {
        case .success(let token):
            self.token = token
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

    var canManageMonitor: Bool {
        access == .ready && !isRefreshing && !isMutating && connectionError == nil && subscriptions.error == nil
    }

    func prepareMonitorToggle(_ id: Subscription.Identity) -> MonitorApproval? {
        let matches = subscriptions.value?.filter { $0.id == id }
        guard canManageMonitor, QueueAction.allowsID(id.planCode), id.options.allSatisfy({ !$0.isEmpty && !$0.contains(",") }),
              let matches, matches.count == 1 else { return nil }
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
        sessionID = UUID()
        approvalID = nil
        isChangingQueue = false
        isChangingMonitor = false
        monitorNotice = nil
        queueNotice = nil
        token = nil
        isConnecting = false
        isRefreshing = false
        monitor = .init()
        subscriptions = .init()
        queue = .init()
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
