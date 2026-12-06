import Foundation

private func testInventoryProjection() throws {
    func row(_ fields: [String: String]) throws -> InventoryAccount {
        let data = try JSONSerialization.data(withJSONObject: fields.merging(["id": "fixture"]) { current, _ in current })
        return try JSONDecoder().decode(InventoryAccount.self, from: data)
    }

    let marker = "synthetic-private-field"
    let unknown = try row(["endpoint": marker, "zone": marker, "iam": marker,
                           "createdAt": "2026-01-01T00:00:00Z\(marker)", "fingerprint": marker])
    var failures: [String] = []
    func check(_ passed: Bool, _ reason: String) { if !passed { failures.append(reason) } }
    check(!String(describing: unknown).contains(marker), "unknown metadata must not survive decoding")
    for profiles in [nil, [.default], [.default, .chrome]] as [[AccountFingerprintID]?] {
        check(!unknown.fingerprintLabel(profiles: profiles).contains(marker), "server profile list must not authorize arbitrary display text")
    }
    for endpoint in ["ovh-eu", "ovh-us", "ovh-ca", "kimsufi-eu", "kimsufi-ca", "soyoustart-eu", "soyoustart-ca"] {
        let account = try row(["endpoint": endpoint, "createdAt": "2026-01-01T00:00:00.123456789Z"])
        check(account.endpoint == endpoint, "supported endpoint alias was lost")
        check(account.createdAt != nil, "valid offset timestamp must parse")
    }
    let panelTimestamp = try row(["createdAt": "2026-01-01T02:03:04.123456"])
    check(panelTimestamp.createdAt?.label == "2026-01-01T02:03:04（面板本地时间）", "accept the panel's timezone-less NowISO creation timestamp")
    let unsupportedAlias = try row(["endpoint": "kimsufi-us"])
    check(unsupportedAlias.endpoint == nil, "reject invented brand aliases")
    let invalidDay = try row(["createdAt": "2026-02-30T00:00:00Z"])
    check(invalidDay.createdAt == nil, "reject invalid calendar dates")
    let healthRow = try JSONDecoder().decode(ProxyHealthRow.self, from: Data(#"{"id":"a","fails":3,"tripped":true,"trippedAt":"2026-01-02T03:04:05+08:00","lastFailAt":"synthetic-private-field"}"#.utf8))
    check(healthRow.trippedAt == ISO8601DateFormatter().date(from: "2026-01-01T19:04:05Z") && healthRow.lastFailAt == nil, "health times must be parsed, not echoed")
    for input in ["https://host%2Fpath:443", "https://host%40name:443", "https://host%3A443:443",
                  "https://host%23fragment:443", "https://host%3Fquery:443", "https://host%255Cother:443",
                  "https://host%0Aname:443", "https://[fe80::1%25en0]:443", "https://[invalid]:443",
                  "https://2001:db8::1:443", "ftp://host:443", "https://host:0", "https://host:99999",
                  "https://host:", "https://host", "https://host:+443", "https://bad..host:443",
                  "https://256.0.0.1:443", "https://-bad:443", "https://bad_host:443",
                  "https://user@other@host:443"] {
        let account = try row(["proxyUrl": input])
        check(account.egress == .unreadableProxy, "invalid proxy authority accepted: \(input)")
    }
    for (input, expected) in [
        ("HTTPS://user%40test:synthetic-private-field@[2001:db8::a]:443/synthetic-private-field?q=synthetic-private-field#synthetic-private-field", "https://[2001:db8::a]:443"),
        ("https://actual:443/\u{0301}@other:8443", "https://actual:443"),
        ("http://127.0.0.1:3128/path", "http://127.0.0.1:3128"),
        ("socks5h://Proxy.Example.test.:1080", "socks5h://proxy.example.test.:1080")
    ] {
        let account = try row(["proxyUrl": input])
        check(account.egressLabel(hidden: false) == "代理 · " + expected, "valid proxy must retain only its canonical authority")
        check(!String(describing: account).contains(marker), "proxy suffix must not be retained")
    }
    for fields in [[:], ["proxyUrl": ""], ["proxyUrl": "  "]] {
        let account = try row(fields)
        check(account.egressLabel(hidden: false) == "未报告可读代理（不代表直连）", "empty projection cannot prove direct egress")
    }
    expect(failures.isEmpty, failures.joined(separator: "; "))
}

@MainActor
func testAccountInventoryReads() async throws {
    try testInventoryProjection()
    let address = URL(string: "https://inventory.example.test:8443/console")!
    var status = 200
    var accountsBody = #"""
        {"accounts":[
          {"id":"acct-a","name":"Main","zone":"IE","endpoint":"ovh-eu","iam":"go-ovh-ie","isDefault":true,
           "createdAt":"2026-01-01T00:00:00Z","appKey":"abc••••••xyz","appSecret":"def••••••uvw",
           "consumerKey":"ghi••••••rst","proxyUrl":"socks5://proxyuser:***@proxy.example.test:1080",
           "fingerprint":"chrome-like"},
          {"id":"acct-b","name":"US","zone":"US","endpoint":"ovh-us","iam":"go-ovh-us","isDefault":false,
           "appKey":"","appSecret":"","consumerKey":"","fingerprint":""},
          {"id":"acct-c","name":"  ","zone":"","endpoint":"","iam":"","isDefault":null,
           "appSecret":"z••••••w","consumerKey":"q••••••v","proxyUrl":"(无法解析的代理地址)","fingerprint":"weird"}
        ],"total":3}
        """#
    var healthBody = #"""
        {"success":true,"profiles":["default","chrome-like","firefox-like","legacy-http1","synthetic-private-field"],"accounts":[
          {"id":"acct-a","name":"Main","zone":"IE","usingProxy":true,"proxy":"socks5://proxyuser:***@proxy.example.test:1080",
           "fingerprint":"chrome-like","tripped":true,"fails":3,"trippedAt":"2026-01-02T03:04:05Z","lastFailAt":"2026-01-02T03:04:00Z"},
          {"id":"acct-b","name":"US","zone":"US","usingProxy":false,"proxy":"","fingerprint":"","tripped":false,"fails":0},
          {"id":"ghost","name":"Gone","zone":"IE","usingProxy":false,"proxy":"","fingerprint":"","tripped":false,"fails":1}
        ]}
        """#
    var requests: [(method: String, path: String, query: String?, body: Data?, auth: String?, timeout: TimeInterval)] = []
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(url.host == address.host && url.port == 8443, "inventory keeps the panel origin and port")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "inventory never writes")
        requests.append((request.httpMethod ?? "", url.path, url.query,
                         request.httpBody, request.value(forHTTPHeaderField: "X-Auth-Token"),
                         request.timeoutInterval))
        let code = status
        let json = url.path == "/api/accounts" ? accountsBody : healthBody
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }

    let rows = try await api.accountInventory("session-token")
    expect(requests.count == 1 && requests[0].path == "/api/accounts" && requests[0].query == nil,
           "account inventory uses the exact origin-root route")
    expect(requests[0].auth == "session-token" && requests[0].timeout == 20,
           "inventory carries the native session and default timeout")
    expect(rows.map(\.id) == ["acct-a", "acct-b", "acct-c"], "preserve server order, default first")

    let main = rows[0]
    expect(main.credentials == .reportedPresent, "all credential fields were reported nonempty")
    expect(main.egress == .proxy(ProxySummary(scheme: "socks5", host: "proxy.example.test", port: 1080)),
           "proxy reduced to scheme and host/port")
    expect(main.egressLabel(hidden: false) == "代理 · socks5://proxy.example.test:1080",
           "egress summary shows no username or password")
    expect(main.egressLabel(hidden: true) == "代理 · 主机已隐藏（socks5）", "privacy hides the proxy host")
    expect(main.fingerprintLabel(profiles: [.default, .chrome]) == "chrome-like", "known fingerprint name")

    let us = rows[1]
    expect(us.credentials == .reportedEmpty, "at least one credential field was reported empty")
    expect(us.egress == .noReadableProxy, "absent proxyUrl does not prove direct egress")
    expect(us.fingerprintLabel(profiles: [.default]) == "default（未指定）", "empty fingerprint means default")

    let partial = rows[2]
    expect(partial.displayName == "未命名账户", "blank name is not rendered as an empty account")
    expect(partial.credentials == .unknown, "an omitted credential field is unknown, not saved")
    expect(partial.isDefault == nil, "omitted default marker stays unknown")
    expect(partial.egress == .unreadableProxy, "unparseable proxy is not treated as direct")
    expect(partial.egressLabel(hidden: false) == "报告了代理值 · 地址无法解析", "raw unparseable proxy is never shown")
    expect(partial.fingerprintLabel(profiles: [.default, .chrome]) == "未知指纹（未显示原值）",
           "unknown profile has a fixed label")
    expect(partial.fingerprintLabel(profiles: nil) == "未知指纹（未显示原值）",
           "unknown profile label never contains the raw value")
    expect(main.fingerprintLabel(profiles: nil) == "指纹未确认（清单不可用）", "known profile requires a readable list")

    expect(main.credentialLabel() == "面板报告三项均非空（未验证）", "nonempty fields are a report, not proof of valid or saved credentials")

    let rendered = String(describing: rows)
    for secret in ["abc••••••xyz", "def••••••uvw", "ghi••••••rst", "z••••••w", "q••••••v",
                   "proxyuser", "***", "无法解析的代理地址"] {
        expect(!rendered.contains(secret), "masked or raw credential/proxy text is not retained: \(secret)")
    }

    let health = try await api.accountProxyHealth("session-token")
    expect(requests.count == 2 && requests[1].path == "/api/accounts/proxy-status" && requests[1].query == nil,
           "health uses the exact origin-root route")
    expect(health.profiles == [.default, .chrome, .firefox, .legacy], "retain only the built-in profile IDs")
    expect(health.health["acct-a"] == AccountHealth(fails: 3, tripped: true,
                                                    trippedAt: ISO8601DateFormatter().date(from: "2026-01-02T03:04:05Z"),
                                                    lastFailAt: ISO8601DateFormatter().date(from: "2026-01-02T03:04:00Z")), "exact tripped health")
    expect(health.health["acct-b"] == AccountHealth(fails: 0, tripped: false, trippedAt: nil, lastFailAt: nil),
           "zero failures is distinct from an unread row")
    expect(health.health["ghost"] != nil, "unmatched health rows are kept but cannot invent an account")
    expect(AccountHealthPresentation.label(health.health["acct-a"], readFailed: false)
        == "已跳闸（连续失败 3 次），自 2026-01-02T03:04:05Z", "tripped label includes the failure count and time")
    expect(AccountHealthPresentation.label(health.health["acct-b"], readFailed: false)
        == "当前失败计数为 0（非连通性检测）", "zero failures does not claim connectivity or history")
    expect(AccountHealthPresentation.label(nil, readFailed: true) == "未知（读取失败，不代表正常）",
           "a failed health read is never healthy")
    expect(AccountHealthPresentation.label(nil, readFailed: false) == "未知（未返回该账户）",
           "a missing row is unknown, not healthy")

    // Missing total is tolerated; contradictory metadata is not.
    accountsBody = #"{"accounts":[{"id":"only","name":"Only","isDefault":false}]}"#
    let partialEnvelope = try await api.accountInventory(nil)
    expect(partialEnvelope.count == 1 && partialEnvelope[0].credentials == .unknown,
           "missing optional envelope/account fields stay readable and explicitly unknown")

    accountsBody = #"{"accounts":[{"id":"a","isDefault":false}],"total":2}"#
    healthBody = #"{"success":true,"accounts":[],"profiles":[]}"#
    for body in [#"{"accounts":[{"id":"a","isDefault":false},{"id":"a","isDefault":false}],"total":2}"#,
                 #"{"accounts":[{"id":"a","isDefault":true},{"id":"b","isDefault":true}],"total":2}"#,
                 #"{"accounts":[{"id":"","isDefault":false}],"total":1}"#,
                 #"{"accounts":null,"total":0}"#] {
        accountsBody = body
        do { _ = try await api.accountInventory(nil); fatalError("invalid account envelope") }
        catch let error as PanelError { expect(error == .invalidResponse, "contradictory account envelope fails closed") }
    }
    accountsBody = #"{"accounts":[{"id":"a","isDefault":false}],"total":1}"#
    for body in [#"{"success":false,"accounts":[],"profiles":[]}"#,
                 #"{"success":true,"accounts":[{"id":"a","fails":0,"tripped":false},{"id":"a","fails":0,"tripped":false}]}"#,
                 #"{"success":true,"accounts":[{"id":"a","fails":-1,"tripped":false}]}"#,
                 #"{"success":true,"accounts":[{"id":"a","fails":0,"tripped":true}]}"#,
                 #"{"success":true,"accounts":[{"id":"a","fails":0}]}"#,
                 #"{"success":true,"accounts":[{"id":"","fails":0,"tripped":false}]}"#,
                 #"{"success":true,"accounts":[],"profiles":["default","default"]}"#,
                 #"{"accounts":[]}"#] {
        healthBody = body
        do { _ = try await api.accountProxyHealth(nil); fatalError("invalid health envelope") }
        catch let error as PanelError { expect(error == .invalidResponse, "contradictory health envelope fails closed") }
    }
    accountsBody = "not json"; healthBody = "{}"
    do { _ = try await api.accountInventory(nil); fatalError("malformed accounts") }
    catch let error as PanelError { expect(error == .invalidResponse, "malformed account JSON is unreadable") }
    for (code, json, expected) in [(500, "{}", PanelError.http(500)), (401, #"{"code":"INVALID_SESSION"}"#, .invalidSession)] {
        status = code; accountsBody = json
        do { _ = try await api.accountInventory(nil); fatalError("failed accounts") }
        catch let error as PanelError { expect(error == expected, "account HTTP failures preserved") }
    }
    status = 200
    expect(requests.allSatisfy { $0.method == "GET" && $0.body == nil }, "every inventory request stayed a read")
    print("Account inventory transport fixtures passed")
}

// Each request captures its response before suspending, and two paths can
// remain suspended concurrently. No sleeps or reliance on completion order.
@MainActor
private func testAccountInventoryRefreshGeneration() async {
    let accountsPath = "/api/accounts"
    let healthPath = "/api/accounts/proxy-status"
    let success = #"{"success":true,"profiles":["default"],"accounts":[{"id":"a","fails":3,"tripped":true}]}"#
    let invalid = #"{"code":"INVALID_SESSION"}"#
    var responses: [String: (Int, String)] = [:]
    var held: [String: CheckedContinuation<Void, Never>] = [:]
    var requestCount = 0
    let api = PanelAPI(address: URL(string: "https://inventory.example.test")!) { request in
        requestCount += 1
        let url = request.url!
        let (status, json) = responses.removeValue(forKey: url.path) ?? (200,
            url.path == accountsPath ? #"{"accounts":[{"id":"a","name":"Current"}]}"# : success)
        await withCheckedContinuation { held[url.path] = $0 }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    var expirations: [PanelError] = []
    let model = AccountInventoryModel { expirations.append($0) }
    model.connect(api, token: "fixture-session")
    func waitFor(_ path: String) async {
        while held[path] == nil { await Task.yield() }
    }
    func release(_ path: String) { held.removeValue(forKey: path)!.resume() }
    var failures: [String] = []
    for (status, json, reopen) in [(401, invalid, false), (200, success, false), (502, "{}", false), (401, invalid, true)] {
        responses[healthPath] = (status, json)
        let old = Task { await model.enter() }
        await waitFor(accountsPath); release(accountsPath)
        await waitFor(healthPath)
        if reopen { model.leave() }
        let current = Task {
            if reopen { await model.enter() } else { await model.refresh() }
        }
        await waitFor(accountsPath)
        let previousExpirations = expirations.count
        release(healthPath); await old.value
        if expirations.count != previousExpirations || !model.isLoading || model.health.error != nil || model.health.value != nil {
            failures.append("old health HTTP \(status) (reopen: \(reopen)) must not publish, expire or clear loading while newer accounts is suspended")
        }
        release(accountsPath)
        await waitFor(healthPath); release(healthPath); await current.value
        expect(!model.isLoading && model.accounts.value?.first?.displayName == "Current" && model.health.value?.health["a"]?.fails == 3,
               "current refresh completes both reads and clears loading")
    }

    for (path, status) in [(accountsPath, 401), (healthPath, 401), (accountsPath, 200), (healthPath, 200)] {
        if status == 401 { responses[path] = (status, invalid) }
        let cancelled = Task { await model.refresh() }
        await waitFor(accountsPath)
        if path == healthPath { release(accountsPath); await waitFor(healthPath) }
        let previousExpirations = expirations.count
        let previousCount = requestCount
        cancelled.cancel()
        release(path); await cancelled.value
        let publishesValue = path == accountsPath ? model.accounts.value != nil : model.health.value != nil
        if publishesValue || expirations.count != previousExpirations || model.isLoading || model.accounts.error != nil || model.health.error != nil || requestCount != previousCount {
            failures.append("cancelled \(path) HTTP \(status) must not publish, expire, stay loading or dispatch another read")
        }
    }
    expect(failures.isEmpty, failures.joined(separator: "; "))
}

@MainActor
func testAccountInventorySelection() async {
    await testAccountInventoryRefreshGeneration()
    var held: CheckedContinuation<Void, Never>?
    var holdPath: String?
    var accountsStatus = 200
    var healthStatus = 200
    var accountName = "A"
    var expirations: [PanelError] = []
    var requests = 0
    let api = PanelAPI(address: URL(string: "https://inventory.example.test/console")!) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "model navigation is read-only")
        requests += 1
        if holdPath == url.path { holdPath = nil; await withCheckedContinuation { held = $0 } }
        let code = url.path == "/api/accounts" ? accountsStatus : healthStatus
        let json: String
        if code == 401 { json = #"{"code":"INVALID_SESSION"}"# }
        else if url.path == "/api/accounts" {
            json = #"{"accounts":[{"id":"a","name":"\#(accountName)","isDefault":true},{"id":"b","name":"B","isDefault":false}],"total":2}"#
        } else {
            json = #"{"success":true,"profiles":["default"],"accounts":[{"id":"a","fails":0,"tripped":false},{"id":"b","fails":2,"tripped":false,"lastFailAt":"2026-01-01T00:00:00Z"},{"id":"ghost","fails":3,"tripped":true}]}"#
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = AccountInventoryModel { expirations.append($0) }
    model.connect(api, token: "token")
    await model.enter()
    expect(model.accounts.value?.map(\.displayName) == ["A", "B"], "entry loads accounts")
    expect(model.health.value?.health["b"]?.fails == 2, "entry loads health independently")
    expect(!model.isLoading, "entry completes loading state")
    expect(Set(model.health.value?.health.keys.map { $0 } ?? []) == ["a", "b"],
           "display snapshot must not count watchdog records for accounts absent from the inventory")

    // Health failure leaves the account inventory visible but never healthy.
    healthStatus = 502
    await model.refresh()
    expect(model.accounts.value?.count == 2 && model.health.error == .http(502) && model.health.value == nil,
           "health failure is independent of account identity")
    expect(expirations.isEmpty, "upstream health failure is not a session failure")

    // Accounts failure is an error, not an empty inventory.
    healthStatus = 200
    accountsStatus = 500
    await model.refresh()
    expect(model.accounts.error == .http(500) && model.accounts.value == nil && model.health.value == nil,
           "account read failure cannot become an empty list or partial health")
    accountsStatus = 200
    await model.refresh()
    expect(model.accounts.value?.count == 2, "refresh recovers after an unreadable account read")

    // A superseded account response must not replace newer data.
    holdPath = "/api/accounts"; accountName = "Old"
    let oldRefresh = Task { await model.refresh() }
    while held == nil { await Task.yield() }
    accountName = "New"
    await model.refresh()
    held?.resume(); held = nil; await oldRefresh.value
    expect(model.accounts.value?.first?.displayName == "New", "stale account delivery is discarded")

    // A superseded health response must not replace newer health.
    holdPath = "/api/accounts/proxy-status"
    let oldHealth = Task { await model.refresh() }
    while held == nil { await Task.yield() }
    healthStatus = 200
    await model.refresh()
    held?.resume(); held = nil; await oldHealth.value
    expect(model.health.value?.health["b"]?.fails == 2, "stale health delivery is discarded")

    // Dismissal invalidates an in-flight visit.
    holdPath = "/api/accounts"
    let oldVisit = Task { await model.enter() }
    while held == nil { await Task.yield() }
    model.leave()
    held?.resume(); held = nil; await oldVisit.value
    expect(model.accounts.value == nil && model.health.value == nil && expirations.isEmpty,
           "dismissed inventory cannot repopulate after leaving")

    // Reconnect invalidates a prior session's deliveries.
    await model.enter()
    holdPath = "/api/accounts"; accountsStatus = 401
    let oldSession = Task { await model.refresh() }
    while held == nil { await Task.yield() }
    model.disconnect(); model.connect(api, token: "new-token")
    held?.resume(); held = nil; await oldSession.value
    expect(expirations.isEmpty && model.accounts.value == nil && model.health.value == nil,
           "stale session cannot expire or repopulate the new connection")

    // Current-session expiry is propagated for either read.
    accountsStatus = 200; healthStatus = 401
    await model.enter()
    expect(expirations == [.invalidSession], "current-session health expiry is propagated")
    accountsStatus = 401; healthStatus = 200
    await model.enter()
    expect(expirations == [.invalidSession, .invalidSession], "current-session account expiry is propagated")

    expect(requests > 0, "fixtures exercised the transport")
    print("Account inventory selection and stale-response fixtures passed")
}
