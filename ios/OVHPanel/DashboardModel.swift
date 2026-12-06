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
    enum ReadScope { case all, stock, queue, monitoring }
    enum QueueNotice: Equatable { case saved, uncertain(PanelError) }
    struct QueueApproval: Identifiable {
        fileprivate(set) var id = UUID()
        let task: QueueTask
        let action: QueueAction
    }

    @Published private(set) var isChangingQueue = false
    @Published private(set) var queueNotice: QueueNotice?
    @Published private(set) var sessionID = UUID()
    private var approvalID: UUID?
    private var api: PanelAPI?
    private var token: String?
    private var generation = UUID()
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
        guard access == .ready, !isRefreshing, !isChangingQueue, let api else { return }
        let generation = sessionID
        let token = self.token
        connectionError = nil
        isRefreshing = true
        defer { if generation == sessionID { isRefreshing = false } }
        if scope == .all || scope == .queue {
            approvalID = nil
            queueNotice = nil
        }
        if scope == .all || scope == .monitoring {
            guard await load(\.monitor, generation: generation, { try await api.monitor(token) }),
                  await load(\.subscriptions, generation: generation, { try await api.subscriptions(token) }) else { return }
        }
        if scope == .all || scope == .queue {
            guard await load(\.queue, generation: generation, { try await api.queue(token) }) else { return }
        }
        if scope == .all || scope == .stock {
            _ = await load(\.catalog, generation: generation) { try await api.catalog(token) }
        }
    }

    var canManageQueue: Bool {
        access == .ready && !isRefreshing && !isChangingQueue && queue.error == nil && connectionError == nil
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

    func confirm(_ approval: QueueApproval) async {
        guard approvalID == approval.id else { return }
        approvalID = nil
        guard canManageQueue, !Task.isCancelled, let api else { return }
        let generation = sessionID
        let token = self.token
        isChangingQueue = true
        queueNotice = nil
        defer { if generation == sessionID { isChangingQueue = false } }
        let result = await attempt { try await api.changeQueue(approval.task, action: approval.action, token: token) }
        guard generation == sessionID else { return }
        switch result {
        case .success: queueNotice = .saved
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
        queueNotice = nil
        token = nil
        isConnecting = false
        isRefreshing = false
        monitor = .init()
        subscriptions = .init()
        queue = .init()
        catalog = .init()
    }

    private func attempt<Value>(_ fetch: () async throws -> Value) async -> Result<Value, PanelError> {
        do { return .success(try await fetch()) }
        catch { return .failure(error as? PanelError ?? .invalidResponse) }
    }
}
