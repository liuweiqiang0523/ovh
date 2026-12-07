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
    struct ReplyReview: Identifiable {
        let id = UUID()
        fileprivate let visit: UUID
        fileprivate let scope: ReplyScope
        var accountID: String { scope.accountID }
        var ticketID: Int64 { scope.ticketID }
        let body: String
    }
    fileprivate struct ReplyScope: Hashable {
        let contract = SupportReplyContract.v1
        let origin: PanelAddress.Origin
        let accountID: String
        let ticketID: Int64
    }
    private struct ReplyAttempt {
        let id: UUID
        let body: String
        let baseline: Set<Int64>?
        var outcome = SupportReplyOutcome.unconfirmed(observed: false)
    }
    @Published private(set) var detailVisit: UUID?
    @Published private(set) var replyReview: ReplyReview?
    @Published private(set) var sendingReply = false
    @Published private(set) var replyError: PanelError?
    @Published private var attempts: [ReplyScope: ReplyAttempt] = [:]
    @Published private var inFlight: Set<ReplyScope> = []
    @Published private var draft = ""
    private var replyScope: ReplyScope? {
        guard let api, let origin = PanelAddress.origin(api.address), let accountID, let selectedID else { return nil }
        return ReplyScope(origin: origin, accountID: accountID, ticketID: selectedID)
    }
    var replyOutcome: SupportReplyOutcome? { replyScope.flatMap { attempts[$0]?.outcome } }
    var replyDraft: String {
        if let attempt = replyScope.flatMap({ attempts[$0] }) {
            if case .submitted = attempt.outcome { return "" }
            return attempt.body
        }
        return draft
    }
    var canFinishReply: Bool {
        guard !sendingReply, let scope = replyScope, !inFlight.contains(scope),
              let outcome = attempts[scope]?.outcome else { return false }
        switch outcome {
        case .submitted: return true // A receipt does not require a matching message to finish.
        case .unconfirmed(let observed): return observed
        }
    }
    var canEditReply: Bool {
        guard let scope = replyScope, !sendingReply, attempts[scope] == nil,
              let value = detail.value else { return false }
        return !loadingDetail && matches(value.replyCapability, scope) && value.ticket.state == "open"
    }
    private func matches(_ capability: SupportReplyCapability?, _ scope: ReplyScope) -> Bool {
        guard let capability else { return false }
        return capability.contract == scope.contract && capability.origin == scope.origin &&
            capability.accountID.utf8.elementsEqual(scope.accountID.utf8) && capability.ticketID == scope.ticketID
    }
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
        list = .init(); loadingList = false; closeDetail()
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
    func closeDetail() {
        detailVisit = nil; detailID = UUID(); selectedID = nil; detail = .init(); loadingDetail = false
        replyReview = nil; sendingReply = false; replyError = nil; draft = ""
    }

    // Allocate the visit synchronously, before a view schedules its first GET.
    func beginDetail(_ id: Int64) -> UUID? {
        guard api != nil, let accountID, id > 0, list.value?.accountId == accountID,
              list.value?.items.contains(where: { $0.id == id }) == true else { return nil }
        closeDetail()
        let visit = UUID(); detailVisit = visit; selectedID = id; loadingDetail = true
        return visit
    }
    func open(_ id: Int64) async {
        guard let visit = beginDetail(id) else { return }
        await refreshDetail(visit)
    }
    func refreshDetail(_ visit: UUID) async {
        guard !sendingReply else { return }
        _ = await readDetail(visit)
    }
    @discardableResult
    private func readDetail(_ visit: UUID) async -> SupportDetail? {
        guard detailVisit == visit, let api, let scope = replyScope else { return nil }
        if Task.isCancelled { return nil }
        let read = UUID(); detailID = read
        replyReview = nil; detail = .init(); loadingDetail = true
        defer { if detailVisit == visit, detailID == read { loadingDetail = false } }
        do {
            let value: SupportDetail
            do {
                value = try await api.supportReplyDetail(accountID: scope.accountID, id: scope.ticketID, token: token)
            } catch {
                // Do not hide real panel session errors or start a fallback from an obsolete visit.
                let error = failure(error)
                guard error != .invalidSession, error != .setupRequired,
                      detailVisit == visit, detailID == read, !Task.isCancelled else { throw error }
                value = try await api.supportTicket(accountID: scope.accountID, id: scope.ticketID, token: token)
            }
            guard detailVisit == visit, detailID == read, !Task.isCancelled else { return nil }
            detail.apply(.success(value))
            observeReply(scope, in: value)
            return value
        } catch {
            guard detailVisit == visit, detailID == read, !Task.isCancelled else { return nil }
            let error = failure(error); detail.apply(.failure(error)); expire(error)
            return nil
        }
    }
    func editReply(_ text: String) {
        guard canEditReply else { return }
        replyReview = nil; draft = text
    }
    var canReviewReply: Bool {
        canEditReply && (try? SupportReplyPayload(body: draft).encoded()) != nil
    }
    func reviewReply() -> ReplyReview? {
        guard canReviewReply, let visit = detailVisit, let scope = replyScope else { return nil }
        let review = ReplyReview(visit: visit, scope: scope, body: draft)
        replyReview = review
        return review
    }
    func cancelReply(_ review: ReplyReview) {
        if replyReview?.id == review.id { replyReview = nil }
    }
    func submitReply(_ review: ReplyReview) async {
        guard !Task.isCancelled, replyReview?.id == review.id, detailVisit == review.visit,
              canEditReply, let api, let scope = replyScope,
              scope == review.scope else { return }
        let token = self.token
        replyReview = nil; sendingReply = true; replyError = nil
        defer { if detailVisit == review.visit { sendingReply = false } }

        guard let current = await readDetail(review.visit), detailVisit == review.visit, !Task.isCancelled else { return }
        guard let capability = current.replyCapability, matches(capability, review.scope) else { return }
        guard current.ticket.state == "open" else { replyError = .supportReplyStateConflict; return }

        // Reserve before transport. A stale or lost response must not reopen the send gate.
        attempts[scope] = ReplyAttempt(id: review.id, body: review.body, baseline: current.messageIDs)
        inFlight.insert(scope)
        do {
            try await api.replyToSupportTicket(capability,
                                               payload: SupportReplyPayload(body: review.body), token: token)
            guard attempts[scope]?.id == review.id else { return }
            inFlight.remove(scope)
            attempts[scope]?.outcome = .submitted(observed: false)
            guard detailVisit == review.visit, !Task.isCancelled else { return }
            draft = ""
        } catch {
            guard attempts[scope]?.id == review.id else { return }
            inFlight.remove(scope)
            let error = failure(error)
            // The exact pre-write rejection settles this attempt even after its visit ends.
            if error == .supportReplyStateConflict { attempts[scope] = nil }
            guard detailVisit == review.visit, !Task.isCancelled else { return }
            if error == .supportReplyStateConflict { replyError = error }
            if error == .invalidSession || error == .setupRequired { expire(error); return }
        }
        // Reconciliation never calls the write path, including on malformed or lost receipts.
        await readDetail(review.visit)
    }
    private func observeReply(_ scope: ReplyScope, in detail: SupportDetail) {
        guard matches(detail.replyCapability, scope), !inFlight.contains(scope),
              var attempt = attempts[scope], !attempt.outcome.observed,
              let baseline = attempt.baseline, let currentIDs = detail.messageIDs,
              detail.messages.contains(where: { message in
                  guard message.from?.utf8.elementsEqual("customer".utf8) == true,
                        let id = message.messageId, currentIDs.contains(id), !baseline.contains(id),
                        let body = message.body else { return false }
                  return body.utf8.elementsEqual(attempt.body.utf8)
              }) else { return }
        switch attempt.outcome {
        case .submitted: attempt.outcome = .submitted(observed: true)
        case .unconfirmed: attempt.outcome = .unconfirmed(observed: true)
        }
        attempts[scope] = attempt
    }
    func finishReply() {
        guard canFinishReply, let scope = replyScope else { return }
        draft = ""; attempts[scope] = nil
    }
    private func failure(_ error: Error) -> PanelError {
        error as? PanelError ?? .invalidResponse
    }
    private func expire(_ error: PanelError) {
        if error == .invalidSession || error == .setupRequired { expired(error) }
    }
}
