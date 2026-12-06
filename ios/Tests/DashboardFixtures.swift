import Foundation

@MainActor
func testDashboardFixtures() async throws {
    let address = URL(string: "https://panel.example.test:8443/console/")!
    var requests: [URLRequest] = []
    var failQueue = false
    var invalidSession = false
    var locked = false
    let client = PanelAPI(address: address) { request in
        requests.append(request)
        let path = request.url!.path
        var status = 200
        let body: String
        switch path {
        case "/api/auth/status":
            body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        case "/api/auth/login":
            let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String]
            expect(fields == ["username": "fixture-user", "password": "fixture-input"], "existing login payload")
            expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "X-Auth-Token") == nil, "login request is unauthenticated")
            status = locked ? 429 : 200
            body = locked ? #"{"code":"AUTH_RATE_LIMITED"}"# : #"{"success":true,"token":"fixture-session"}"#
        default:
            expect(request.httpMethod == "GET" && request.httpBody == nil, "dashboard uses GET only")
            expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "existing session header")
            if invalidSession {
                status = 401
                body = #"{"code":"INVALID_SESSION"}"#
            } else {
                switch path {
                case "/api/monitor/status":
                    body = #"{"running":true,"check_interval":30,"subscriptions_count":1,"region_issues":[{}]}"#
                case "/api/monitor/subscriptions":
                    body = #"[{"planCode":"demo","datacenters":null,"lastStatus":{"gra":"unavailable"}}]"#
                case "/api/queue":
                    body = failQueue ? "<html>Bad proxy response</html>" : #"[{"id":"t1","planCode":"demo","status":"paused","datacenter":"gra","retryCount":9}]"#
                case "/api/queue/timings":
                    body = failQueue ? "<html>Bad proxy response</html>" : "{}"
                case "/api/servers":
                    expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "showApiServers", value: "true")], "catalog includes availability")
                    body = #"{"servers":[{"planCode":"demo","name":"Demo","cpu":"Demo CPU","datacenters":[{"datacenter":"gra","availability":"unavailable"}],"stockStale":true}],"cacheInfo":{"usingExpiredCache":true}}"#
                default: fatalError("Unexpected API endpoint")
                }
            }
        }
        expect(request.url?.host == address.host && request.url?.port == address.port, "use configured HTTPS origin")
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let dashboard = DashboardModel()
    await dashboard.connect(client)
    expect(dashboard.access == .loginRequired && requests.count == 1, "check auth before protected reads")
    locked = true
    await dashboard.signIn(username: "fixture-user", password: "fixture-input")
    expect(dashboard.access == .loginRequired && dashboard.connectionError == .rateLimited, "rate limit does not trigger further requests")
    locked = false
    await dashboard.signIn(username: "fixture-user", password: "fixture-input")
    expect(dashboard.access == .ready && requests.count == 8, "login loads exactly five GET resources")
    expect(dashboard.catalog.value?.servers.first?.datacenters.first?.availability == "unavailable", "catalog stock fixture")
    expect(dashboard.catalog.value?.cacheInfo?.usingExpiredCache == true && dashboard.catalog.value?.servers.first?.stockStale == true, "server-side stale flags")
    expect(dashboard.monitor.value?.checkInterval == 30 && dashboard.monitor.value?.regionIssues?.count == 1, "monitor status fixture")
    expect(dashboard.subscriptions.value?.first?.lastStatus?["gra"] == "unavailable", "subscription stock fixture")
    expect(dashboard.queue.value?.first?.retryCount == 9, "queue task fixture")
    let lastQueueUpdate = dashboard.queue.updatedAt
    failQueue = true
    await dashboard.refresh()
    expect(dashboard.queue.error == .invalidResponse && dashboard.queue.updatedAt == lastQueueUpdate && dashboard.queue.value?.first?.status == "paused", "malformed refresh preserves stale data and timestamp")
    expect(dashboard.catalog.error == nil, "independent sections remain usable")
    failQueue = false
    await dashboard.refresh()
    expect(dashboard.queue.error == nil && dashboard.queue.updatedAt != nil, "successful retry clears error")
    invalidSession = true
    let lastCount = requests.count
    await dashboard.refresh()
    expect(requests.count == lastCount + 1, "stop asking after an invalid session")
    expect(dashboard.access == .loginRequired && dashboard.queue.value == nil && dashboard.catalog.value == nil, "discard protected data when session expires")

    let redirected = PanelAPI(address: address) { _ in
        (Data(#"{"success":true,"authEnabled":false,"setupRequired":false}"#.utf8), HTTPURLResponse(url: address, statusCode: 302, httpVersion: nil, headerFields: nil)!)
    }
    await dashboard.connect(redirected)
    expect(dashboard.access == .checking && dashboard.connectionError == .redirect, "redirect response is not treated as a valid session")
    var finishOldRead: CheckedContinuation<Void, Never>?
    let slow = PanelAPI(address: address) { request in
        let body: String
        if request.url?.path == "/api/auth/status" {
            body = #"{"success":true,"authEnabled":false,"setupRequired":false}"#
        } else {
            expect(request.url?.path == "/api/monitor/status", "no further reads after disconnect")
            expect(request.value(forHTTPHeaderField: "X-Auth-Token") == nil, "auth-disabled panel uses no credentials")
            await withCheckedContinuation { finishOldRead = $0 }
            body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let oldConnection = Task { await dashboard.connect(slow) }
    while finishOldRead == nil { await Task.yield() }
    expect(dashboard.isRefreshing && dashboard.monitor.value == nil, "first load exposes progress without fake data")
    dashboard.disconnect()
    finishOldRead?.resume()
    await oldConnection.value
    expect(dashboard.access == .unconfigured && dashboard.monitor.value == nil, "in-flight data cannot repopulate disconnected dashboard")
    print("Native dashboard fixture tests passed")
}
