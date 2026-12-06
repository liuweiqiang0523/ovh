import Foundation

@MainActor
func testSecondaryDNSReads() async throws {
    let address = URL(string: "https://dns.example.test:8443/panel")!
    let target = ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "ns-One.example.test")
    var body = #"{"success":true,"domains":[{"domain":"one.example.test","dns":"ns.example.test","ipMaster":"192.0.2.5"},{"domain":"two.example.test","_detailError":"diagnostic with 192.0.2.8"},{"domain":"three.example.test"}],"partial":true,"failedCount":2}"#
    var status = 200
    var reads = 0
    let api = PanelAPI(address: address) { request in
        reads += 1
        let url = request.url!
        expect(url.host == address.host && url.port == 8443 && url.path == "/api/server-control/ns-One.example.test/secondary-dns", "use exact listed service at origin root")
        expect(url.query == "account=fixture-b" && request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "explicit account and auth")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "Secondary DNS is a bodyless read")
        expect(request.timeoutInterval == 130, "allow one 60-second list and one 60-second detail wave")
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let partial = try await api.serviceSecondaryDNS(target, token: "fixture-session")
    expect(partial.failedCount == 2 && partial.domains.map(\.domain) == ["one.example.test", "two.example.test", "three.example.test"], "preserve order and both marked and unmarked placeholders")
    expect(partial.domains[0].dns == "ns.example.test" && partial.domains[1].detailFailed && !partial.domains[2].detailFailed, "show nameserver and explicit failure; a missing marker does not prove success")
    expect(!String(reflecting: partial).contains("192.0.2."), "neither unused master IP nor diagnostics are retained")
    body = #"{"success":true,"domains":[{"domain":"one.example.test"}],"partial":true,"failedCount":1}"#
    let allFailed = try await api.serviceSecondaryDNS(target, token: "fixture-session")
    expect(allFailed.failedCount == 1 && allFailed.domains.count == 1, "all detail reads can fail while the domain collection is known")
    body = #"{"success":true,"domains":[],"partial":false,"failedCount":0}"#
    let empty = try await api.serviceSecondaryDNS(target, token: "fixture-session")
    expect(empty.domains.isEmpty && empty.failedCount == 0, "explicit complete empty collection")
    for malformed in [
        #"{"success":false,"domains":[],"partial":false,"failedCount":0}"#,
        #"{"success":true,"domains":null,"partial":false,"failedCount":0}"#,
        #"{"success":true,"domains":[],"partial":false}"#,
        #"{"success":true,"domains":[],"partial":true,"failedCount":1}"#,
        #"{"success":true,"domains":[{"domain":"a"}],"partial":false,"failedCount":1}"#,
        #"{"success":true,"domains":[{"domain":"a","_detailError":"failed"}],"partial":false,"failedCount":0}"#,
        #"{"success":true,"domains":[{"domain":"a","dns":"ns.example.test"}],"partial":true,"failedCount":1}"#,
        #"{"success":true,"domains":[{"domain":"a","dns":"ns.example.test","_detailError":"failed"}],"partial":true,"failedCount":1}"#,
        #"{"success":true,"domains":[{"domain":" "}],"partial":false,"failedCount":0}"#,
        #"{"success":true,"domains":[{"domain":"a"},{"domain":"a"}],"partial":false,"failedCount":0}"#,
    ] {
        body = malformed
        do { _ = try await api.serviceSecondaryDNS(target, token: "fixture-session"); fatalError("malformed DNS snapshot was accepted") }
        catch let error as PanelError { expect(error == .invalidResponse, "invalid envelope is not an empty list") }
    }
    status = 404
    do { _ = try await api.serviceSecondaryDNS(target, token: "fixture-session"); fatalError("bare route 404 is not a DNS snapshot") }
    catch let error as PanelError { expect(error == .http(404), "404 remains a read failure") }
    let prior = reads
    for invalid in [ServiceTarget(accountID: "fixture-b", kind: .vps, name: target.name),
                    ServiceTarget(accountID: "", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "fixture-b&account=other", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "a%2Fb")] {
        do { _ = try await api.serviceSecondaryDNS(invalid, token: nil); fatalError("invalid DNS scope reached transport") }
        catch let error as PanelError { expect(error == .invalidResponse, "invalid DNS scope rejected before transport") }
    }
    expect(reads == prior, "invalid targets make zero requests")
    print("Dedicated Secondary DNS transport fixtures passed")
}

@MainActor
func testSecondaryDNSSelection() async {
    let address = URL(string: "https://dns.example.test/panel")!
    let path = "/api/server-control/ns-one.example.test/secondary-dns"
    var blocked: CheckedContinuation<Void, Never>?
    var suspend = false
    var payload = #"{"success":true,"domains":[],"partial":false,"failedCount":0}"#
    var status = 200
    var dnsCalls: [String] = []
    var expires: [PanelError] = []
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "fixture navigation and refresh send no writes")
        var code = 200
        let json: String
        switch url.path {
        case "/api/accounts": json = #"{"accounts":[{"id":"a","name":"A","zone":"IE","isDefault":true},{"id":"b","name":"B","zone":"US"}]}"#
        case "/api/server-control/list": json = #"{"success":true,"servers":[{"serviceName":"ns-one.example.test"}]}"#
        case "/api/server-control/aliases": json = "{}"
        case path:
            dnsCalls.append(url.query ?? "")
            json = payload
            code = status
            if suspend {
                suspend = false
                await withCheckedContinuation { blocked = $0 }
            }
        default: json = #"{"success":false}"# // Other detail reads need not succeed.
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = ServiceManagementModel { expires.append($0) }
    model.connect(api, token: nil)
    await model.loadAccounts()
    let first = model.target(for: "ns-one.example.test")!
    expect(model.beginSecondaryDNS(for: first) == nil, "an unselected service cannot present DNS")
    await model.open(first)
    expect(dnsCalls.isEmpty, "service entry does not fetch DNS")

    // The main actor cannot start either queued Retry until this test suspends.
    let dismissedVisit = model.beginSecondaryDNS(for: first)!
    status = 500; payload = "{}"
    await model.loadSecondaryDNS(dismissedVisit)
    if case .failed(.http(500)) = model.secondaryDNS {} else { fatalError("expected a retryable DNS error") }
    let beforeDismissedRetry = dnsCalls.count
    status = 401; payload = #"{"code":"INVALID_SESSION"}"#
    let dismissedRetry = Task { await model.loadSecondaryDNS(dismissedVisit) }
    model.endSecondaryDNS(dismissedVisit)
    await dismissedRetry.value
    expect(dnsCalls.count == beforeDismissedRetry && expires.isEmpty, "Retry queued before dismissal sends no request and cannot expire the session")
    expect(model.secondaryDNSState(for: dismissedVisit) == nil, "dismissed sheet owns no state")

    let closingVisit = model.beginSecondaryDNS(for: first)!
    status = 500; payload = "{}"
    await model.loadSecondaryDNS(closingVisit)
    let beforeReopenedRetry = dnsCalls.count
    status = 401; payload = #"{"code":"INVALID_SESSION"}"#
    let reopenedRetry = Task { await model.loadSecondaryDNS(closingVisit) }
    model.endSecondaryDNS(closingVisit)
    // Reopen for the exact same selection before the old task starts.
    let currentVisit = model.beginSecondaryDNS(for: first)!
    await reopenedRetry.value
    expect(dnsCalls.count == beforeReopenedRetry && expires.isEmpty, "Retry queued by the previous visit sends no request after reopening")
    model.endSecondaryDNS(closingVisit) // A late disappearance must not dismiss the replacement.

    status = 500; payload = "{}"
    await model.loadSecondaryDNS(currentVisit)
    if case .failed(.http(500)) = model.secondaryDNS {} else { fatalError("expected failure before valid Retry") }
    let beforeValidRetry = dnsCalls.count
    status = 200; payload = #"{"success":true,"domains":[{"domain":"retried.example.test"}],"partial":false,"failedCount":0}"#
    let validRetry = Task { await model.loadSecondaryDNS(currentVisit) }
    await validRetry.value
    expect(dnsCalls.count == beforeValidRetry + 1, "valid Retry sends one request")
    if case .loaded(let dns) = model.secondaryDNS { expect(dns.domains.first?.domain == "retried.example.test", "valid Retry applies its result") }
    else { fatalError("expected Retry to recover DNS") }

    suspend = true
    status = 401; payload = #"{"code":"INVALID_SESSION"}"#
    let oldVisit = Task { await model.loadSecondaryDNS(currentVisit) }
    while blocked == nil { await Task.yield() }
    if case .loading = model.secondaryDNS {} else { fatalError("expected loading") }
    let oldReply = blocked
    blocked = nil
    model.endSecondaryDNS(currentVisit)
    let reopenedVisit = model.beginSecondaryDNS(for: first)!
    suspend = true
    status = 200; payload = #"{"success":true,"domains":[{"domain":"current.example.test"}],"partial":false,"failedCount":0}"#
    let newRead = Task { await model.loadSecondaryDNS(reopenedVisit) }
    while blocked == nil { await Task.yield() }
    oldReply?.resume()
    await oldVisit.value
    expect(expires.isEmpty, "dismissed visit cannot expire a reopened page")
    if case .loading = model.secondaryDNS {} else { fatalError("stale cleanup must not clear the reopened visit's loading state") }
    blocked?.resume(); blocked = nil
    await newRead.value
    if case .loaded(let dns) = model.secondaryDNS { expect(dns.domains.first?.domain == "current.example.test", "reopened page has its own results") }
    else { fatalError("expected reopened DNS page") }

    suspend = true
    let previousAccount = Task { await model.loadSecondaryDNS(reopenedVisit) }
    while blocked == nil { await Task.yield() }
    await model.select(accountID: "b", kind: .dedicated)
    let second = model.target(for: first.name)!
    await model.open(second)
    let secondVisit = model.beginSecondaryDNS(for: second)!
    payload = #"{"success":true,"domains":[],"partial":false,"failedCount":0}"#
    await model.loadSecondaryDNS(secondVisit)
    blocked?.resume(); blocked = nil
    await previousAccount.value
    if case .loaded(let dns) = model.secondaryDNS { expect(dns.domains.isEmpty, "late response for same service in another account cannot replace current data") }
    else { fatalError("expected complete empty result") }

    status = 500; payload = "{}"
    await model.loadSecondaryDNS(secondVisit)
    if case .failed(.http(500)) = model.secondaryDNS {} else { fatalError("read error is not empty") }

    suspend = true
    status = 401; payload = #"{"code":"INVALID_SESSION"}"#
    let previousSession = Task { await model.loadSecondaryDNS(secondVisit) }
    while blocked == nil { await Task.yield() }
    model.connect(api, token: "fresh-fixture-session")
    await model.loadAccounts()
    await model.select(accountID: "b", kind: .dedicated)
    await model.open(second)
    blocked?.resume(); blocked = nil
    await previousSession.value
    expect(expires.isEmpty, "old session error is ignored after reconnect")
    if case .idle = model.secondaryDNS {} else { fatalError("reconnect resets DNS") }

    let freshVisit = model.beginSecondaryDNS(for: second)!
    await model.loadSecondaryDNS(freshVisit)
    expect(expires == [.invalidSession] && model.selected == nil, "current panel session failure uses shared expiry")
    expect(dnsCalls == Array(repeating: "account=a", count: 7) + Array(repeating: "account=b", count: 4),
           "only explicit page reads use exact account scope")
    print("Dedicated Secondary DNS selection fixtures passed")
}
