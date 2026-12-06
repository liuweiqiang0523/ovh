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
        let generation = self.generation
        let result = await attempt { try await api.authStatus() }
        guard generation == self.generation else { return }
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
        let generation = self.generation
        let result = await attempt { try await api.signIn(username: username, password: password) }
        guard generation == self.generation else { return }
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

    func refresh() async {
        guard access == .ready, !isRefreshing, let api else { return }
        let generation = self.generation
        let token = self.token
        connectionError = nil
        isRefreshing = true
        defer { if generation == self.generation { isRefreshing = false } }
        // Check the inexpensive status first. If auth has expired, don't send
        // three more invalid tokens or start a potentially expensive catalog read.
        guard await load(\.monitor, generation: generation, { try await api.monitor(token) }),
              await load(\.subscriptions, generation: generation, { try await api.subscriptions(token) }),
              await load(\.queue, generation: generation, { try await api.queue(token) }) else { return }
        _ = await load(\.catalog, generation: generation) { try await api.catalog(token) }
    }

    private func load<Value>(_ section: ReferenceWritableKeyPath<DashboardModel, DashboardSection<Value>>,
                             generation: UUID, _ fetch: () async throws -> Value) async -> Bool {
        guard !Task.isCancelled else { return false }
        let result = await attempt(fetch)
        guard generation == self.generation, !Task.isCancelled else { return false }
        switch result {
        case .failure(.invalidSession):
            signOut()
            connectionError = .invalidSession
            return false
        case .failure(.setupRequired):
            signOut()
            access = .setupRequired
            return false
        case .failure(.rateLimited):
            self[keyPath: section].apply(result)
            connectionError = .rateLimited
            return false
        default:
            self[keyPath: section].apply(result)
            return true
        }
    }

    private func resetSession() {
        generation = UUID()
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
