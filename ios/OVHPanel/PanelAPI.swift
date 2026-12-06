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

    var title: String { planName.flatMap { $0.isEmpty ? nil : $0 } ?? planCode }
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

enum PanelError: Error, Equatable {
    case alreadyOrdered
    case offline, invalidResponse, redirect, invalidSession, setupRequired, badCredentials, rateLimited, http(Int)

    var message: String {
        switch self {
        case .alreadyOrdered: return "任务已下单，不能恢复或改为暂停。"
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

    private func send<T: Decodable>(_ path: String, token: String? = nil, method: String? = nil, body: Data? = nil,
                                    query: [URLQueryItem]? = nil) async throws -> T {
        // The web client uses origin-root /api even when its entry URL contains a path.
        guard PanelAddress.isHTTPS(address), var parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else {
            throw PanelError.invalidResponse
        }
        parts.path = path
        parts.queryItems = query
        parts.fragment = nil
        guard let url = parts.url else { throw PanelError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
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
            let code = (try? JSONDecoder().decode(ErrorCode.self, from: data))?.code
            switch (status, code) {
            case (401, "INVALID_SESSION"), (401, "NO_SESSION"): throw PanelError.invalidSession
            case (401, "SETUP_REQUIRED"), (409, "SETUP_REQUIRED"): throw PanelError.setupRequired
            case (403, "AUTH_BAD_CREDENTIALS"): throw PanelError.badCredentials
            case (409, "QUEUE_ALREADY_ORDERED"): throw PanelError.alreadyOrdered
            case (429, _): throw PanelError.rateLimited
            default: throw PanelError.http(status)
            }
        }
        guard let result = try? JSONDecoder().decode(T.self, from: data) else { throw PanelError.invalidResponse }
        return result
    }
}
