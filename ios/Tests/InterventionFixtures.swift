import Foundation

@MainActor
func testInterventionReads() async throws {
    let address = URL(string: "https://history.example.test:8443/console")!
    let target = ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "ns-1.example.test")
    var status = 200
    var body = #"{"success":true,"interventions":[{"id":42,"type":"hardware","status":"done","description":"Disk replaced","expectedEndDate":"2030-01-01T00:00:00Z"},{"id":8,"interventionId":"IV-9","status":"doing"}],"partial":true,"failed":1,"error":"OVH refused one detail"}"#
    var reads = 0
    let api = PanelAPI(address: address) { request in
        reads += 1
        let url = request.url!
        expect(url.host == address.host && url.port == 8443 && url.path == "/api/server-control/ns-1.example.test/interventions", "exact origin-root dedicated history route")
        expect(url.query == "account=fixture-b" && request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "explicit non-default account and auth")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "history is a bodyless read")
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let history = try await api.serviceInterventions(target, token: "fixture-session")
    expect(history.interventions.map(\.displayID) == ["42", "IV-9"], "preserve server order and both ID forms")
    let record = history.interventions.first
    expect(record?.type == "hardware" && record?.status == "done" && record?.description == "Disk replaced" && record?.expectedEndDate == "2030-01-01T00:00:00Z", "web history fields")
    expect(history.partial == true && history.failed == 1, "partial history remains distinguishable from complete history")
    body = #"{"success":true,"interventions":[]}"#
    let empty = try await api.serviceInterventions(target, token: "fixture-session")
    expect(empty.interventions.isEmpty && empty.partial != true, "only a valid complete empty list means no records")
    for inconsistent in [
        #"{"success":true,"interventions":[],"partial":true,"failed":1}"#,
        #"{"success":true,"interventions":[{}],"partial":true}"#,
        #"{"success":true,"interventions":[{}],"partial":true,"failed":0}"#,
        #"{"success":true,"interventions":[{}],"partial":false,"failed":1}"#,
        #"{"success":true,"interventions":[],"failed":1}"#,
        #"{"success":true,"interventions":[],"partial":null}"#,
        #"{"success":true,"interventions":[],"error":"unaccounted upstream failure"}"#,
    ] {
        body = inconsistent
        do { _ = try await api.serviceInterventions(target, token: "fixture-session"); fatalError("inconsistent history must not be interpreted as complete or partial") }
        catch let error as PanelError { expect(error == .invalidResponse, "inconsistent history is unreadable") }
    }
    for (code, json, expected) in [(500, "{}", PanelError.http(500)), (404, "{}", .http(404)),
                                  (200, #"{"success":false,"interventions":[]}"#, .invalidResponse),
                                  (200, #"{"success":true}"#, .invalidResponse),
                                  (200, #"{"success":true,"interventions":null}"#, .invalidResponse)] {
        status = code
        body = json
        do { _ = try await api.serviceInterventions(target, token: "fixture-session"); fatalError("failed history must not become empty") }
        catch let error as PanelError { expect(error == expected, "history error preserved") }
    }
    let prior = reads
    for invalid in [ServiceTarget(accountID: "fixture-b", kind: .vps, name: target.name),
                    ServiceTarget(accountID: "", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "fixture-b&account=other", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "list"),
                    ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "a%2Fb")] {
        do { _ = try await api.serviceInterventions(invalid, token: nil); fatalError("invalid history scope") }
        catch let error as PanelError { expect(error == .invalidResponse, "unsafe scope rejected") }
    }
    expect(reads == prior, "invalid history scope never reaches transport")
    print("Dedicated intervention history transport fixtures passed")
}

@MainActor
func testInterventionSelection() async {
    let address = URL(string: "https://history.example.test/console")!
    var held: CheckedContinuation<Void, Never>?
    var holdNext = false
    var status = 200
    var payload = #"{"success":true,"interventions":[]}"#
    var historyReads: [String] = []
    var expirations: [PanelError] = []
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "opening and refreshing history sends no writes")
        var code = 200
        let json: String
        switch url.path {
        case "/api/accounts": json = #"{"accounts":[{"id":"fixture-a","name":"A","zone":"IE","isDefault":true},{"id":"fixture-b","name":"B","zone":"US"}]}"#
        case "/api/server-control/list": json = #"{"success":true,"servers":[{"serviceName":"ns-one.example.test"},{"serviceName":"ns-two.example.test"}]}"#
        case "/api/vps-control/list": json = #"{"success":true,"vps":[{"serviceName":"ns-one.example.test"}]}"#
        case "/api/server-control/aliases": json = "{}"
        case let path where path.hasSuffix("/interventions"):
            expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "history uses active session")
            historyReads.append("\(path)?\(url.query ?? "")")
            code = status
            json = payload
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            }
        default: json = #"{"success":false}"# // Unrelated detail reads are not prerequisites.
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = ServiceManagementModel { expirations.append($0) }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts()
    let one = model.target(for: "ns-one.example.test")!
    let two = model.target(for: "ns-two.example.test")!
    await model.loadInterventions(one)
    expect(historyReads.isEmpty, "unselected service is not queried")
    await model.open(one)
    expect(historyReads.isEmpty, "opening service does not prefetch history")

    holdNext = true
    payload = #"{"success":true,"interventions":[{"id":"old-service"}]}"#
    let oldService = Task { await model.loadInterventions(one) }
    while held == nil { await Task.yield() }
    if case .loading = model.interventionHistory {} else { fatalError("pending history should show loading") }
    await model.open(two)
    if case .idle = model.interventionHistory {} else { fatalError("switching service clears history") }
    payload = #"{"success":true,"interventions":[]}"#
    await model.loadInterventions(two)
    held?.resume(); held = nil
    await oldService.value
    if case .loaded(let history) = model.interventionHistory { expect(history.interventions.isEmpty, "late response cannot replace empty history for another service") }
    else { fatalError("expected empty successful history") }

    status = 500; payload = "{}"
    await model.loadInterventions(two)
    if case .failed(.http(500)) = model.interventionHistory {} else { fatalError("failure is distinct from empty") }

    holdNext = true
    status = 401; payload = #"{"code":"INVALID_SESSION"}"#
    let oldAccount = Task { await model.loadInterventions(two) }
    while held == nil { await Task.yield() }
    await model.select(accountID: "fixture-b", kind: .dedicated)
    let otherAccountTwo = model.target(for: two.name)!
    await model.open(otherAccountTwo)
    status = 200; payload = #"{"success":true,"interventions":[{"id":"new-account"}]}"#
    await model.loadInterventions(otherAccountTwo)
    held?.resume(); held = nil
    await oldAccount.value
    expect(expirations.isEmpty && model.selected == otherAccountTwo, "late auth failure cannot expire another selection")
    if case .loaded(let history) = model.interventionHistory { expect(history.interventions.first?.displayID == "new-account", "same service name under another account retains its own rows") }
    else { fatalError("expected new account history") }

    holdNext = true
    let oldSession = Task { await model.loadInterventions(otherAccountTwo) }
    while held == nil { await Task.yield() }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts()
    await model.select(accountID: "fixture-b", kind: .dedicated)
    await model.open(otherAccountTwo)
    held?.resume(); held = nil
    await oldSession.value
    if case .idle = model.interventionHistory {} else { fatalError("reconnect invalidates reads even for the same target") }

    holdNext = true
    payload = #"{"success":true,"interventions":[{"id":"old-page"}]}"#
    let oldPage = Task { await model.loadInterventions(otherAccountTwo) }
    while held == nil { await Task.yield() }
    model.clearInterventions(for: otherAccountTwo)
    payload = #"{"success":true,"interventions":[{"id":"new-page"}]}"#
    await model.loadInterventions(otherAccountTwo)
    held?.resume(); held = nil
    await oldPage.value
    if case .loaded(let history) = model.interventionHistory {
        expect(history.interventions.first?.displayID == "new-page", "reopening the same page ignores its prior read")
    } else { fatalError("expected reopened page history") }

    await model.select(accountID: "fixture-b", kind: .vps)
    let vps = model.target(for: one.name)!
    await model.open(vps)
    await model.loadInterventions(vps)
    expect(historyReads == ["/api/server-control/ns-one.example.test/interventions?account=fixture-a",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-a",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-a",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-a",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-b",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-b",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-b",
                            "/api/server-control/ns-two.example.test/interventions?account=fixture-b"], "only exact selected dedicated targets reach history transport")
    print("Dedicated intervention history selection fixtures passed")
}
