import Foundation

@MainActor
func testWatchFixtures() async throws {
    let address = URL(string: "https://watch.example.test/panel")!
    var deletes = 0
    var reads = 0
    var malformed = false
    var accountsRequireLogin = false
    var hold = false
    var release: CheckedContinuation<Void, Never>?
    let model = DashboardModel()
    let api = PanelAPI(address: address) { request in
        let body: String
        var status = 200
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/api/auth/status"): body = #"{"success":true,"authEnabled":false,"setupRequired":false}"#
        case ("GET", "/api/monitor/status"): body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        case ("GET", "/api/monitor/subscriptions"), ("GET", "/api/queue"): body = "[]"
        case ("GET", "/api/queue/timings"): body = "{}"
        case ("GET", "/api/servers"): body = #"{"servers":[]}"#
        case ("GET", "/api/accounts"):
            if accountsRequireLogin { status = 401; body = #"{"code":"INVALID_SESSION"}"# }
            else { body = #"{"accounts":[{"id":"fixture-a","name":"A","zone":"IE"}]}"# }
        case ("GET", "/api/server-control/list"):
            expect(request.url?.query == "account=fixture-a", "dashboard management connection uses explicit account")
            body = #"{"success":true,"servers":[]}"#
        case ("GET", "/api/server-control/aliases"): body = "{}"
        case ("GET", "/api/logs"):
            reads += 1
            if hold { await withCheckedContinuation { release = $0 } }
            body = malformed ? "{}" : #"[{"id":"1","timestamp":"2026-01-01T00:00:00Z","level":"INFO","message":"Client 192.0.2.1 and 2001:db8::1","source":"system"}]"#
        case ("DELETE", "/api/logs"):
            deletes += 1; status = 500; body = "{}"
        default: fatalError("unexpected fixture request: \(request)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    await model.connect(api)
    await model.refresh(.logs)
    expect(model.logs.value?.count == 1, "log snapshots decode a bare array")
    let shown = model.logs.value![0].display(masked: true)
    expect(!shown.message.contains("192.0.2.1") && !shown.message.contains("2001:db8::1"), "mask IPv4 and compressed IPv6")
    let privateLog = PanelLog(id: "sample", timestamp: "", level: "WARNING",
                              message: "probe https://[::ffff:192.0.2.20]:443 and ip-192-0-2-21", source: "192.0.2.22")
    expect(!privateLog.matches("192", level: "", masked: true), "masked messages and sources are not searchable by raw address")
    expect(privateLog.matches("PROBE", level: "WARNING", masked: true) && !privateLog.matches("probe", level: "INFO", masked: false),
           "log search is case-insensitive and respects severity")
    malformed = true
    await model.refresh(.logs)
    expect(model.logs.error == .invalidResponse && model.logs.value?.count == 1, "failed refresh retains the last log snapshot")
    expect(model.prepareWatch(.clearLogs) == nil, "stale logs cannot authorize clear")
    malformed = false
    await model.refresh(.logs)
    let cancelled = model.prepareWatch(.clearLogs)!
    model.cancelWatch(cancelled)
    await model.confirmWatch(cancelled)
    expect(deletes == 0, "cancel is inert")
    let approval = model.prepareWatch(.clearLogs)!
    let before = reads
    await model.confirmWatch(approval)
    await model.confirmWatch(approval)
    expect(deletes == 1 && reads == before + 1, "ambiguous clear reconciles exactly once without write retry")
    let expired = model.prepareWatch(.clearLogs)!
    await model.management.loadAccounts()
    expect(model.management.accountID == "fixture-a" && model.management.services.value?.isEmpty == true,
           "dashboard session connects service management for a no-auth panel")
    accountsRequireLogin = true
    await model.management.loadAccounts()
    await model.confirmWatch(expired)
    expect(deletes == 1 && model.logs.value == nil && model.watchApproval == nil &&
           model.access == .loginRequired && model.management.accountID == nil,
           "management expiry resets the dashboard, watch snapshots and approvals")
    accountsRequireLogin = false
    await model.connect(api)
    hold = true
    let pending = Task { await model.refresh(.logs) }
    while release == nil { await Task.yield() }
    model.disconnect()
    release?.resume()
    await pending.value
    expect(model.logs.value == nil && !model.isRefreshing, "late reads cannot repopulate a disconnected session")
    print("Logs fixtures passed")
}
