import Foundation

private let renewalQuote = #"{"amount":129.95,"currency":"USD","duration":"P3M","interval":3,"base":119.95,"options":2,"partial":true}"#
private let setupQuote = #"{"ok":true,"amount":0,"tax":2.30,"currency":"CAD","partial":false}"#

@MainActor
func testRenewalPricingReads() async throws {
    let origin = URL(string: "https://pricing.example.test:8443/console")!
    let target = ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "ns-1.example.test")
    var status = 200
    var body = """
    {"success":true,"planCode":"fixture-plan","renewal":\(renewalQuote),"installation":\(setupQuote)}
    """
    var reads = 0
    let api = PanelAPI(address: origin) { request in
        let url = request.url!
        reads += 1
        expect(url.host == origin.host && url.port == 8443 && url.path == "/api/server-control/ns-1.example.test/pricing", "exact origin-root dedicated price route")
        expect(url.query == "account=fixture-b" && request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "exact account and session")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "preview sends only a bodyless GET")
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let price = try await api.serviceRenewalPricing(target, token: "fixture-session")
    expect(price.planCode == "fixture-plan", "plan code preserved")
    guard case .quoted(let renewal) = price.renewal, case .quoted(let setup) = price.installation else {
        fatalError("both quoted sections must be available")
    }
    expect(renewal.amount == Decimal(string: "129.95") && renewal.base == Decimal(string: "119.95"), "exact amounts from panel")
    expect(renewal.duration == "P3M" && renewal.interval == 3 && renewal.currency == "USD", "duration and interval preserved verbatim, no monthly normalization")
    expect(renewal.options == 2 && renewal.partial, "partial total and included paid options preserved")
    expect(setup.amount == 0 && setup.tax == Decimal(string: "2.30") && setup.currency == "CAD" && !setup.partial, "zero setup price, its own tax and currency, independent partial flag")

    body = #"{"success":true,"planCode":"","installation":{"ok":false,"reason":"private upstream diagnostic"}}"#
    let unavailable = try await api.serviceRenewalPricing(target, token: "fixture-session")
    if case .unavailable = unavailable.renewal {} else { fatalError("omitted renewal is unknown, not zero") }
    if case .unavailable = unavailable.installation {} else { fatalError("unavailable catalog is not a setup fee") }

    for partial in [false, true] {
        body = #"{"success":true,"planCode":"p","renewal":\#(renewalQuote),"installation":{"ok":true,"amount":0,"tax":0,"currency":"GBP","partial":\#(partial)}}"#
        let ambiguous = try await api.serviceRenewalPricing(target, token: "fixture-session")
        guard case .unconfirmedZero = ambiguous.installation else {
            fatalError("legacy zero installation amount and tax must be unconfirmed (partial: \(partial))")
        }
        if case .quoted = ambiguous.renewal {} else { fatalError("ambiguous installation must not discard valid renewal") }
    }

    body = #"{"success":true,"planCode":"p","renewal":{"amount":0,"base":0,"currency":"GBP","duration":"","interval":0,"options":0,"partial":false},"installation":{"ok":true,"amount":12,"tax":3,"currency":"GBP","partial":true}}"#
    let unknownPeriod = try await api.serviceRenewalPricing(target, token: "fixture-session")
    if case .quoted(let value) = unknownPeriod.renewal {
        expect(value.amount == 0 && value.duration.isEmpty && value.interval == 0, "explicit zero price and unspecified period remain distinct")
    } else { fatalError("valid price with unknown period") }
    if case .quoted(let value) = unknownPeriod.installation { expect(value.partial, "partial installation independent from renewal") }
    else { fatalError("partial fee is available") }

    for malformed in ["null", "{}", renewalQuote.replacingOccurrences(of: "true", with: "null"),
                      renewalQuote.replacingOccurrences(of: "129.95", with: "\"129.95\""),
                      renewalQuote.replacingOccurrences(of: "USD", with: ""),
                      renewalQuote.replacingOccurrences(of: "\"options\":2", with: "\"options\":-1")] {
        body = "{\"success\":true,\"planCode\":\"p\",\"renewal\":\(malformed),\"installation\":\(setupQuote)}"
        let result = try await api.serviceRenewalPricing(target, token: "fixture-session")
        if case .unreadable = result.renewal {} else { fatalError("malformed renewal should not display a quote") }
        if case .quoted = result.installation {} else { fatalError("malformed renewal must not discard valid installation") }
    }
    body = "{\"success\":true,\"planCode\":\"p\",\"renewal\":\(renewalQuote),\"installation\":{\"ok\":true,\"amount\":0,\"currency\":\"USD\",\"partial\":false}}"
    let missingTax = try await api.serviceRenewalPricing(target, token: "fixture-session")
    if case .unreadable = missingTax.installation {} else { fatalError("missing tax is not zero tax") }
    if case .quoted = missingTax.renewal {} else { fatalError("malformed installation must not discard valid renewal") }

    for (code, payload, error) in [(200, #"{"success":false,"planCode":"p"}"#, PanelError.invalidResponse),
                                   (200, #"{"success":true}"#, .invalidResponse), (404, "{}", .http(404)),
                                   (502, "{}", .http(502))] {
        status = code; body = payload
        do { _ = try await api.serviceRenewalPricing(target, token: "fixture-session"); fatalError("failed pricing accepted") }
        catch let actual as PanelError { expect(actual == error, "failure status preserved") }
    }
    let prior = reads
    for invalid in [ServiceTarget(accountID: "fixture-b", kind: .vps, name: target.name),
                    ServiceTarget(accountID: "", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "other&account=fixture-b", kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "list"),
                    ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: "a%2Fb")] {
        do { _ = try await api.serviceRenewalPricing(invalid, token: nil); fatalError("invalid pricing scope") }
        catch let error as PanelError { expect(error == .invalidResponse, "unsafe scope rejected") }
    }
    expect(reads == prior, "no requests for invalid targets and no VPS fallback")
    print("Dedicated renewal pricing transport fixtures passed")
}

@MainActor
func testRenewalPricingSelection() async {
    let origin = URL(string: "https://pricing.example.test/console")!
    var held: CheckedContinuation<Void, Never>?
    var holdNext = false
    var status = 200
    var plan = "new"
    var priceReads: [String] = []
    var expirations: [PanelError] = []
    let api = PanelAPI(address: origin) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "preview never sends writes")
        var code = 200
        let json: String
        switch url.path {
        case "/api/accounts": json = #"{"accounts":[{"id":"fixture-a","name":"A","zone":"IE","isDefault":true},{"id":"fixture-b","name":"B","zone":"US"}]}"#
        case "/api/server-control/list": json = #"{"success":true,"servers":[{"serviceName":"one.example.test"},{"serviceName":"two.example.test"}]}"#
        case "/api/server-control/aliases": json = "{}"
        case "/api/vps-control/list": json = #"{"success":true,"vps":[{"serviceName":"one.example.test"}]}"#
        case let path where path.hasSuffix("/pricing"):
            priceReads.append("\(path)?\(url.query ?? "")")
            code = status
            json = status == 401 ? #"{"code":"INVALID_SESSION"}"# : "{\"success\":true,\"planCode\":\"\(plan)\"}"
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            }
        default: json = #"{"success":false}"# // Unrelated management/billing reads cannot gate preview.
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = ServiceManagementModel { expirations.append($0) }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts()
    let one = model.target(for: "one.example.test")!
    let two = model.target(for: "two.example.test")!
    await model.loadRenewalPricing(one)
    await model.open(one)
    expect(priceReads.isEmpty, "preview not fetched until explicitly opened on selected service")

    func expectPlan(_ expected: String) {
        guard case .loaded(let price) = model.renewalPricing else { fatalError("expected a loaded preview") }
        expect(price.planCode == expected, "stale response did not replace selected preview")
    }
    func release() { held?.resume(); held = nil }

    holdNext = true; plan = "stale-service"
    let oldService = Task { await model.loadRenewalPricing(one) }
    while held == nil { await Task.yield() }
    if case .loading = model.renewalPricing {} else { fatalError("in-flight preview must show loading") }
    await model.open(two)
    if case .idle = model.renewalPricing {} else { fatalError("changing service clears preview") }
    plan = "selected-service"
    await model.loadRenewalPricing(two)
    release(); await oldService.value
    expectPlan("selected-service")

    holdNext = true; status = 401
    let oldAccount = Task { await model.loadRenewalPricing(two) }
    while held == nil { await Task.yield() }
    await model.select(accountID: "fixture-b", kind: .dedicated)
    let other = model.target(for: two.name)!
    await model.open(other)
    status = 200; plan = "selected-account"
    await model.loadRenewalPricing(other)
    release(); await oldAccount.value
    expect(expirations.isEmpty && model.selected == other, "stale account authorization failure ignored")
    expectPlan("selected-account")

    holdNext = true; plan = "stale-page"
    let oldPage = Task { await model.loadRenewalPricing(other) }
    while held == nil { await Task.yield() }
    model.clearRenewalPricing(for: other)
    plan = "reopened-page"
    await model.loadRenewalPricing(other)
    release(); await oldPage.value
    expectPlan("reopened-page")

    status = 500
    await model.loadRenewalPricing(other)
    if case .failed(.http(500)) = model.renewalPricing {} else { fatalError("failed refresh does not keep stale price") }

    holdNext = true; status = 401
    let oldSession = Task { await model.loadRenewalPricing(other) }
    while held == nil { await Task.yield() }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts()
    await model.select(accountID: "fixture-b", kind: .dedicated)
    await model.open(other)
    release(); await oldSession.value
    expect(expirations.isEmpty, "previous session cannot invalidate reconnected session")
    if case .idle = model.renewalPricing {} else { fatalError("reconnect clears preview even for same service") }

    await model.select(accountID: "fixture-b", kind: .vps)
    let vps = model.target(for: one.name)!
    await model.open(vps)
    await model.loadRenewalPricing(vps)
    let prefix = "/api/server-control/"
    expect(priceReads == [prefix + "one.example.test/pricing?account=fixture-a"] +
                         Array(repeating: prefix + "two.example.test/pricing?account=fixture-a", count: 2) +
                         Array(repeating: prefix + "two.example.test/pricing?account=fixture-b", count: 5), "only exact selected dedicated targets reach pricing transport")
    print("Dedicated renewal pricing selection fixtures passed")
}
