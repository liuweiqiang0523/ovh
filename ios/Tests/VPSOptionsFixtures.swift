import Foundation

@MainActor
func testVPSOptionsReads() async throws {
    let address = URL(string: "https://options.example.test:8443/panel")!
    let target = ServiceTarget(accountID: "acct-b", kind: .vps, name: "vps-One.example.test")
    var body = #"{"success":true,"options":[{"option":"veeam","state":"active","manageEndpointsAvailable":false,"region":"US","unsupportedReason":"private diagnostic 192.0.2.5"},{"option":"legacy.example.test","manageEndpointsAvailable":true,"region":"untrusted.example.test"},{"option":"ftpbackup","state":42,"manageEndpointsAvailable":"true"},{"option":"future","state":"node.example.test"}]}"#
    var status = 200
    var reads = 0
    let api = PanelAPI(address: address) { request in
        reads += 1
        let url = request.url!
        expect(url.host == address.host && url.port == 8443 && url.path == "/api/vps-control/vps-One.example.test/options", "exact listed VPS at the panel origin root")
        expect(url.query == "account=acct-b" && request.value(forHTTPHeaderField: "X-Auth-Token") == "synthetic-session", "explicit account and panel auth")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "options uses one bodyless GET")
        expect(request.timeoutInterval == 130, "budget for the list and one wave of option details")
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let options = try await api.vpsOptions(target, token: "synthetic-session")
    expect(options.rows.map(\.option) == ["veeam", "legacy.example.test", "ftpbackup", "future"], "preserve handler order, including key-only fallback rows")
    let rows = options.rows
    expect(rows[0].state == "active" && rows[0].manageEndpointsAvailable == false && rows[0].isUSRestriction, "US management limitation is independent of state")
    expect(rows[1].state == nil && rows[1].manageEndpointsAvailable == true && !rows[1].isUSRestriction && options.hasUnknownDetails, "a true management marker does not prove the detail read succeeded")
    expect(rows[2].state == nil && rows[2].manageEndpointsAvailable == nil && rows[3].manageEndpointsAvailable == nil, "malformed or absent optional fields are unknown without erasing siblings")
    expect(!String(reflecting: options).contains("private diagnostic") && !String(reflecting: options).contains("untrusted.example.test"), "discard diagnostics and arbitrary region strings during decoding")
    let suite = "options-privacy-\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let privacy = NetworkPrivacy(defaults: defaults)
    expect(rows[1].displayOption(privacy) == "已隐藏" && rows[3].displayState(privacy) == "已隐藏", "mask both vendor display fields with shared privacy")
    privacy.hidden = false
    expect(rows[1].displayOption(privacy) == "legacy.example.test" && rows[3].displayState(privacy) == "node.example.test" && reads == 1, "privacy is presentation-only")

    body = #"{"success":true,"options":[{"option":"veeam","state":" ","manageEndpointsAvailable":true}]}"#
    let placeholders = try await api.vpsOptions(target, token: "synthetic-session")
    expect(placeholders.rows.count == 1 && placeholders.hasUnknownDetails, "all details can be unknown without an empty list")
    body = #"{"success":true,"options":[]}"#
    let empty = try await api.vpsOptions(target, token: "synthetic-session")
    expect(empty.rows.isEmpty && !empty.hasUnknownDetails, "only an explicit empty array shows no options")
    for malformed in [
        #"{"success":false,"options":[]}"#, #"{"success":true}"#, #"{"success":true,"options":null}"#,
        #"{"success":true,"options":[null]}"#, #"{"success":true,"options":[{"option":" "}]}"#,
        #"{"success":true,"options":[{"option":"veeam"},{"option":"veeam"}]}"#,
    ] {
        body = malformed
        do { _ = try await api.vpsOptions(target, token: "synthetic-session"); fatalError("accepted malformed options collection") }
        catch let error as PanelError { expect(error == .invalidResponse, "malformed collection is a read error") }
    }
    status = 404; body = #"{"error":"raw diagnostic with 192.0.2.5"}"#
    do { _ = try await api.vpsOptions(target, token: "synthetic-session"); fatalError("bare 404 became an options list") }
    catch let error as PanelError { expect(error == .http(404) && !error.message.contains("192.0.2.5"), "HTTP errors are not empty and diagnostics are not displayed") }
    let prior = reads
    for invalid in [ServiceTarget(accountID: target.accountID, kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "", kind: .vps, name: target.name),
                    ServiceTarget(accountID: "acct-b&account=a", kind: .vps, name: target.name),
                    ServiceTarget(accountID: target.accountID, kind: .vps, name: "vps%2Fother"),
                    ServiceTarget(accountID: target.accountID, kind: .vps, name: "list")] {
        do { _ = try await api.vpsOptions(invalid, token: nil); fatalError("invalid options scope reached transport") }
        catch let error as PanelError { expect(error == .invalidResponse, "invalid scope rejected") }
    }
    expect(reads == prior, "invalid targets send zero requests")
    print("VPS options transport and presentation fixtures passed")
}

@MainActor
func testVPSOptionsVisits() async {
    let address = URL(string: "https://options.example.test/panel")!
    let optionsPath = "/api/vps-control/vps-one.example.test/options"
    let empty = #"{"success":true,"options":[]}"#
    let populated = #"{"success":true,"options":[{"option":"veeam","manageEndpointsAvailable":true}]}"#
    var body = empty
    var status = 200
    var requests: [String] = []
    var suspend = false
    var pending: CheckedContinuation<Void, Never>?
    var expiry: [PanelError] = []
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "navigation, refresh, retry and dismissal do not write")
        requests.append(url.path + "?" + (url.query ?? ""))
        let response: (Int, String)
        switch url.path {
        case "/api/accounts": response = (200, #"{"accounts":[{"id":"a","name":"A","zone":"IE","isDefault":true},{"id":"b","name":"B","zone":"US"}]}"#)
        case "/api/server-control/list": response = (200, #"{"success":true,"servers":[{"serviceName":"vps-one.example.test"}]}"#)
        case "/api/vps-control/list": response = (200, #"{"success":true,"vps":[{"serviceName":"vps-one.example.test"},{"serviceName":"vps-two.example.test"}]}"#)
        case optionsPath:
            response = (status, body)
            if suspend {
                suspend = false
                await withCheckedContinuation { pending = $0 }
            }
        default: response = (200, #"{"success":false}"#)
        }
        return (Data(response.1.utf8), HTTPURLResponse(url: url, statusCode: response.0, httpVersion: nil, headerFields: nil)!)
    }
    let model = ServiceManagementModel { expiry.append($0) }
    model.connect(api, token: "synthetic-session")
    await model.loadAccounts()
    let dedicated = model.target(for: "vps-one.example.test")!
    await model.open(dedicated)
    expect(model.beginVPSOptions(for: dedicated) == nil, "options is VPS-only even with the same service name")
    await model.select(accountID: "a", kind: .vps)
    let first = model.target(for: dedicated.name)!
    expect(model.beginVPSOptions(for: first) == nil, "the target must already be selected")
    await model.open(first)
    expect(!requests.contains { $0.contains("/options?") }, "selecting an owned service is not an options read")
    requests.removeAll()
    let closing = model.beginVPSOptions(for: first)!
    status = 500
    await model.loadVPSOptions(closing)
    if case .failed(.http(500))? = model.vpsOptionsState(for: closing) {} else { fatalError("read failure is not empty") }
    let queued = Task { await model.loadVPSOptions(closing) }
    model.endVPSOptions(closing)
    let current = model.beginVPSOptions(for: first)!
    await queued.value
    expect(requests == [optionsPath + "?account=a"] && model.vpsOptionsState(for: closing) == nil, "queued retry after same-target reopen does not dispatch")
    status = 401; body = #"{"code":"INVALID_SESSION"}"#; suspend = true
    let oldRead = Task { await model.loadVPSOptions(current) }
    while pending == nil { await Task.yield() }
    let oldReply = pending; pending = nil
    model.endVPSOptions(current)
    let reopened = model.beginVPSOptions(for: first)!
    model.endVPSOptions(current) // Late sheet cleanup must not invalidate the replacement.
    status = 200; body = populated; suspend = true
    let currentRead = Task { await model.loadVPSOptions(reopened) }
    while pending == nil { await Task.yield() }
    await model.loadVPSOptions(reopened) // Coalesce refresh while the current request is loading.
    oldReply?.resume()
    await oldRead.value
    expect(expiry.isEmpty && requests == Array(repeating: optionsPath + "?account=a", count: 3), "only scoped options GETs; old auth response cannot expire a replacement")
    if case .loading? = model.vpsOptionsState(for: reopened) {} else { fatalError("old cleanup cleared current loading") }
    pending?.resume(); pending = nil
    await currentRead.value
    if case .loaded(let value)? = model.vpsOptionsState(for: reopened) { expect(value.hasUnknownDetails, "the replacement visit loads partial details") }
    else { fatalError("reopened options did not load") }

    status = 503
    await model.loadVPSOptions(reopened)
    if case .failed(.http(503))? = model.vpsOptionsState(for: reopened) {} else { fatalError("failed refresh must not present old data as current") }
    status = 200
    let beforeRetry = requests.count
    await model.loadVPSOptions(reopened)
    expect(requests.count == beforeRetry + 1 && requests.last == optionsPath + "?account=a", "current retry sends exactly the scoped GET")
    if case .loaded(let value)? = model.vpsOptionsState(for: reopened) { expect(value.rows.first?.option == "veeam", "current retry restores data") }
    else { fatalError("current retry did not recover") }

    suspend = true
    let oldAccountRead = Task { await model.loadVPSOptions(reopened) }
    while pending == nil { await Task.yield() }
    let previous = pending; pending = nil
    await model.select(accountID: "b", kind: .vps)
    let sameName = model.target(for: first.name)!
    await model.open(sameName)
    let newAccount = model.beginVPSOptions(for: sameName)!
    body = empty
    await model.loadVPSOptions(newAccount)
    previous?.resume()
    await oldAccountRead.value
    expect(requests.last == optionsPath + "?account=b" && model.vpsOptionsState(for: reopened) == nil, "account switch invalidates old visit even for the same name")
    if case .loaded(let value)? = model.vpsOptionsState(for: newAccount) { expect(value.rows.isEmpty, "old nonempty reply cannot replace explicit empty data") }
    else { fatalError("expected empty options for new account") }

    await model.open(model.target(for: "vps-two.example.test")!)
    expect(model.vpsOptionsState(for: newAccount) == nil, "service switch discards loaded options")
    await model.open(sameName)
    let disconnected = model.beginVPSOptions(for: sameName)!
    let beforeDisconnect = requests.count
    model.connect(api, token: "new-synthetic-session")
    await model.loadVPSOptions(disconnected)
    expect(requests.count == beforeDisconnect && model.vpsOptionsState(for: disconnected) == nil, "reconnect discards state and queued reads")
    await model.loadAccounts()
    await model.select(accountID: "b", kind: .vps)
    await model.open(sameName)
    let fresh = model.beginVPSOptions(for: sameName)!
    status = 401; body = #"{"code":"INVALID_SESSION"}"#
    await model.loadVPSOptions(fresh)
    expect(expiry == [.invalidSession] && model.selected == nil && model.vpsOptionsState(for: fresh) == nil, "current auth failure uses shared expiry")
    print("VPS options visit and stale-response fixtures passed")
}
