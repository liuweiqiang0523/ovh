import Combine
import Foundation

/// Read-only inventory of panel OVH accounts and their egress configuration.
/// It performs GETs only; account writes, verification, default changes and
/// proxy tests are intentionally absent.
@MainActor
final class AccountInventoryModel: ObservableObject {
    @Published private(set) var accounts = DashboardSection<[InventoryAccount]>()
    @Published private(set) var health = DashboardSection<ProxyHealthSnapshot>()
    @Published private(set) var connected = false
    @Published private(set) var isLoading = false

    private var api: PanelAPI?
    private var token: String?
    private var generation = UUID()
    private let expired: (PanelError) -> Void

    init(expired: @escaping (PanelError) -> Void) { self.expired = expired }

    func disconnect() {
        generation = UUID()
        api = nil; token = nil; connected = false; isLoading = false
        accounts = .init(); health = .init()
    }

    func connect(_ api: PanelAPI, token: String?) {
        disconnect()
        self.api = api; self.token = token; connected = true
    }

    func enter() async {
        guard connected else { return }
        await reload()
    }

    func refresh() async {
        guard connected else { return }
        await reload()
    }

    func leave() {
        generation = UUID()
        isLoading = false
        accounts = .init(); health = .init()
    }

    private func reload() async {
        guard let api, connected, !Task.isCancelled else { return }
        let scope = UUID()
        generation = scope
        isLoading = true
        accounts = .init(); health = .init()
        defer { if generation == scope { isLoading = false } }

        // Both stages belong to this refresh, even before health starts.
        // Health failure does not erase the account identity snapshot.
        let rows: [InventoryAccount]
        do {
            rows = try await api.accountInventory(token)
            guard generation == scope, !Task.isCancelled else { return }
            accounts.apply(.success(rows))
        } catch {
            guard generation == scope, !Task.isCancelled else { return }
            let failure = self.failure(error)
            accounts.apply(.failure(failure)); expire(failure)
            return
        }

        do {
            let snapshot = try await api.accountProxyHealth(token)
            guard generation == scope, !Task.isCancelled else { return }
            let displayedIDs = Set(rows.map { Data($0.id.utf8) })
            let displayedHealth = snapshot.health.filter { displayedIDs.contains(Data($0.key.utf8)) }
            health.apply(.success(.init(profiles: snapshot.profiles, health: displayedHealth)))
        } catch {
            guard generation == scope, !Task.isCancelled else { return }
            let failure = self.failure(error)
            health.apply(.failure(failure)); expire(failure)
        }
    }

    private func failure(_ error: Error) -> PanelError {
        error as? PanelError ?? .invalidResponse
    }

    private func expire(_ error: PanelError) {
        if error == .invalidSession || error == .setupRequired { expired(error) }
    }
}
