import Foundation

@MainActor
func testBurstReads() async throws {
    let address = URL(string: "https://burst.example.test:8443/panel")!
    let target = ServiceTarget(accountID: "demo-b", kind: .dedicated, name: "ns-One.example.test")
    var status = 200
    var payload = #"{"success":true,"burst":{"status":"active","capacity":{"value":200,"unit":"Mbps"}}}"#
    var requests = 0
    let api = PanelAPI(address: address) { request in
        requests += 1
        expect(request.url?.absoluteString == "https://burst.example.test:8443/api/server-control/ns-One.example.test/burst?account=demo-b", "exact origin-root dedicated service and explicit account")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "Burst must be read-only while write effects are unverified")
        expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "retain the current panel session")
        expect(request.cachePolicy == .reloadIgnoringLocalCacheData && request.timeoutInterval == 70, "fresh read with budget for one upstream request")
        return (Data(payload.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let active = try await api.serviceBurst(target, token: "fixture-session")
    expect(active.status == .active && active.capacity?.value == 200 && active.capacity?.unit == "Mbps", "preserve active state and recognized capacity")
    for (wire, expected): (String, ServiceBurst.Status) in [(#""inactive""#, .inactive), (#""inactiveLocked""#, .locked), (#""ACTIVE""#, .unknown), ("null", .unknown), ("true", .unknown)] {
        payload = #"{"success":true,"burst":{"status":\#(wire),"capacity":{"value":300,"unit":"private.vendor.test"}}}"#
        let burst = try await api.serviceBurst(target, token: "fixture-session")
        expect(burst.status == expected && burst.capacity == nil, "do not coerce states or retain arbitrary units")
    }
    for projection in ["null", "{}"] {
        payload = #"{"success":true,"burst":\#(projection)}"#
        let burst = try await api.serviceBurst(target, token: "fixture-session")
        expect(burst.status == .unknown && burst.capacity == nil, "absent status is not inactive")
    }
    for invalid in [#"{"success":false,"burst":{"status":"active"}}"#, #"{"success":true}"#, #"{"success":true,"burst":42}"#] {
        payload = invalid
        do { _ = try await api.serviceBurst(target, token: "fixture-session"); fatalError("malformed Burst envelope accepted") }
        catch let error as PanelError { expect(error == .invalidResponse, "reject malformed success data") }
    }
    status = 404
    payload = #"{"success":false,"notAvailable":true,"code":"EA43E3E3C","error":"vendor details"}"#
    let unsupported = try await api.serviceBurst(target, token: "fixture-session")
    expect(unsupported.status == .unsupported, "only the handler's explicit unsupported response identifies unsupported Burst")
    for unproven in ["{}", #"{"success":false,"notAvailable":false,"code":"EA43E3E3C"}"#] {
        payload = unproven
        do { _ = try await api.serviceBurst(target, token: "fixture-session"); fatalError("ambiguous 404 accepted") }
        catch let error as PanelError { expect(error == .http(404), "route 404 is not proof of unsupported Burst") }
    }
    let before = requests
    for invalid in [ServiceTarget(accountID: target.accountID, kind: .vps, name: target.name),
                    ServiceTarget(accountID: "", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "a&account=b", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: target.accountID, kind: .dedicated, name: "aliases"),
                    ServiceTarget(accountID: target.accountID, kind: .dedicated, name: "a%2Fb")] {
        do { _ = try await api.serviceBurst(invalid, token: "fixture-session"); fatalError("invalid Burst target accepted") }
        catch let error as PanelError { expect(error == .invalidResponse, "reject unsafe Burst target") }
    }
    expect(requests == before, "invalid scopes make no requests")
    print("Dedicated Burst transport fixtures passed")
}

@MainActor
func testBurstVisits() async {
    let address = URL(string: "https://burst.example.test/panel")!
    let path = "/api/server-control/ns-one.example.test/burst"
    var held: CheckedContinuation<Void, Never>?
    var suspend = false
    var status = 200
    var payload = #"{"success":true,"burst":{"status":"active"}}"#
    var reads: [String] = []
    var expirations: [PanelError] = []
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "Burst visits and manual reads never write")
        var code = 200
        let json: String
        switch url.path {
        case "/api/accounts": json = #"{"accounts":[{"id":"a","name":"A","zone":"IE","isDefault":true},{"id":"b","name":"B","zone":"US"}]}"#
        case "/api/server-control/list": json = #"{"success":true,"servers":[{"serviceName":"ns-one.example.test"}]}"#
        case "/api/server-control/aliases": json = "{}"
        case path:
            reads.append(url.query ?? "")
            code = status
            json = payload
            if suspend {
                suspend = false
                await withCheckedContinuation { held = $0 }
            }
        default: json = #"{"success":false}"#
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = ServiceManagementModel { expirations.append($0) }
    model.connect(api, token: nil)
    await model.loadAccounts()
    let first = model.target(for: "ns-one.example.test")!
    expect(model.beginBurst(for: first) == nil, "an unselected server cannot open Burst")
    await model.open(first)
    let visit = model.beginBurst(for: first)!
    expect(reads.isEmpty, "service entry and presentation preparation send no Burst requests")

    status = 401
    payload = #"{"code":"INVALID_SESSION"}"#
    suspend = true
    let oldRead = Task { await model.loadBurst(visit) }
    while held == nil { await Task.yield() }
    let oldReply = held
    held = nil
    model.endBurst(visit)
    let reopened = model.beginBurst(for: first)!
    model.endBurst(visit)
    await model.loadBurst(visit)
    expect(reads == ["account=a"] && model.burstState(for: visit) == nil, "dismissed visit can neither read nor dismiss the replacement")
    status = 200
    payload = #"{"success":true,"burst":{"status":"inactiveLocked"}}"#
    suspend = true
    let newRead = Task { await model.loadBurst(reopened) }
    while held == nil { await Task.yield() }
    oldReply?.resume()
    await oldRead.value
    if case .loading? = model.burstState(for: reopened) {} else { fatalError("late cleanup changed the new visit") }
    expect(expirations.isEmpty, "old invalid-session response has no effect")
    held?.resume(); held = nil
    await newRead.value
    if case .loaded(let burst)? = model.burstState(for: reopened) { expect(burst.status == .locked, "locked status survives readback") }
    else { fatalError("missing locked snapshot") }

    payload = #"{"success":true,"burst":{"status":"active"}}"#
    suspend = true
    let priorScope = Task { await model.loadBurst(reopened) }
    while held == nil { await Task.yield() }
    await model.select(accountID: "b", kind: .dedicated)
    let second = model.target(for: first.name)!
    await model.open(second)
    let next = model.beginBurst(for: second)!
    payload = #"{"success":true,"burst":{"status":"inactive"}}"#
    await model.loadBurst(next)
    held?.resume(); held = nil
    await priorScope.value
    if case .loaded(let burst)? = model.burstState(for: next) { expect(burst.status == .inactive, "another account's late success cannot overwrite the current read") }
    else { fatalError("missing second account snapshot") }

    status = 404
    payload = "{}"
    await model.loadBurst(next)
    if case .failed(.http(404))? = model.burstState(for: next) {} else { fatalError("ambiguous refresh must not retain a previously loaded state") }
    expect(reads == ["account=a", "account=a", "account=a", "account=b", "account=b"], "only on-demand exact account reads; no fallback or automatic retry")

    status = 401
    payload = #"{"code":"INVALID_SESSION"}"#
    suspend = true
    let priorSession = Task { await model.loadBurst(next) }
    while held == nil { await Task.yield() }
    model.connect(api, token: "fixture-replacement")
    await model.loadAccounts()
    await model.select(accountID: "b", kind: .dedicated)
    await model.open(second)
    let fresh = model.beginBurst(for: second)!
    held?.resume(); held = nil
    await priorSession.value
    expect(expirations.isEmpty && model.burstState(for: next) == nil, "old session has no effect after reconnect to the same account and server")
    await model.loadBurst(fresh)
    expect(expirations == [.invalidSession] && model.burstState(for: fresh) == nil, "current auth failure expires the current session")
    print("Dedicated Burst visit and stale-response fixtures passed")
}
