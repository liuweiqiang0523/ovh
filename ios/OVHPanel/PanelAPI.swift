import Foundation

struct Catalog: Decodable {
    struct CacheInfo: Decodable { let usingExpiredCache: Bool? }
    let servers: [Plan]
    let cacheInfo: CacheInfo?
}

struct Plan: Decodable, Identifiable {
    struct Site: Decodable {
        let datacenter: String
        let dcName: String?
        let availability: String
    }
    let planCode: String
    let name: String
    let cpu: String?
    let memory: String?
    let storage: String?
    let datacenters: [Site]
    let stockStale: Bool?
    var id: String { planCode }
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
}

enum PanelError: Error, Equatable {
    case offline, invalidResponse, redirect, invalidSession, setupRequired, badCredentials, rateLimited, http(Int)

    var message: String {
        switch self {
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

    private func send<T: Decodable>(_ path: String, token: String? = nil, body: Data? = nil,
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
        if let body {
            request.httpMethod = "POST"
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
            case (429, _): throw PanelError.rateLimited
            default: throw PanelError.http(status)
            }
        }
        guard let result = try? JSONDecoder().decode(T.self, from: data) else { throw PanelError.invalidResponse }
        return result
    }
}
