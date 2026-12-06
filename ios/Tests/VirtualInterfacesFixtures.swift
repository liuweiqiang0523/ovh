import Foundation

@MainActor
func testVirtualInterfaces() async throws {
    let address = URL(string: "https://ports.example.test:8443/panel")!
    let path = "/api/server-control/ns-One.example.test/virtual-network-interface"
    let uuid = "12345678-1234-4567-89ab-123456789abc"
    let other = "12345678-1234-4567-89ab-123456789abd"
    let empty = #"{"success":true,"interfaces":[],"partial":false,"failedCount":0}"#
    let partial = #"{"success":true,"interfaces":[{"uuid":"\#(uuid)","name":"private.vendor.test"},{"uuid":"\#(other)","_detailError":"private diagnostic"}],"partial":true,"failedCount":1}"#
    var payload = partial
    var status = 200
    var hold = false
    var pending: CheckedContinuation<Void, Never>?
    var queries: [String] = []
    var expirations: [PanelError] = []
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil && request.httpBodyStream == nil, "inventory navigation and refresh are bodyless reads")
        var code = 200
        let body: String
        switch url.path {
        case "/api/accounts": body = #"{"accounts":[{"id":"a","name":"A","zone":"IE","isDefault":true},{"id":"b","name":"B","zone":"US"}]}"#
        case "/api/server-control/list": body = #"{"success":true,"servers":[{"serviceName":"ns-One.example.test"}]}"#
        case "/api/server-control/aliases": body = "{}"
        case path:
            expect(url.absoluteString == "https://ports.example.test:8443\(path)?\(url.query ?? "")", "exact origin-root service path")
            expect(["account=a", "account=b"].contains(url.query ?? ""), "exact explicit account, no default")
            expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "retain panel auth")
            expect(request.timeoutInterval == 130 && request.cachePolicy == .reloadIgnoringLocalCacheData, "fresh read with budget for collection and one detail wave")
            queries.append(url.query!)
            code = status
            body = payload
            if hold {
                hold = false
                await withCheckedContinuation { pending = $0 }
            }
        default: body = #"{"success":false}"#
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = ServiceManagementModel { expirations.append($0) }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts()
    let first = model.target(for: "ns-One.example.test")!
    expect(model.beginVirtualInterfaces(for: first) == nil, "only a selected server can open inventory")
    await model.open(first)
    for wrong in [ServiceTarget(accountID: "b", kind: .dedicated, name: first.name),
                  ServiceTarget(accountID: "a", kind: .dedicated, name: first.name.lowercased()),
                  ServiceTarget(accountID: "a", kind: .vps, name: first.name)] {
        expect(model.beginVirtualInterfaces(for: wrong) == nil, "wrong account, name or kind cannot open inventory")
    }
    let visit = model.beginVirtualInterfaces(for: first)!
    expect(queries.isEmpty, "no eager inventory read")
    await model.loadVirtualInterfaces(visit)
    guard case .loaded(let inventory)? = model.virtualInterfacesState(for: visit) else { fatalError("missing partial inventory") }
    expect(inventory.ids == [uuid, other] && inventory.failedCount == 1, "keep listed UUIDs even when details fail")
    expect(!String(reflecting: inventory).contains("private"), "do not retain raw details or diagnostics")
    let prefs = "virtual-interfaces-\(UUID())"
    let defaults = UserDefaults(suiteName: prefs)!
    defer { defaults.removePersistentDomain(forName: prefs) }
    let privacy = NetworkPrivacy(defaults: defaults)
    expect(inventory.identifier(at: 0, privacy: privacy) == "已隐藏", "use shared privacy for UUID display")
    privacy.hidden = false
    expect(inventory.identifier(at: 0, privacy: privacy) == uuid && queries == ["account=a"], "unmask locally without a request")

    for invalid in [ServiceTarget(accountID: "", kind: .dedicated, name: first.name),
                    ServiceTarget(accountID: "a&account=b", kind: .dedicated, name: first.name),
                    ServiceTarget(accountID: "a", kind: .vps, name: first.name),
                    ServiceTarget(accountID: "a", kind: .dedicated, name: "a%2Fb")] {
        do { _ = try await api.serviceVirtualInterfaces(invalid, token: "fixture-session"); fatalError("unsafe inventory scope accepted") }
        catch let error as PanelError { expect(error == .invalidResponse, "reject unsafe scope at transport boundary") }
    }
    expect(queries == ["account=a"], "invalid scope dispatches nothing")
    for bad in [#"{"success":false,"interfaces":[],"partial":false,"failedCount":0}"#,
                #"{"success":true,"partial":false,"failedCount":0}"#,
                #"{"success":true,"interfaces":[{"uuid":"host.example.test"}],"partial":false,"failedCount":0}"#,
                #"{"success":true,"interfaces":[{"uuid":"\#(uuid)"},{"uuid":"\#(uuid.uppercased())"}],"partial":false,"failedCount":0}"#,
                #"{"success":true,"interfaces":[],"partial":false,"failedCount":1}"#,
                #"{"success":true,"interfaces":[],"partial":false,"failedCount":-1}"#,
                #"{"success":true,"interfaces":[{"uuid":"\#(uuid)","_detailError":"vendor"}],"partial":false,"failedCount":0}"#] {
        payload = bad
        await model.loadVirtualInterfaces(visit)
        if case .failed(.invalidResponse)? = model.virtualInterfacesState(for: visit) {} else { fatalError("accepted malformed inventory: \(bad)") }
    }
    payload = #"{"success":true,"interfaces":[{"uuid":"\#(uuid)"}],"partial":true,"failedCount":1}"#
    await model.loadVirtualInterfaces(visit)
    if case .loaded(let allFailed)? = model.virtualInterfacesState(for: visit) {
        expect(allFailed.ids == [uuid] && allFailed.failedCount == 1, "Go retains keys even when all details failed without diagnostics")
    } else { fatalError("all-detail failure dropped inventory") }
    status = 404
    await model.loadVirtualInterfaces(visit)
    if case .failed(.http(404))? = model.virtualInterfacesState(for: visit) {} else { fatalError("HTTP 404 is not empty inventory") }

    status = 401
    payload = #"{"code":"INVALID_SESSION"}"#
    hold = true
    let oldRead = Task { await model.loadVirtualInterfaces(visit) }
    while pending == nil { await Task.yield() }
    let oldReply = pending
    pending = nil
    model.endVirtualInterfaces(visit)
    let reopened = model.beginVirtualInterfaces(for: first)!
    model.endVirtualInterfaces(visit)
    let before = queries.count
    await model.loadVirtualInterfaces(visit)
    expect(queries.count == before && model.virtualInterfacesState(for: visit) == nil, "queued Retry from closed visit does not dispatch")
    status = 200
    payload = empty
    hold = true
    let freshRead = Task { await model.loadVirtualInterfaces(reopened) }
    while pending == nil { await Task.yield() }
    oldReply?.resume()
    await oldRead.value
    if case .loading? = model.virtualInterfacesState(for: reopened) {} else { fatalError("stale auth reply cleared current loading state") }
    expect(expirations.isEmpty, "dismissed visit cannot expire current session")
    pending?.resume(); pending = nil
    await freshRead.value
    if case .loaded(let result)? = model.virtualInterfacesState(for: reopened) { expect(result.ids.isEmpty, "explicit empty success") }
    else { fatalError("current retry failed") }

    payload = partial
    hold = true
    let priorAccount = Task { await model.loadVirtualInterfaces(reopened) }
    while pending == nil { await Task.yield() }
    await model.select(accountID: "b", kind: .dedicated)
    let second = model.target(for: first.name)!
    await model.open(second)
    let next = model.beginVirtualInterfaces(for: second)!
    payload = empty
    await model.loadVirtualInterfaces(next)
    pending?.resume(); pending = nil
    await priorAccount.value
    if case .loaded(let result)? = model.virtualInterfacesState(for: next) { expect(result.ids.isEmpty && queries.last == "account=b", "late same-name response cannot cross accounts") }
    else { fatalError("missing second account inventory") }

    status = 401
    payload = #"{"code":"INVALID_SESSION"}"#
    hold = true
    let priorSession = Task { await model.loadVirtualInterfaces(next) }
    while pending == nil { await Task.yield() }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts()
    await model.select(accountID: "b", kind: .dedicated)
    await model.open(second)
    let fresh = model.beginVirtualInterfaces(for: second)!
    pending?.resume(); pending = nil
    await priorSession.value
    expect(expirations.isEmpty && model.virtualInterfacesState(for: next) == nil, "reconnect invalidates old reads even for identical scope")
    await model.loadVirtualInterfaces(fresh)
    expect(expirations == [.invalidSession] && model.virtualInterfacesState(for: fresh) == nil, "only current auth failure expires session")
    print("Dedicated virtual interface inventory fixtures passed")
}
