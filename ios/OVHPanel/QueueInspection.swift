import Foundation

/// Read-only queue inspection: `/queue/timings` parsing, task grouping, facets,
/// search and unpaid-order derivation.
///
/// Everything here is pure and offline-testable. No request is created and no
/// queue/payment write exists in this file; the queue screen only links to
/// existing read-only screens.

// MARK: - Timings

/// One purchase link's most recent phase timings, mirroring `purchase.lastTiming`.
struct QueueTiming: Equatable {
    struct Phase: Decodable, Equatable {
        let name: String
        let ms: Int
    }
    struct Dispatch: Decodable, Equatable {
        let wroteRequest: Bool
        let detectionToWriteUs: Int64
        let connectionReused: Bool
        let prewarmed: Bool
    }
    struct DispatchStats: Decodable, Equatable {
        let samples: Int
        let p50Us: Int64
        let p99Us: Int64
    }
    enum Outcome: String, Equatable {
        case ordered, unavailable, failed
    }

    let at: String
    let totalMs: Int
    let phases: [Phase]
    let dispatch: Dispatch?
    let dispatchStats: DispatchStats?
    let outcome: Outcome

    /// Same tie-break as the web chip: the first phase with the largest duration.
    var slowestPhase: Phase? {
        phases.reduce(nil) { best, phase in
            guard let best else { return phase }
            return phase.ms > best.ms ? phase : best
        }
    }

    var outcomeLabel: String {
        switch outcome {
        case .ordered: return "已下单"
        case .unavailable: return "无货"
        case .failed: return "出错"
        }
    }
}

extension QueueTiming: Decodable {
    private enum CodingKeys: String, CodingKey {
        case at, totalMs, phases, dispatch, dispatchStats, outcome
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let total = try fields.decodeIfPresent(Int.self, forKey: .totalMs),
              total >= 0, total <= 86_400_000 else { throw PanelError.invalidResponse }
        let phases = try fields.decodeIfPresent([Phase].self, forKey: .phases) ?? []
        guard phases.count <= 64,
              phases.allSatisfy({ !$0.name.isEmpty && $0.name.utf8.count <= 80 && $0.ms >= 0 && $0.ms <= 86_400_000 })
        else { throw PanelError.invalidResponse }
        self.at = try fields.decodeIfPresent(String.self, forKey: .at) ?? ""
        self.totalMs = total
        self.phases = phases
        // Optional diagnostics: a malformed sibling is omitted, not fatal to the timing.
        let dispatch = try? fields.decodeIfPresent(Dispatch.self, forKey: .dispatch)
        self.dispatch = dispatch.flatMap { $0.wroteRequest && $0.detectionToWriteUs >= 0 ? $0 : nil }
        let stats = (try? fields.decodeIfPresent(DispatchStats.self, forKey: .dispatchStats)) ?? nil
        self.dispatchStats = stats.flatMap { $0.samples > 0 && $0.p50Us >= 0 && $0.p99Us >= $0.p50Us ? $0 : nil }
        let rawOutcome = try fields.decodeIfPresent(String.self, forKey: .outcome) ?? ""
        self.outcome = Outcome(rawValue: rawOutcome) ?? .failed
    }
}

/// The `/queue/timings` map, keyed by task ID or legacy `planCode@datacenter`.
struct QueueTimings: Decodable, Equatable {
    private struct WireKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private var entries: [Data: QueueTimingEntry] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: WireKey.self)
        // Do not decode into [String: …]: Swift String equality folds canonical equivalents.
        for key in fields.allKeys where !key.stringValue.isEmpty && key.stringValue.utf8.count <= 400 {
            if let timing = try? fields.decode(QueueTiming.self, forKey: key) {
                let entry = QueueTimingEntry(key: key.stringValue, timing: timing)
                entries[entry.id] = entry
            }
        }
    }

    var isEmpty: Bool { entries.isEmpty }

    /// Newest first, then exact key bytes, so the UI never depends on dictionary order.
    var orderedEntries: [QueueTimingEntry] {
        entries.values.sorted { lhs, rhs in
            if lhs.timing.at != rhs.timing.at { return lhs.timing.at > rhs.timing.at }
            return lhs.id.lexicographicallyPrecedes(rhs.id)
        }
    }

    func timing(for task: QueueTask) -> QueueTiming? {
        guard !task.id.utf8.contains(0x40) else { return nil } // Reserved for the server's legacy composite keys.
        return entries[Data(task.id.utf8)]?.timing
    }
}

// MARK: - Grouping

/// Display-only summary of tasks that share account, plan, options and auto-pay.
/// Native has no group write: group pause/resume and bundle edits stay open.
struct QueueGroup: Identifiable {
    struct DatacenterCount: Equatable, Identifiable {
        let code: String
        let count: Int
        var id: String { code }
    }
    struct StatusCount: Equatable, Identifiable {
        let status: String
        let count: Int
        var id: String { status }
    }

    let id: QueueInspection.BundleKey
    let tasks: [QueueTask]
    let accountId: String
    let planCode: String
    let title: String
    let options: [String]
    let duration: String
    let autoPay: Bool
    let coupon: String
    let preorder: Bool
    let orderGroup: String
    let groupLimit: Int?
    let datacenters: [DatacenterCount]
    let statuses: [StatusCount]
    let orderedCount: Int
    let status: String

    var total: Int { tasks.count }

    var statusLabel: String {
        switch status {
        case "running": return "运行中"
        case "pending": return "等待中"
        case "paused": return "已暂停"
        case "completed": return "已完成"
        case "failed": return "失败"
        default: return status
        }
    }
}

enum QueueInspection {
    static let statusOrder = ["running", "pending", "paused", "failed", "completed"]

    struct BundleKey: Hashable {
        let account: Data
        let plan: Data
        let options: [Data]
        let duration: Data
        let autoPay: Bool
        let coupon: Data
        let preorder: Bool
        let orderGroup: Data
    }

    static func bundleKey(_ task: QueueTask) -> BundleKey {
        BundleKey(account: Data((task.accountId ?? "").utf8), plan: Data(task.planCode.utf8),
                  options: (task.options ?? []).map { Data($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) },
                  duration: Data((task.duration ?? "").utf8), autoPay: task.autoPay == true,
                  coupon: Data((task.coupon ?? "").trimmingCharacters(in: .whitespacesAndNewlines).utf8),
                  preorder: task.preorder == true, orderGroup: Data((task.orderGroup ?? "").utf8))
    }

    static func countOrders(_ tasks: [QueueTask]) -> Int {
        Set(tasks.map(bundleKey)).count
    }

    /// First-seen group order, matching the web's insertion-ordered Map.
    static func groups(_ tasks: [QueueTask]) -> [QueueGroup] {
        var order: [BundleKey] = []
        var buckets: [BundleKey: [QueueTask]] = [:]
        for task in tasks {
            let key = bundleKey(task)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(task)
        }
        return order.compactMap { key in
            guard let items = buckets[key], let first = items.first else { return nil }
            var dcCounts: [String: Int] = [:]
            var statusCounts: [String: Int] = [:]
            var limits = Set<Int>()
            for item in items {
                let dc = item.datacenter.uppercased()
                dcCounts[dc, default: 0] += 1
                statusCounts[item.status, default: 0] += 1
                if item.orderGroup != nil, let limit = item.groupLimit, limit > 0 { limits.insert(limit) }
            }
            let datacenters = dcCounts
                .map { QueueGroup.DatacenterCount(code: $0.key, count: $0.value) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.code < $1.code }
            let statuses = statusCounts
                .map { QueueGroup.StatusCount(status: $0.key, count: $0.value) }
                .sorted { statusRank($0.status) != statusRank($1.status) ? statusRank($0.status) < statusRank($1.status) : $0.status < $1.status }
            return QueueGroup(
                id: key,
                tasks: items,
                accountId: first.accountId ?? "",
                planCode: first.planCode,
                title: first.title,
                options: (first.options ?? []).sorted(),
                duration: first.duration ?? "",
                autoPay: first.autoPay == true,
                coupon: first.coupon ?? "",
                preorder: first.preorder == true,
                orderGroup: first.orderGroup ?? "",
                groupLimit: limits.count == 1 ? limits.first : nil,
                datacenters: datacenters,
                statuses: statuses,
                orderedCount: items.filter { $0.status == "completed" }.count,
                status: groupStatus(items)
            )
        }
    }

    /// Web `orderStatus`: live first, then paused, all-completed, failed, paused.
    static func groupStatus(_ tasks: [QueueTask]) -> String {
        if tasks.contains(where: { $0.status == "running" }) { return "running" }
        if tasks.contains(where: { $0.status == "pending" }) { return "pending" }
        if tasks.contains(where: { $0.status == "paused" }) { return "paused" }
        if tasks.allSatisfy({ $0.status == "completed" }) { return "completed" }
        if tasks.contains(where: { $0.status == "failed" }) { return "failed" }
        return "paused"
    }

    static func statusRank(_ status: String) -> Int {
        statusOrder.firstIndex(of: status) ?? statusOrder.count
    }

    // MARK: Search and facets

    /// Every whitespace-separated term must appear in the plan code/name,
    /// datacenter, account or task ID. Status and facet filters are intersected.
    static func filter(_ tasks: [QueueTask], query: String, status: QueueStatusFilter = .all,
                       datacenters: Set<String> = [], accounts: Set<String> = []) -> [QueueTask] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return tasks.filter { task in
            guard status.includes(task.status) else { return false }
            if !datacenters.isEmpty, !datacenters.contains(task.datacenter.uppercased()) { return false }
            if !accounts.isEmpty, !accounts.contains(task.accountId ?? "") { return false }
            guard !terms.isEmpty else { return true }
            let fields = [task.planCode, task.planName ?? "", task.datacenter, task.accountId ?? "", task.id]
            let text = fields.joined(separator: " ")
            return terms.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    static func facets(_ tasks: [QueueTask], selectedDatacenters: Set<String> = [],
                       selectedAccounts: Set<String> = []) -> QueueFacets {
        var dcs: [String: Int] = [:]
        var accounts: [String: Int] = [:]
        for task in tasks {
            dcs[task.datacenter.uppercased(), default: 0] += 1
            accounts[task.accountId ?? "", default: 0] += 1
        }
        func options(_ counts: [String: Int], _ selected: Set<String>) -> [QueueFacetOption] {
            var merged = counts
            for value in selected where merged[value] == nil { merged[value] = 0 }
            return merged
                .map { QueueFacetOption(value: $0.key, count: $0.value) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.value < $1.value }
        }
        return QueueFacets(datacenters: options(dcs, selectedDatacenters), accounts: options(accounts, selectedAccounts))
    }

    // MARK: Unpaid orders

    /// Reconcile the panel's stored evidence before testing eligibility. Purchase
    /// time is not a status-update timestamp; conflicting states are not resolvable here.
    static func unpaidOrders(_ records: [PurchaseRecord], now: Date) -> [UnpaidOrder] {
        var buckets: [UnpaidOrder.ID: [PurchaseRecord]] = [:]
        for record in records {
            guard !record.accountId.isEmpty, let rawID = record.orderId,
                  let orderID = Int64(rawID.trimmingCharacters(in: .whitespacesAndNewlines)), orderID > 0 else { continue }
            let key = UnpaidOrder.ID(account: Data(record.accountId.utf8), order: orderID)
            buckets[key, default: []].append(record)
        }
        return buckets.compactMap { key, rows -> UnpaidOrder? in
            guard rows.allSatisfy({ $0.status == "success" && [nil, "", "notPaid"].contains($0.orderStatus) }),
                  let record = rows.first(where: { $0.orderStatus == "notPaid" }) else { return nil }
            let expiries = rows.compactMap(\.expirationTime)
            let deadlines = expiries.map(parseExpiry)
            guard !deadlines.contains(nil) else { return nil }
            let estimated = deadlines.isEmpty
            let deadline: Date?
            if estimated {
                let purchaseDates = rows.map { parseDate($0.purchaseTime) }
                guard !purchaseDates.contains(nil) else { return nil }
                deadline = purchaseDates.compactMap { $0 }.min()?.addingTimeInterval(unpaidValidity)
            } else {
                deadline = deadlines.compactMap { $0 }.min()
            }
            guard let deadline, deadline > now else { return nil }
            return UnpaidOrder(id: key, accountId: record.accountId, planCode: record.planCode,
                               datacenter: record.datacenter, orderId: key.order,
                               amount: record.price?.withTax, currency: record.price?.currencyCode,
                               deadline: deadline, isDeadlineEstimated: estimated)
        }.sorted {
            if $0.deadline != $1.deadline { return $0.deadline < $1.deadline }
            if $0.id.account != $1.id.account { return $0.id.account.lexicographicallyPrecedes($1.id.account) }
            return $0.orderId < $1.orderId
        }
    }

    static let unpaidValidity: TimeInterval = 15 * 24 * 60 * 60

    // MARK: Formatting and dates

    /// 1832 → "1.83s"; 210 → "210ms", same scale switch as the web timing chip.
    static func formatMs(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.2fs", Double(ms) / 1000)
    }

    // Match the whole value before validating the calendar date. The watcher
    // (orderwatch.parseOVHTime) parses zone-less expiries as UTC via time.Parse,
    // unlike the panel's local purchase timestamps handled by parseDate below.
    // Go's 15 layout accepts either hour width, and its space separator
    // consumes a run of ASCII spaces. Keep numeric offsets in canonical range.
    private static let expiryPattern = #/([0-9]{4})-([0-9]{2})-([0-9]{2})(T| +)([01]?[0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9])(?:[.,]([0-9]+))?(?:(Z)|([+-])([01][0-9]|2[0-3]):?([0-5][0-9]))?/#

    private static func parseExpiry(_ value: String) -> Date? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: expiryPattern) else { return nil }
        let (_, year, month, day, separator, hour, minute, second, fraction, utc, sign, offsetHour, offsetMinute) = match.output
        guard (utc == nil && sign == nil) || separator == "T" else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: Int(year), month: Int(month), day: Int(day),
                                        hour: Int(hour), minute: Int(minute), second: Int(second))
        guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return nil }
        let offset = (offsetHour.flatMap { Int($0) } ?? 0) * 3_600 + (offsetMinute.flatMap { Int($0) } ?? 0) * 60
        // Go accepts extra fractional digits but truncates at nanoseconds.
        let seconds = fraction.flatMap { Double("0.\($0.prefix(9))") } ?? 0
        return date.addingTimeInterval(Double(sign == "-" ? offset : -offset)).addingTimeInterval(seconds)
    }

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let internetFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let localMicros: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"
        return formatter
    }()
    private static let localSeconds: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()

    /// The panel writes zone-less local timestamps (`types.NowISO`), while OVH
    /// returns RFC 3339. Accept both and never guess from an unparseable string.
    static func parseDate(_ value: String) -> Date? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return fractionalFormatter.date(from: text)
            ?? internetFormatter.date(from: text)
            ?? localMicros.date(from: text)
            ?? localSeconds.date(from: text)
    }
}

struct QueueTimingEntry: Identifiable, Equatable {
    let key: String
    let timing: QueueTiming
    var id: Data { Data(key.utf8) }
    var isComposite: Bool { key.utf8.contains(0x40) }
}

struct QueueFacets: Equatable {
    let datacenters: [QueueFacetOption]
    let accounts: [QueueFacetOption]
}

struct QueueFacetOption: Equatable, Identifiable {
    let value: String
    let count: Int
    var id: String { value }
}

struct UnpaidOrder: Identifiable, Equatable {
    struct ID: Hashable {
        let account: Data
        let order: Int64
    }

    let id: ID
    let accountId: String
    let planCode: String
    let datacenter: String
    let orderId: Int64
    let amount: Double?
    let currency: String?
    let deadline: Date
    let isDeadlineEstimated: Bool
}

enum QueueStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部", active = "进行中", paused = "已暂停", ended = "已结束"
    var id: String { rawValue }
    func includes(_ status: String) -> Bool {
        switch self {
        case .all: return true
        case .active: return status == "running" || status == "pending"
        case .paused: return status == "paused"
        case .ended: return status == "completed" || status == "failed"
        }
    }
}
