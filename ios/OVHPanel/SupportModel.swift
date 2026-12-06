import Combine
import Foundation

@MainActor
final class SupportModel: ObservableObject {
    @Published private(set) var accounts = DashboardSection<[PanelAccount]>()
    @Published private(set) var accountID: String?
    @Published private(set) var filter = SupportFilter()
    @Published private(set) var list = DashboardSection<SupportList>()
    @Published private(set) var detail = DashboardSection<SupportDetail>()
    @Published private(set) var selectedID: Int64?
    @Published private(set) var loadingList = false
    @Published private(set) var loadingDetail = false
    private var api: PanelAPI?
    private var token: String?
    private var generation = UUID()
    private var entryID = UUID()
    private var accountsID = UUID()
    private var listID = UUID()
    private var detailID = UUID()
    private let expired: (PanelError) -> Void
    init(expired: @escaping (PanelError) -> Void) { self.expired = expired }

    func disconnect() {
        generation = UUID(); listID = UUID(); detailID = UUID()
        api = nil; token = nil; accounts = .init(); accountID = nil; filter = .init()
        list = .init(); detail = .init(); selectedID = nil; loadingList = false; loadingDetail = false
    }
    func connect(_ api: PanelAPI, token: String?) { disconnect(); self.api = api; self.token = token }
    func enter() async {
        guard !Task.isCancelled else { return }
        let entry = UUID(); entryID = entry
        let scope = generation
        await loadAccounts()
        // The explicit account survives navigation; it cannot identify this visit.
        guard generation == scope, entryID == entry, !Task.isCancelled else { return }
        await reload()
    }
    func loadAccounts() async {
        guard let api else { return }
        let scope = generation
        let read = UUID(); accountsID = read
        do {
            let rows = try await api.accounts(token)
            guard generation == scope, accountsID == read, !Task.isCancelled else { return }
            accounts.apply(.success(rows))
        } catch {
            guard generation == scope, accountsID == read, !Task.isCancelled else { return }
            accounts = .init(); let error = failure(error); accounts.apply(.failure(error)); expire(error)
        }
    }
    func select(accountID: String) async {
        guard accounts.value?.contains(where: { $0.id == accountID && QueueAction.allowsID($0.id) }) == true else { return }
        self.accountID = accountID; filter = .init(); listID = UUID(); closeDetail(); list = .init()
        await reload()
    }
    func apply(_ filter: SupportFilter) async {
        self.filter = filter; listID = UUID(); closeDetail(); list = .init()
        await reload()
    }
    var previousPage: Int? { filter.valid && filter.page > 0 ? filter.page - 1 : nil }

    func reload() async {
        guard let api, let accountID else { return }
        let read = UUID(); listID = read
        let scope = generation; let filter = self.filter
        list = .init(); loadingList = true
        do {
            let rows = try await api.supportTickets(accountID: accountID, filter: filter, token: token)
            guard generation == scope, listID == read else { return }
            loadingList = false; list.apply(.success(rows))
        } catch {
            guard generation == scope, listID == read else { return }
            loadingList = false; let error = failure(error); list.apply(.failure(error)); expire(error)
        }
    }
    func leave() {
        generation = UUID(); listID = UUID(); loadingList = false; list = .init(); closeDetail()
    }
    func closeDetail() { detailID = UUID(); selectedID = nil; detail = .init(); loadingDetail = false }
    func open(_ id: Int64) async {
        guard let api, let accountID, list.value?.items.contains(where: { $0.id == id }) == true else { return }
        let read = UUID(); detailID = read; selectedID = id
        let scope = generation
        detail = .init(); loadingDetail = true
        do {
            let value = try await api.supportTicket(accountID: accountID, id: id, token: token)
            guard generation == scope, detailID == read else { return }
            loadingDetail = false; detail.apply(.success(value))
        } catch {
            guard generation == scope, detailID == read else { return }
            loadingDetail = false; let error = failure(error); detail.apply(.failure(error)); expire(error)
        }
    }
    private func failure(_ error: Error) -> PanelError {
        error as? PanelError ?? .invalidResponse
    }
    private func expire(_ error: PanelError) {
        if error == .invalidSession || error == .setupRequired { expired(error) }
    }
}
