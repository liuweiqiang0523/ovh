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
        if let text = try? fields.decode(String.self, forKey: .ticketId),
           let id = Int64(text), id > 0, String(id) == text {
            ticketId = id
        } else {
            ticketId = try fields.decode(Int64.self, forKey: .ticketId)
        }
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
        let messageId: Int64?
        let body: String?
        let from: String?
        let creationDate: String?

        private enum CodingKeys: String, CodingKey { case messageId, body, from, creationDate }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            messageId = try? fields.decode(Int64.self, forKey: .messageId)
            body = try fields.decodeIfPresent(String.self, forKey: .body)
            from = try fields.decodeIfPresent(String.self, forKey: .from)
            creationDate = try fields.decodeIfPresent(String.self, forKey: .creationDate)
        }
    }
    let accountId: String
    let ticket: SupportTicket
    let messages: [Message]
    // Filled from the raw numeric representation by the transport. Missing or duplicate IDs
    // do not invalidate conversation browsing, but are insufficient for reconciliation.
    fileprivate(set) var messageIDs: Set<Int64>? = nil
    fileprivate(set) var replyCapability: SupportReplyCapability? = nil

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

enum SupportReplyOutcome: Equatable {
    case submitted(observed: Bool)
    case unconfirmed(observed: Bool)

    var observed: Bool {
        switch self {
        case .submitted(let observed), .unconfirmed(let observed): return observed
        }
    }
}

struct SupportReplyPayload: Encodable {
    let body: String

    static func trimmed(_ text: String) -> String {
        // Match Go strings.TrimSpace (Unicode White_Space), not Foundation's wider set.
        let spaces = CharacterSet(charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{0085}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")
        return text.trimmingCharacters(in: spaces)
    }

    func encoded() throws -> Data {
        guard !Self.trimmed(body).isEmpty else { throw PanelError.invalidResponse }
        let data = try JSONEncoder().encode(self)
        guard data.count <= 1 << 20 else { throw PanelError.invalidResponse }
        return data
    }
}

enum SupportReplyContract: String, Hashable { case v1 }

// Only a validated GET can construct this evidence. The POST also checks the
// origin and open state, and has no unversioned alternative.
struct SupportReplyCapability {
    let contract = SupportReplyContract.v1
    let origin: PanelAddress.Origin
    let accountID: String
    let ticketID: Int64
    fileprivate let open: Bool

    fileprivate init(origin: PanelAddress.Origin, accountID: String, ticketID: Int64, open: Bool) {
        self.origin = origin
        self.accountID = accountID
        self.ticketID = ticketID
        self.open = open
    }
}

private struct SupportReplyReceipt: Decodable { let status: String }
private struct SupportReplyRejection: Decodable {
    let success: Bool
    let error: String
}

// Foundation validates JSON syntax but can collapse duplicate keys and
// round numbers. Walk the original bytes for exact integer tokens, unique
// decoded member names, and strict delimiters, including end-of-input.
private enum SupportWireValue {
    case object([String: Self]), array([Self]), scalar(ArraySlice<UInt8>)

    var object: [String: Self]? { if case .object(let value) = self { return value }; return nil }
    var array: [Self]? { if case .array(let value) = self { return value }; return nil }
    var positiveInteger: Int64? {
        guard case .scalar(let bytes) = self, let id = Int64(String(decoding: bytes, as: UTF8.self)),
              id > 0, bytes.elementsEqual(String(id).utf8) else { return nil }
        return id
    }
    var string: String? {
        guard case .scalar(let bytes) = self, bytes.first == 34 else { return nil }
        return try? JSONDecoder().decode(String.self, from: Data(bytes))
    }
    func matchesString(_ expected: String) -> Bool {
        string?.utf8.elementsEqual(expected.utf8) == true
    }
}

private struct SupportWireJSON {
    private let bytes: [UInt8]
    private var index = 0

    static func object(_ data: Data) -> [String: SupportWireValue]? {
        // The two upstream reads are limited to 1 MiB each. Go's HTML
        // escaping can expand their representation in the panel envelope.
        guard data.count <= 16 << 20, String(data: data, encoding: .utf8) != nil,
              (try? JSONSerialization.jsonObject(with: data)) != nil else { return nil }
        var scanner = Self(bytes: Array(data))
        guard let fields = scanner.value(depth: 0)?.object else { return nil }
        scanner.skipWhitespace()
        return scanner.index == scanner.bytes.count ? fields : nil
    }

    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }
    private mutating func skipWhitespace() {
        while let byte = next, byte == 32 || byte == 9 || byte == 10 || byte == 13 { index += 1 }
    }
    private mutating func take(_ byte: UInt8) -> Bool {
        skipWhitespace()
        guard next == byte else { return false }
        index += 1
        return true
    }
    private mutating func string() -> ArraySlice<UInt8>? {
        skipWhitespace()
        let start = index
        guard take(34) else { return nil }
        while let byte = next {
            index += 1
            if byte == 34 { return bytes[start..<index] }
            if byte == 92 {
                guard next != nil else { return nil }
                index += 1
            }
        }
        return nil
    }
    private mutating func value(depth: Int) -> SupportWireValue? {
        guard depth <= 66 else { return nil }
        skipWhitespace()
        if take(123) { // object
            var fields: [String: SupportWireValue] = [:]
            if take(125) { return .object(fields) }
            repeat {
                guard let raw = string(), let key = try? JSONDecoder().decode(String.self, from: Data(raw)),
                      fields[key] == nil, take(58), let field = value(depth: depth + 1) else { return nil }
                fields[key] = field
            } while take(44)
            return take(125) ? .object(fields) : nil
        }
        if take(91) { // array
            var rows: [SupportWireValue] = []
            if take(93) { return .array(rows) }
            repeat {
                guard let row = value(depth: depth + 1) else { return nil }
                rows.append(row)
            } while take(44)
            return take(93) ? .array(rows) : nil
        }
        if next == 34 { return string().map(SupportWireValue.scalar) }
        let start = index
        while let byte = next, ![32, 9, 10, 13, 44, 125, 93].contains(byte) { index += 1 }
        return index > start ? .scalar(bytes[start..<index]) : nil
    }
}

extension PanelAPI {
    private func supportReplyPath(_ id: Int64, _ contract: SupportReplyContract) -> String {
        "/api/ovh/support/tickets/\(id)/reply/\(contract.rawValue)"
    }

    private func supportReplyScopeMatches(_ fields: [String: SupportWireValue], accountID: String, ticketID: Int64) -> Bool {
        fields["replyVersion"]?.positiveInteger == 1 &&
            fields["accountId"]?.matchesString(accountID) == true &&
            fields["ticketId"]?.matchesString(String(ticketID)) == true
    }

    func replyToSupportTicket(_ capability: SupportReplyCapability, payload: SupportReplyPayload, token: String?) async throws {
        let accountID = capability.accountID, id = capability.ticketID
        guard !Task.isCancelled, QueueAction.allowsID(accountID), id > 0, capability.open,
              PanelAddress.origin(address) == capability.origin else { throw PanelError.invalidResponse }
        let receipt: SupportReplyReceipt = try await send(supportReplyPath(id, capability.contract), token: token, method: "POST",
            body: payload.encoded(), query: [URLQueryItem(name: "account", value: accountID)], inspect: { response, data in
                guard response.statusCode == 200,
                      let fields = SupportWireJSON.object(data),
                      Set(fields.keys) == ["replyVersion", "accountId", "ticketId", "status"],
                      supportReplyScopeMatches(fields, accountID: accountID, ticketID: id) else { throw PanelError.invalidResponse }
            }, inspectHTTPError: { data in
                guard SupportWireJSON.object(data) != nil else { throw PanelError.invalidResponse }
            }, mapHTTPError: { status, code, data in
                // Only the exact v1 handler's pre-write state conflict releases the guard.
                guard status == 409, code == "SUPPORT_STATE_CONFLICT",
                      let fields = SupportWireJSON.object(data),
                      Set(fields.keys) == ["code", "error", "success"],
                      let rejection = try? JSONDecoder().decode(SupportReplyRejection.self, from: data),
                      !rejection.success, !rejection.error.isEmpty else { return nil }
                return .supportReplyStateConflict
            }, formEncodedQuery: true, timeout: 50)
        guard receipt.status == "submitted" else { throw PanelError.invalidResponse }
    }

    func supportReplyDetail(accountID: String, id: Int64, token: String?) async throws -> SupportDetail {
        guard QueueAction.allowsID(accountID), id > 0,
              let origin = PanelAddress.origin(address) else { throw PanelError.invalidResponse }
        var messageIDs: Set<Int64>?
        var detail: SupportDetail = try await send(supportReplyPath(id, .v1), token: token,
            query: [URLQueryItem(name: "account", value: accountID)], inspect: { response, data in
                guard response.statusCode == 200,
                      let fields = SupportWireJSON.object(data),
                      Set(fields.keys) == ["replyVersion", "accountId", "accountName", "ticketId", "ticket", "messages"],
                      fields["accountName"]?.string != nil,
                      supportReplyScopeMatches(fields, accountID: accountID, ticketID: id),
                      let ticket = fields["ticket"]?.object, let ticketID = ticket["ticketId"],
                      ticketID.positiveInteger == id || ticketID.matchesString(String(id)),
                      let rows = fields["messages"]?.array else { throw PanelError.invalidResponse }
                let ids = Set(rows.compactMap { $0.object?["messageId"]?.positiveInteger })
                if ids.count == rows.count { messageIDs = ids }
            }, inspectHTTPError: { data in
                guard SupportWireJSON.object(data) != nil else { throw PanelError.invalidResponse }
            }, formEncodedQuery: true, timeout: 50)
        guard detail.accountId.utf8.elementsEqual(accountID.utf8), detail.ticket.id == id,
              !detail.ticket.unavailable else { throw PanelError.invalidResponse }
        detail.messageIDs = messageIDs
        detail.replyCapability = SupportReplyCapability(origin: origin, accountID: accountID, ticketID: id, open: detail.ticket.state == "open")
        return detail
    }

    func supportTickets(accountID: String, filter: SupportFilter, token: String?) async throws -> SupportList {
        guard QueueAction.allowsID(accountID), filter.valid else { throw PanelError.invalidResponse }
        let list: SupportList = try await send("/api/ovh/support/tickets", token: token, query: [
            URLQueryItem(name: "account", value: accountID), URLQueryItem(name: "page", value: String(filter.page)),
            URLQueryItem(name: "status", value: filter.status), URLQueryItem(name: "subject", value: filter.trimmedSubject)],
            inspect: { _, data in
                guard let fields = SupportWireJSON.object(data), fields["accountId"]?.matchesString(accountID) == true,
                      let rows = fields["items"]?.array, rows.allSatisfy({ row in
                          guard let id = row.object?["ticketId"] else { return false }
                          if id.positiveInteger != nil { return true }
                          guard let text = id.string, let number = Int64(text), number > 0 else { return false }
                          return String(number) == text
                      }) else { throw PanelError.invalidResponse }
            }, formEncodedQuery: true, timeout: 35)
        guard list.accountId == accountID, list.page == filter.page, list.items.count <= 20,
              list.hasMore == (list.items.count == 20),
              list.items.allSatisfy({ $0.id > 0 }), Set(list.items.map(\.id)).count == list.items.count,
              list.failedCount == list.items.filter(\.unavailable).count else { throw PanelError.invalidResponse }
        return list
    }
    func supportTicket(accountID: String, id: Int64, token: String?) async throws -> SupportDetail {
        guard QueueAction.allowsID(accountID), id > 0 else { throw PanelError.invalidResponse }
        let detail: SupportDetail = try await send("/api/ovh/support/tickets/\(id)", token: token,
            query: [URLQueryItem(name: "account", value: accountID)], formEncodedQuery: true, timeout: 35)
        guard detail.accountId.utf8.elementsEqual(accountID.utf8), detail.ticket.id == id,
              !detail.ticket.unavailable else { throw PanelError.invalidResponse }
        return detail
    }
}
