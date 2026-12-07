import Foundation

struct Catalog: Decodable {
    struct CacheInfo: Decodable { let usingExpiredCache: Bool? }
    let servers: [Plan]
    let cacheInfo: CacheInfo?

    func filtered(by query: String) -> [Plan] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return servers }
        return servers.filter { plan in
            var fields = [plan.name, plan.planCode] + [plan.cpu, plan.memory, plan.storage].compactMap { $0 }
            fields += plan.datacenters.flatMap { [$0.datacenter, $0.dcName].compactMap { $0 } }
            let text = fields.joined(separator: " ")
            return terms.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

struct Plan: Decodable, Identifiable {
    struct Site: Decodable {
        let datacenter: String
        let dcName: String?
        let availability: String
        var isAvailable: Bool { availability.range(of: #"\A[0-9]+H(-high|-low)?\z"#, options: .regularExpression) != nil }
        var availabilityLabel: String {
            switch availability {
            case "unavailable": return "无库存"
            case "comingSoon": return "即将上线"
            case "unknown", "": return "未知"
            default: return availability
            }
        }
    }
    let planCode: String
    let name: String
    let cpu: String?
    let memory: String?
    let storage: String?
    let datacenters: [Site]
    let stockStale: Bool?
    var id: String { planCode }
    var title: String { name.isEmpty ? planCode : name }
    var availableSiteCount: Int { datacenters.filter(\.isAvailable).count }
}

struct MonitorStatus: Decodable {
    struct RegionIssue: Decodable { let planCode: String? }
    let running: Bool
    let checkInterval: Int
    let subscriptionsCount: Int
    let regionIssues: [RegionIssue]?

    enum CodingKeys: String, CodingKey {
        case running, checkInterval = "check_interval", subscriptionsCount = "subscriptions_count"
        case regionIssues = "region_issues"
    }
}

struct Subscription: Decodable, Identifiable {
    struct Identity: Hashable {
        let planCode: String
        let options: [String]
    }
    let planCode: String
    let serverName: String?
    let datacenters: [String]?
    let lastStatus: [String: String]?
    let paused: Bool?
    let options: [String]?
    var id: Identity { Identity(planCode: planCode, options: (options ?? []).sorted()) }
}

struct QueueTask: Decodable, Identifiable {
    let id: String
    let planCode: String
    let planName: String?
    let datacenter: String
    let status: String
    let retryCount: Int
    let failureCount: Int?
    let accountId: String?
    let retryInterval: Int?
    let options: [String]?
    let autoPay: Bool?
    let orderId: String?
    let stopReason: String?
    let updatedAt: String?
    let duration: String?
    let coupon: String?
    let preorder: Bool?
    let orderGroup: String?
    let groupLimit: Int?
    let orderPhase: String?

    var title: String { planName.flatMap { $0.isEmpty ? nil : $0 } ?? planCode }
}

struct PurchaseRecord: Decodable, Identifiable {
    struct Price: Decodable { let withTax: Double?; let currencyCode: String? }
    let id: String
    let accountId: String
    let taskId: String?
    let planCode: String
    let datacenter: String
    let status: String
    let orderId: String?
    let orderStatus: String?
    let purchaseTime: String
    let expirationTime: String?
    let duration: String?
    let options: [String]?
    let attemptCount: Int?
    let price: Price?
}

struct OVHOrder: Decodable, Identifiable {
    struct Price: Decodable { let text: String? }
    let orderId: Int64
    let accountId: String
    let date: String
    let orderStatus: String?
    let expirationDate: String?
    let retractionDate: String?
    let priceWithTax: Price?
    var id: Int64 { orderId }
}

struct OrderList {
    let items: [OVHOrder]
    let partialFailures: Int
}

struct PanelAccount: Decodable, Identifiable {
    let id: String
    let name: String
    let zone: String
    var isDefault: Bool? = nil
    var label: String { "\(name) · \(zone) · \(id)" }
}

struct QueueDraft {
    enum Mode: String, CaseIterable { case perDatacenter, total }
    struct Payload: Encodable {
        let account_id: String
        let account_ids: [String]
        let planCode: String
        let datacenters: [String]
        let quantity: Int
        let purchaseMode: Mode.RawValue
        let options: [String]
        let retryInterval: Int?
        let autoPay: Bool
        let duration: String
        let coupon: String?
        var count: Int { account_ids.count * datacenters.count * quantity }
        var orderLimit: Int { purchaseMode == Mode.total.rawValue ? quantity : quantity * datacenters.count }
    }
    var accountIDs: Set<String> = []
    var planCode = ""
    var datacenters = ""
    var quantity = "1"
    var mode: Mode = .perDatacenter
    var options = ""
    var retryInterval = ""
    var autoPay = false
    var duration = "P1M"
    var coupon = ""

    init() {}

    init(stockPlan: Plan, site: Plan.Site? = nil) {
        planCode = stockPlan.planCode
        // This is a draft seed, not a claim that the site is orderable for the chosen account.
        if let site {
            let code = Self.canonicalDatacenter(trim(site.datacenter))
            if QueueAction.allowsID(code) { datacenters = code }
        }
    }

    private static func canonicalDatacenter(_ site: String) -> String {
        let aliases = ["mum": "ynm", "tor": "ca-east-tor-a", "par-a": "eu-west-par-a", "par-b": "eu-west-par-b", "par-c": "eu-west-par-c"]
        let code = site.lowercased()
        return aliases[code] ?? code
    }

    private func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func list(_ value: String) -> [String] { value.components(separatedBy: ",").map(trim) }
    var payload: Payload? {
        let accounts = accountIDs.sorted()
        let plan = trim(planCode)
        let sites = list(datacenters).map(Self.canonicalDatacenter)
        let picked = trim(options).isEmpty ? [] : list(options)
        let interval = Int(trim(retryInterval))
        let term = trim(duration).uppercased()
        let digits = term.dropFirst().dropLast()
        guard (1...60).contains(accounts.count), accounts.allSatisfy(QueueAction.allowsID),
              !plan.isEmpty, plan.utf8.count <= 200,
              !sites.contains(where: { !QueueAction.allowsID($0) }), Set(sites).count == sites.count,
              let qty = Int(trim(quantity)), (1...20).contains(qty), sites.count <= 60 / accounts.count / qty,
              !picked.contains(where: \.isEmpty), Set(picked).count == picked.count,
              trim(retryInterval).isEmpty || interval.map(QueueAction.intervalRange.contains) == true,
              term.first == "P", term.last == "M" || term.last == "Y",
              digits.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(digits), (1...120).contains(n) else { return nil }
        let months = term.last == "Y" ? n * 12 : n
        guard months <= 120 else { return nil }
        return Payload(account_id: accounts[0], account_ids: accounts, planCode: plan, datacenters: sites,
                       quantity: qty, purchaseMode: mode.rawValue, options: picked, retryInterval: interval,
                       autoPay: autoPay, duration: "P\(months)M", coupon: trim(coupon).isEmpty ? nil : trim(coupon))
    }
}

enum QueueAction: Equatable {
    case pause, resume, interval(Int), delete

    static let intervalRange = 1...86400

    static func allowsID(_ id: String) -> Bool {
        !id.isEmpty && !["clear", "bundle", "autopay", "quick-order", "timings"].contains(id.lowercased()) &&
        id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }

    func allowed(for task: QueueTask) -> Bool {
        guard Self.allowsID(task.id) else { return false }
        switch self {
        case .pause: return task.status == "running" || task.status == "pending"
        case .resume: return task.status == "paused" && (task.orderId ?? "").isEmpty
        case .interval(let seconds):
            return ["running", "pending", "paused"].contains(task.status) &&
                Self.intervalRange.contains(seconds) && task.retryInterval != seconds
        case .delete: return true
        }
    }
}

enum PanelError: Error, Equatable, Codable {
    case alreadyOrdered, rescueBootChanged, receiptStorageUnavailable, receiptOutcomeUnknown, burstUnsupported
    case rescueExitUnavailable, rescueExitUntrackable, rescueExitRebootFailed, rescueExitAlreadyRequested, rescueExitBootWriteFailed
    case supportReplyStateConflict
    case offline, invalidResponse, redirect, invalidSession, setupRequired, badCredentials, rateLimited, http(Int)

    var message: String {
        switch self {
        case .burstUnsupported: return "此服务器不支持 Burst。"
        case .receiptStorageUnavailable: return "无法保存本机回执。请解锁设备并刷新；不要重试可能已提交的操作。"
        case .receiptOutcomeUnknown: return "本机保存了提交记录，但未取得操作回执。"
        case .alreadyOrdered: return "任务已下单，不能恢复或改为暂停。"
        case .rescueBootChanged: return "面板未执行救援操作：启动配置已变化或无法复核。请根据最新状态重新核对。"
        case .rescueExitUnavailable: return "面板未提供救援退出 v2（HTTP 404）。不会改用旧接口，请联系管理员。"
        case .rescueExitUntrackable: return "面板确认已写入硬盘启动项，但未返回可追踪的重启任务。重启结果未知。"
        case .rescueExitRebootFailed: return "面板确认已写入硬盘启动项，但未能确认重启请求。"
        case .rescueExitAlreadyRequested: return "面板确认已写入硬盘启动项。OVH 报告已有重启请求，但未返回新任务，无法确认该重启采用的启动项。"
        case .rescueExitBootWriteFailed: return "面板无法确认启动项写入；本次未请求重启。请刷新核对启动项。"
        case .supportReplyStateConflict: return "面板未发送回复：工单状态已变化。请核对最新状态后再决定。"
        case .offline: return "无法连接。请检查网络、面板地址和 HTTPS 证书。"
        case .invalidResponse: return "面板返回了无法读取的数据。请检查当前地址是否支持面板 API。"
        case .redirect: return "API 返回了重定向。请检查面板地址或反向代理配置。"
        case .invalidSession: return "原生会话已失效，请重新登录。"
        case .setupRequired: return "请先在网页控制台完成面板初始化。"
        case .badCredentials: return "登录失败，请检查用户名和密码。"
        case .rateLimited: return "请求过于频繁，请稍后手动重试。"
        case .http(let code): return "面板请求失败（HTTP \(code)）。"
        }
    }
}

// No cookies, disk cache, credential storage, redirects or raw server error messages.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
struct PanelAPI {
    typealias Transport = @MainActor (URLRequest) async throws -> (Data, URLResponse)
    let address: URL
    private let transport: Transport

    init(address: URL, transport: @escaping Transport) {
        self.address = address
        self.transport = transport
    }

    init(address: URL) {
        self.init(address: address) { try await Self.session.data(for: $0) }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    struct AuthStatus: Decodable {
        let success: Bool
        let authEnabled: Bool
        let setupRequired: Bool
    }
    private struct Login: Encodable {
        let username: String
        let password: String
    }
    private struct LoginResult: Decodable {
        let success: Bool
        let token: String
    }
    private struct ErrorCode: Decodable { let code: String? }

    func authStatus() async throws -> AuthStatus {
        let result: AuthStatus = try await send("/api/auth/status")
        guard result.success else { throw PanelError.invalidResponse }
        return result
    }

    func signIn(username: String, password: String) async throws -> String {
        let result: LoginResult = try await send("/api/auth/login", body: JSONEncoder().encode(Login(username: username, password: password)))
        guard result.success, !result.token.isEmpty,
              result.token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PanelError.invalidResponse }
        return result.token
    }

    func catalog(_ token: String?) async throws -> Catalog {
        try await send("/api/servers", token: token, query: [URLQueryItem(name: "showApiServers", value: "true")])
    }
    func monitor(_ token: String?) async throws -> MonitorStatus {
        try await send("/api/monitor/status", token: token)
    }
    func subscriptions(_ token: String?) async throws -> [Subscription] {
        try await send("/api/monitor/subscriptions", token: token)
    }
    func queue(_ token: String?) async throws -> [QueueTask] {
        try await send("/api/queue", token: token)
    }

    private struct TimingsEnvelope: Decodable { let timings: QueueTimings? }

    /// Read-only snapshot. The map decoder drops malformed entries individually.
    func timings(_ token: String?) async throws -> QueueTimings {
        let result: TimingsEnvelope = try await send("/api/queue/timings", token: token)
        return result.timings ?? QueueTimings()
    }

    struct MonitorPauseReceipt: Decodable {
        let status: String
        let paused: Bool
        let pausedTasks: Int
        let heldTaskIds: [String]?
    }
    private struct MonitorPause: Encodable { let optionsKey: String; let paused: Bool }
    func setMonitorPaused(_ id: Subscription.Identity, paused: Bool, token: String?) async throws -> MonitorPauseReceipt {
        guard QueueAction.allowsID(id.planCode), id.options.allSatisfy({ !$0.isEmpty && !$0.contains(",") }) else {
            throw PanelError.invalidResponse
        }
        let optionsKey = id.options.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.joined(separator: ",")
        let body = try JSONEncoder().encode(MonitorPause(optionsKey: optionsKey, paused: paused))
        let result: MonitorPauseReceipt = try await send("/api/monitor/subscriptions/\(id.planCode)/pause", token: token, body: body)
        guard result.status == "success", result.paused == paused, result.pausedTasks >= 0 else { throw PanelError.invalidResponse }
        return result
    }

    func history(_ token: String?) async throws -> [PurchaseRecord] {
        try await send("/api/purchase-history", token: token)
    }

    func orders(accountID: String, token: String?) async throws -> OrderList {
        var failures = 0
        let items: [OVHOrder] = try await send("/api/ovh/account/orders", token: token,
                                               query: [URLQueryItem(name: "account", value: accountID)]) { response, _ in
            failures = max(0, Int(response.value(forHTTPHeaderField: "X-Partial-Failures") ?? "") ?? 0)
        }
        guard items.allSatisfy({ $0.accountId == accountID && $0.orderId > 0 }),
              Set(items.map(\.id)).count == items.count else { throw PanelError.invalidResponse }
        return OrderList(items: items, partialFailures: failures)
    }

    private struct Accounts: Decodable { let accounts: [PanelAccount] }
    func accounts(_ token: String?) async throws -> [PanelAccount] {
        let result: Accounts = try await send("/api/accounts", token: token)
        guard Set(result.accounts.map(\.id)).count == result.accounts.count else { throw PanelError.invalidResponse }
        return result.accounts
    }

    private struct CreationReceipt: Decodable { let status: String; let id: String; let ids: [String]; let count: Int }
    func createQueue(_ payload: QueueDraft.Payload, token: String?) async throws -> Int {
        let receipt: CreationReceipt = try await send("/api/queue", token: token, body: JSONEncoder().encode(payload))
        guard receipt.status == "success", receipt.count == payload.count, receipt.ids.count == receipt.count,
              receipt.ids.first == receipt.id, receipt.ids.allSatisfy(QueueAction.allowsID),
              Set(receipt.ids).count == receipt.count else { throw PanelError.invalidResponse }
        return receipt.count
    }

    private struct QueueReceipt: Decodable { let status: String }
    private struct StatusChange: Encodable { let status: String }
    private struct IntervalChange: Encodable { let retryInterval: Int }

    func changeQueue(_ task: QueueTask, action: QueueAction, token: String?) async throws {
        guard action.allowed(for: task) else { throw PanelError.invalidResponse }
        let path = "/api/queue/\(task.id)"
        let result: QueueReceipt
        switch action {
        case .pause, .resume:
            let body = try JSONEncoder().encode(StatusChange(status: action == .pause ? "paused" : "running"))
            result = try await send(path + "/status", token: token, method: "PUT", body: body)
        case .interval(let seconds):
            let body = try JSONEncoder().encode(IntervalChange(retryInterval: seconds))
            result = try await send(path + "/interval", token: token, method: "PUT", body: body)
        case .delete:
            result = try await send(path, token: token, method: "DELETE")
        }
        guard result.status == "success" else { throw PanelError.invalidResponse }
    }

    func logs(_ token: String?) async throws -> [PanelLog] {
        let rows: [PanelLog] = try await send("/api/logs", token: token)
        guard Set(rows.map(\.id)).count == rows.count else { throw PanelError.invalidResponse }
        return rows
    }

    func vpsStatus(_ token: String?) async throws -> MonitorStatus {
        try await send("/api/vps-monitor/status", token: token)
    }

    func vpsSubscriptions(_ token: String?) async throws -> [VPSSubscription] {
        let rows: [VPSSubscription] = try await send("/api/vps-monitor/subscriptions", token: token)
        guard Set(rows.map(\.id)).count == rows.count else { throw PanelError.invalidResponse }
        return rows
    }

    private struct VPSCatalog: Decodable { let subsidiary: String; let models: [VPSModel] }
    func vpsModels(_ subsidiary: String, token: String?) async throws -> [VPSModel] {
        guard VPSConfig.region(subsidiary) != nil else { throw PanelError.invalidResponse }
        let catalog: VPSCatalog = try await send("/api/vps-monitor/models", token: token,
            query: [URLQueryItem(name: "subsidiary", value: subsidiary)])
        guard catalog.subsidiary == subsidiary, Set(catalog.models.map(\.id)).count == catalog.models.count else {
            throw PanelError.invalidResponse
        }
        return catalog.models
    }

    func vpsHistory(_ id: String, token: String?) async throws -> [VPSHistory] {
        guard QueueAction.allowsID(id) else { throw PanelError.invalidResponse }
        return try await send("/api/vps-monitor/subscriptions/\(id)/history", token: token)
    }

    private struct VPSCheckBody: Encodable { let ovhSubsidiary: String }
    func checkVPS(plan: String, subsidiary: String, token: String?) async throws -> VPSCheck {
        guard QueueAction.allowsID(plan), let region = VPSConfig.region(subsidiary) else { throw PanelError.invalidResponse }
        let result: VPSCheck = try await send("/api/vps-monitor/check/\(plan)", token: token,
            body: JSONEncoder().encode(VPSCheckBody(ovhSubsidiary: subsidiary)))
        guard result.status == "success", result.ovhSubsidiary == subsidiary, result.region == region else {
            throw PanelError.invalidResponse
        }
        return result
    }

    private struct VPSInterval: Encodable { let interval: Int }
    private struct VPSCreate: Encodable {
        let planCode: String
        let config: VPSConfig
        func encode(to encoder: Encoder) throws {
            try config.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(planCode, forKey: .planCode)
        }
        enum CodingKeys: String, CodingKey { case planCode }
    }

    func changeWatch(_ change: WatchChange, token: String?) async throws -> Bool {
        let result: QueueReceipt
        switch change {
        case .clearLogs: result = try await send("/api/logs", token: token, method: "DELETE")
        case .clearVPS: result = try await send("/api/vps-monitor/subscriptions/clear", token: token, method: "DELETE")
        case .deleteVPS(let id):
            guard QueueAction.allowsID(id) else { throw PanelError.invalidResponse }
            result = try await send("/api/vps-monitor/subscriptions/\(id)", token: token, method: "DELETE")
        case .vpsRunning(let running):
            result = try await send("/api/vps-monitor/\(running ? "start" : "stop")", token: token, method: "POST")
            if running && result.status == "info" { return false }
        case .vpsInterval(let seconds):
            guard VPSConfig.intervalValid(seconds) else { throw PanelError.invalidResponse }
            result = try await send("/api/vps-monitor/interval", token: token, method: "PUT",
                body: JSONEncoder().encode(VPSInterval(interval: seconds)))
        case .saveVPS(let id, let plan, let config):
            guard config.valid, QueueAction.allowsID(plan) else { throw PanelError.invalidResponse }
            if let id {
                guard QueueAction.allowsID(id) else { throw PanelError.invalidResponse }
                result = try await send("/api/vps-monitor/subscriptions/\(id)", token: token, method: "PUT",
                    body: JSONEncoder().encode(config))
            } else {
                result = try await send("/api/vps-monitor/subscriptions", token: token,
                    body: JSONEncoder().encode(VPSCreate(planCode: plan, config: config)))
                if result.status == "warning" { return true }
            }
        case .checkVPS: throw PanelError.invalidResponse // Probe result is handled separately.
        }
        guard result.status == "success" else { throw PanelError.invalidResponse }
        return false
    }

    func send<T: Decodable>(_ path: String, token: String? = nil, method: String? = nil, body: Data? = nil,
                            query: [URLQueryItem]? = nil, inspect: ((HTTPURLResponse, Data) throws -> Void)? = nil,
                            inspectHTTPError: ((Data) throws -> Void)? = nil,
                            mapHTTPError: ((Int, String?, Data) -> PanelError?)? = nil,
                            formEncodedQuery: Bool = false, timeout: TimeInterval = 20) async throws -> T {
        // The web client uses origin-root /api even when its entry URL contains a path.
        guard PanelAddress.isHTTPS(address), var parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else {
            throw PanelError.invalidResponse
        }
        parts.path = path
        parts.queryItems = query
        if formEncodedQuery {
            // Go parses '+' as space and rejects raw ';'. Work on the already encoded query.
            parts.percentEncodedQuery = parts.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
                .replacingOccurrences(of: ";", with: "%3B")
        }
        parts.fragment = nil
        guard let url = parts.url else { throw PanelError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue(token, forHTTPHeaderField: "X-Auth-Token") }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await transport(request)
        } catch {
            throw PanelError.offline
        }
        guard let http = response as? HTTPURLResponse else { throw PanelError.invalidResponse }
        let status = http.statusCode
        if (300..<400).contains(status) { throw PanelError.redirect }
        guard (200..<300).contains(status) else {
            try inspectHTTPError?(data)
            let code = (try? JSONDecoder().decode(ErrorCode.self, from: data))?.code
            if let error = mapHTTPError?(status, code, data) { throw error }
            switch (status, code) {
            case (401, "INVALID_SESSION"), (401, "NO_SESSION"): throw PanelError.invalidSession
            case (401, "SETUP_REQUIRED"), (409, "SETUP_REQUIRED"): throw PanelError.setupRequired
            case (403, "AUTH_BAD_CREDENTIALS"): throw PanelError.badCredentials
            case (409, "QUEUE_ALREADY_ORDERED"): throw PanelError.alreadyOrdered
            case (429, _): throw PanelError.rateLimited
            default: throw PanelError.http(status)
            }
        }
        try inspect?(http, data)
        guard let result = try? JSONDecoder().decode(T.self, from: data) else { throw PanelError.invalidResponse }
        return result
    }
}
