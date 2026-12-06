import Foundation

enum SupportPresentation {
    static func text(_ value: String?, hidden: Bool) -> String {
        PanelLog(id: "", timestamp: "", level: "", message: value ?? "–", source: "").display(masked: hidden).message
    }
}

struct SupportFilter: Equatable {
    var page = 0
    var status = ""
    var subject = ""
    var trimmedSubject: String { subject.trimmingCharacters(in: .whitespacesAndNewlines) }
    var valid: Bool { (0...100000).contains(page) && ["", "open", "closed"].contains(status) && trimmedSubject.unicodeScalars.count <= 255 }
}

struct SupportTicket: Decodable, Identifiable {
    let ticketId: Int64
    let ticketNumber: Int64?
    let subject: String?
    let state: String?
    let category: String?
    let product: String?
    let serviceName: String?
    let creationDate: String?
    let updateDate: String?
    let unavailable: Bool
    var id: Int64 { ticketId }
    enum CodingKeys: String, CodingKey {
        case ticketId, ticketNumber, subject, state, category, product, serviceName, creationDate, updateDate, error, code
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        ticketId = try fields.decode(Int64.self, forKey: .ticketId)
        ticketNumber = try fields.decodeIfPresent(Int64.self, forKey: .ticketNumber)
        // Do not retain raw upstream diagnostics, even for unavailable placeholders.
        unavailable = fields.contains(.error) || fields.contains(.code)
        subject = try fields.decodeIfPresent(String.self, forKey: .subject)
        state = try fields.decodeIfPresent(String.self, forKey: .state)
        category = try fields.decodeIfPresent(String.self, forKey: .category)
        product = try fields.decodeIfPresent(String.self, forKey: .product)
        serviceName = try fields.decodeIfPresent(String.self, forKey: .serviceName)
        creationDate = try fields.decodeIfPresent(String.self, forKey: .creationDate)
        updateDate = try fields.decodeIfPresent(String.self, forKey: .updateDate)
    }
}
struct SupportList: Decodable {
    let accountId: String
    let items: [SupportTicket]
    let page: Int
    let hasMore: Bool
    let failedCount: Int
}
struct SupportDetail: Decodable {
    struct Message: Decodable {
        let body: String?
        let from: String?
        let creationDate: String?
    }
    let accountId: String
    let ticket: SupportTicket
    let messages: [Message]

    private enum CodingKeys: String, CodingKey { case accountId, ticket, messages }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try fields.decode(String.self, forKey: .accountId)
        ticket = try fields.decode(SupportTicket.self, forKey: .ticket)
        let rows = try fields.decode([Message].self, forKey: .messages)
        // Match the web's oldest-first timestamp order, not lexicographic order across offsets.
        let standard = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions.insert(.withFractionalSeconds)
        let dated = rows.map { message in
            (message: message, date: message.creationDate.flatMap { fractional.date(from: $0) ?? standard.date(from: $0) })
        }
        // Keep the API order within equal dates and within the undated group.
        messages = dated.sorted { a, b in
            guard let first = a.date else { return false }
            guard let second = b.date else { return true }
            return first < second
        }.map(\.message)
    }
}

extension PanelAPI {
    func supportTickets(accountID: String, filter: SupportFilter, token: String?) async throws -> SupportList {
        guard QueueAction.allowsID(accountID), filter.valid else { throw PanelError.invalidResponse }
        let list: SupportList = try await send("/api/ovh/support/tickets", token: token, query: [
            URLQueryItem(name: "account", value: accountID), URLQueryItem(name: "page", value: String(filter.page)),
            URLQueryItem(name: "status", value: filter.status), URLQueryItem(name: "subject", value: filter.trimmedSubject)],
            formEncodedQuery: true, timeout: 35)
        guard list.accountId == accountID, list.page == filter.page, list.items.count <= 20,
              list.hasMore == (list.items.count == 20),
              list.items.allSatisfy({ $0.id > 0 }), Set(list.items.map(\.id)).count == list.items.count,
              list.failedCount == list.items.filter(\.unavailable).count else { throw PanelError.invalidResponse }
        return list
    }
    func supportTicket(accountID: String, id: Int64, token: String?) async throws -> SupportDetail {
        guard QueueAction.allowsID(accountID), id > 0 else { throw PanelError.invalidResponse }
        let detail: SupportDetail = try await send("/api/ovh/support/tickets/\(id)", token: token,
            query: [URLQueryItem(name: "account", value: accountID)], timeout: 35)
        guard detail.accountId == accountID, detail.ticket.id == id, !detail.ticket.unavailable else { throw PanelError.invalidResponse }
        return detail
    }
}
