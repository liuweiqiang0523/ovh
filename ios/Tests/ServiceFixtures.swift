import Foundation

@MainActor
func testServiceFixtures() async throws {
    let address = URL(string: "https://panel.example.test:8443/console")!
    var writes: [URLRequest] = []
    var stopResult = 200
    var vpsState = "running"
    var vpsTaskPending = false
    var vpsTaskUnreadable = false
    var dedicatedTaskUnreadable = false
    var dedicatedPower = "poweron"
    var bootID = 1
    var savedAlias = "Lab example"
    var invalidList = false
    var revoked = false
    var slowIP: CheckedContinuation<Void, Never>?
    var holdIP = false
    var networkReads: [(account: String, path: String)] = []
    var nextNetworkBody = #"{"success":true,"network":{"connection":1000000000,"bandwidth":{"OvhToInternet":{"value":1000,"unit":"Mbps"}},"routing":{"ipv6":{"gateway":"2001:db8::1"}},"switching":{"name":"switch.fixture.test"},"ola":{"available":false,"supportedModes":["fixture-mode"]},"vmac":{"supported":true,"quota":0},"vrack":{"type":"fixture-type","bandwidth":0},"traffic":{"inputQuotaSize":0,"outputQuotaSize":{"value":25,"unit":"TB"},"isThrottled":false,"resetQuotaDate":"2030-01-01T00:00:00Z"}}}"#
    var nextNetworkStatus = 200
    var holdNextNetwork = false
    var slowNetwork: CheckedContinuation<Void, Never>?
    var requests: [URLRequest] = []
    let client = PanelAPI(address: address) { req in
        requests.append(req)
        let url = req.url!
        let path = url.path
        let account = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        expect(url.host == address.host && url.port == address.port && !path.hasPrefix("/console"), "origin-root service API")
        expect(req.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "service API auth header")
        if path != "/api/accounts" { expect(account == "fixture-a" || account == "fixture-b", "every service request explicitly scoped") }
        var status = 200
        var body: String
        switch (req.httpMethod, path) {
        case ("GET", "/api/accounts"):
            body = #"{"accounts":[{"id":"fixture-b","name":"B","zone":"US"},{"id":"fixture-a","name":"A","zone":"IE","isDefault":true}]}"#
        case ("GET", "/api/server-control/list"):
            body = invalidList ? #"{"success":true,"servers":[{"serviceName":"aliases"}]}"# : #"{"success":true,"servers":[{"serviceName":"ns.fixture.test","datacenter":"gra","state":"ok","ip":"192.0.2.10"}]}"#
        case ("GET", "/api/vps-control/list"):
            body = account == "fixture-b" ? #"{"success":true,"vps":[]}"# : #"{"success":true,"vps":[{"serviceName":"vps.fixture.test","state":"\#(vpsState)","model":"demo","vcore":2,"memoryMB":4096,"diskGB":80},{"serviceName":"other.fixture.test","error":"unavailable"}]}"#
        case ("GET", "/api/server-control/aliases"):
            body = #"{"ns.fixture.test":"\#(savedAlias)"}"#
        case ("PUT", "/api/server-control/ns.fixture.test/alias"):
            writes.append(req)
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: String]
            expect(json == ["alias": ""], "clear alias with actual handler payload")
            savedAlias = ""
            body = #"{"status":"success","service_name":"ns.fixture.test","alias":""}"#
        case ("POST", "/api/server-control/ns.fixture.test/reboot"),
             ("POST", "/api/vps-control/vps.fixture.test/reboot"),
             ("POST", "/api/vps-control/vps.fixture.test/start"):
            writes.append(req)
            expect(account == "fixture-a" && req.httpBody == nil, "scoped bodyless power request")
            body = path.contains("vps-control") ? #"{"success":true,"task":{"id":987}}"# : #"{"success":true,"taskId":9007199254740993}"#
        case ("PUT", "/api/server-control/ns.fixture.test/monitoring"):
            writes.append(req)
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Bool]
            expect(json == ["enabled": false], "write the reviewed explicit monitoring value")
            body = #"{"success":true}"#
        case ("POST", "/api/vps-control/vps.fixture.test/stop"):
            writes.append(req)
            expect(account == "fixture-a" && req.httpBody == nil, "exact bodyless stop request")
            status = stopResult
            vpsTaskPending = true
            body = #"{"success":true,"task":{"id":987}}"#
        case ("GET", _) where path.hasSuffix("/serviceinfo"):
            body = #"{"success":true,"serviceInfo":{"status":"ok","expiration":"2030-01-01","renewalType":null}}"#
        case ("GET", _) where path.hasSuffix("/hardware"):
            body = #"{"success":true,"hardware":{"processorName":"Fixture CPU","memorySize":{},"diskGroups":[{"numberOfDisks":2,"diskType":"SSD","diskSize":{"value":960,"unit":"GB"}}]}}"#
        case ("GET", _) where path.hasSuffix("/boot-mode"):
            body = #"{"success":true,"currentBootId":\#(bootID),"bootModes":[{"id":1,"bootType":"harddisk","active":\#(bootID == 1)},{"id":2,"bootType":"network","description":"Fixture PXE","active":\#(bootID == 2)},{"id":3,"bootType":"unknown","active":false,"error":"unavailable"}],"failed":1}"#
        case ("PUT", "/api/server-control/ns.fixture.test/boot-mode"):
            writes.append(req)
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Int]
            expect(account == "fixture-a" && json == ["bootId": 2], "boot mode uses the exact scoped bootId payload")
            bootID = 2
            body = #"{"success":true,"bootId":2}"#
        case ("GET", _) where path.hasSuffix("/boot-state"):
            body = #"{"success":true,"bootId":\#(bootID),"powerState":"\#(dedicatedPower)","bootType":"harddisk","effect":"active"}"#
        case ("GET", _) where path.hasSuffix("/monitoring"):
            body = writes.contains { $0.url?.path.hasSuffix("/monitoring") == true } ? #"{"success":true,"monitoring":false}"# : #"{"success":true,"monitoring":true}"#
        case ("GET", _) where path.hasSuffix("/network-specs"):
            expect(req.httpBody == nil && req.httpBodyStream == nil, "network specifications are bodyless GETs")
            expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "account", value: account!)], "one explicit account on the network specifications request")
            networkReads.append((account!, path))
            status = nextNetworkStatus
            body = nextNetworkBody
            if holdNextNetwork {
                holdNextNetwork = false
                await withCheckedContinuation { slowNetwork = $0 }
            }
        case ("GET", _) where path.hasSuffix("/network-interfaces"):
            body = #"{"success":true,"interfaces":[{"mac":"02:00:00:00:00:01","_detailError":"redacted"}],"failedCount":1}"#
        case ("GET", _) where path.hasSuffix("/ips"):
            if holdIP { await withCheckedContinuation { slowIP = $0 } }
            if revoked { status = 401; body = #"{"code":"INVALID_SESSION"}"# }
            else { body = path.contains("vps-control") ? #"{"success":true,"ips":[{"ipAddress":"2001:db8::2","gateway":"2001:db8::1","reverse":"node.example.test"}]}"# : #"{"success":true,"ips":[{"ip":"192.0.2.10/32","type":"unknown"}]}"# }
        case ("GET", _) where path.hasSuffix("/current-os"):
            body = #"{"success":true,"currentOS":null}"#
        case ("GET", _) where path.hasSuffix("/tasks"):
            if path.contains("server-control") && dedicatedTaskUnreadable {
                body = #"{"success":true,"tasks":[{"taskId":44,"status":"unknown","error":"unavailable"}],"failed":1}"#
                break
            }
            if path.contains("vps-control") && vpsTaskUnreadable {
                body = #"{"success":true,"tasks":[{"id":987,"error":"fetch failed"}]}"#
                break
            }
            body = path.contains("vps-control") ? #"{"success":true,"tasks":[{"id":987,"type":"stop","state":"\#(vpsTaskPending ? "todo" : "done")"}]}"# : #"{"success":true,"tasks":[{"taskId":"9007199254740993","function":"reboot","status":"done"}],"failed":0}"#
        default: fatalError("unexpected fixture route: \(path)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    var expiry: PanelError?
    let model = ServiceManagementModel { expiry = $0 }
    model.connect(client, token: "fixture-session")
    await model.loadAccounts()
    expect(model.accountID == "fixture-a", "default is an explicit known account")
    let dedicated = model.target(for: "ns.fixture.test")!
    await model.open(dedicated)
    expect(model.detail.hardware.value?.diskGroups?.first?.diskSize?.value == 960, "dedicated hardware")
    expect(model.detail.network.value?.routing?.ipv6?.gateway == "2001:db8::1", "dedicated network")
    expect(model.detail.network.value?.connection?.text?.contains("Gbps") == true, "bare numeric bandwidth")
    let specs = model.detail.network.value
    expect(networkReads.count == 1 && networkReads.last?.account == "fixture-a" && networkReads.last?.path == "/api/server-control/ns.fixture.test/network-specs", "initial specs use the exact selected service and account")
    expect(specs?.switching?.name == "switch.fixture.test" && specs?.ola?.available == false && specs?.ola?.supportedModes == ["fixture-mode"], "switch and OLA fields")
    expect(specs?.vmac?.supported == true && specs?.vmac?.quota == 0 && specs?.vrack?.type == "fixture-type" && specs?.vrack?.bandwidth?.text == "0 bps", "vMAC and vRack fields preserve zero")
    expect(specs?.traffic?.inputQuotaSize?.text == "0 B" && specs?.traffic?.outputQuotaSize?.text == "25 TB" && specs?.traffic?.isThrottled == false && specs?.traffic?.resetQuotaDate == "2030-01-01T00:00:00Z", "traffic fields preserve units, zero and explicit false")
    let defaultsName = "ovh-network-specs-fixtures-\(UUID())"
    let defaults = UserDefaults(suiteName: defaultsName)!
    defer { defaults.removePersistentDomain(forName: defaultsName) }
    let privacy = NetworkPrivacy(defaults: defaults)
    let ordinaryRate = specs?.bandwidth?.OvhToInternet
    expect(ordinaryRate?.unitIsPrivate == false && ordinaryRate?.text?.hasSuffix(" Mbps") == true,
           "ordinary units can stay visible with privacy enabled")
    let unusualUnits = try JSONDecoder().decode(ServiceNetwork.self, from: Data(#"{"connection":{"value":1,"unit":"node.fixture.test"},"traffic":{"outputQuotaSize":{"value":2,"unit":"2001:db8::1"}}}"#.utf8))
    let privateRate = unusualUnits.connection
    let privateQuota = unusualUnits.traffic?.outputQuotaSize
    let beforePrivacyToggle = requests.count
    expect(privacy.hidden && privateRate?.unitIsPrivate == true && privateQuota?.unitIsPrivate == true &&
           privacy.identifier(privateRate?.text) == "已隐藏" && privacy.identifier(privateQuota?.text) == "已隐藏" &&
           privacy.identifier(specs?.switching?.name) == "已隐藏" && privacy.identifier(specs?.routing?.ipv6?.gateway) == "已隐藏",
           "arbitrary units and network identifiers use the shared mask")
    privacy.hidden = false
    expect(privacy.identifier(privateRate?.text) == "1 node.fixture.test" &&
           privacy.identifier(privateQuota?.text) == "2 2001:db8::1" && requests.count == beforePrivacyToggle,
           "local privacy does not change transport")
    let fullNetworkBody = nextNetworkBody
    nextNetworkBody = #"{"success":true,"network":{"connection":0,"bandwidth":null,"ola":{"supportedModes":[]},"vmac":{"supported":false,"quota":null},"vrack":{"bandwidth":{"unit":"Mbps"}},"switching":null,"traffic":{"inputQuotaSize":null,"outputQuotaSize":"bad","isThrottled":"bad"}}}"#
    let beforeRefresh = requests.count
    await model.refreshNetwork(dedicated)
    let partial = model.detail.network.value
    expect(requests.count == beforeRefresh + 1 && networkReads.count == 2 && networkReads.last?.account == "fixture-a", "refresh uses only the scoped specs GET")
    expect(partial?.hasValues == true && partial?.connection?.text == "0 bps" && partial?.routing == nil && partial?.switching == nil, "partial payload retains usable fields")
    expect(partial?.ola?.available == nil && partial?.ola?.supportedModes == [] && partial?.vmac?.supported == false && partial?.vmac?.quota == nil && partial?.vrack?.bandwidth?.text == nil, "unknown, false and empty collection are distinct")
    expect(partial?.traffic != nil && partial?.traffic?.inputQuotaSize == nil && partial?.traffic?.outputQuotaSize == nil && partial?.traffic?.isThrottled == nil && partial?.traffic?.resetQuotaDate == nil, "missing and incompatible traffic fields remain unknown")
    nextNetworkBody = #"{"success":true,"network":{"traffic":{},"ola":null}}"#
    await model.refreshNetwork(dedicated)
    expect(model.detail.network.value?.hasValues == false && model.detail.network.error == nil, "empty specs are not a load failure")
    nextNetworkStatus = 500
    await model.refreshNetwork(dedicated)
    expect(model.detail.network.error == .http(500) && model.detail.network.value?.hasValues == false, "failed refresh preserves and marks previous data")
    nextNetworkStatus = 200
    nextNetworkBody = fullNetworkBody
    await model.refreshNetwork(dedicated)
    expect(model.detail.network.error == nil && model.detail.network.value?.hasValues == true, "a fresh read clears the error")
    let beforeInvalidTargets = requests.count
    for invalid in [ServiceTarget(accountID: "", kind: .dedicated, name: dedicated.name),
                    ServiceTarget(accountID: "fixture-a", kind: .vps, name: dedicated.name),
                    ServiceTarget(accountID: "fixture-a", kind: .dedicated, name: "../list")] {
        do { _ = try await client.serviceNetwork(invalid, token: "fixture-session"); fatalError("accepted invalid spec target") }
        catch let error as PanelError { expect(error == .invalidResponse, "invalid spec target is rejected before transport") }
    }
    await model.refreshNetwork(ServiceTarget(accountID: "fixture-a", kind: .dedicated, name: "NS.fixture.test"))
    await model.refreshNetwork(ServiceTarget(accountID: "fixture-b", kind: .dedicated, name: dedicated.name))
    expect(requests.count == beforeInvalidTargets, "no fallback for a wrong account or case-distinct service")

    holdNextNetwork = true
    let staleSpecs = Task { await model.refreshNetwork(dedicated) }
    while slowNetwork == nil { await Task.yield() }
    await model.select(accountID: "fixture-b", kind: .dedicated)
    let sameNameOtherAccount = model.target(for: dedicated.name)!
    nextNetworkBody = #"{"success":true,"network":{"connection":0}}"#
    await model.open(sameNameOtherAccount)
    slowNetwork?.resume()
    slowNetwork = nil
    await staleSpecs.value
    expect(networkReads.last?.account == "fixture-b" && networkReads.last?.path == "/api/server-control/ns.fixture.test/network-specs" && model.detail.network.value?.connection?.text == "0 bps", "late specs cannot cross accounts with the same service name")

    holdNextNetwork = true
    let beforeClose = Task { await model.refreshNetwork(sameNameOtherAccount) }
    while slowNetwork == nil { await Task.yield() }
    let beforeDuplicate = requests.count
    await model.refreshNetwork(sameNameOtherAccount)
    expect(requests.count == beforeDuplicate, "overlapping refreshes do not duplicate the GET")
    model.close(sameNameOtherAccount)
    nextNetworkBody = fullNetworkBody
    await model.open(sameNameOtherAccount)
    slowNetwork?.resume()
    slowNetwork = nil
    await beforeClose.value
    expect(model.detail.network.value?.vmac?.supported == true, "late specs from a closed selection cannot replace the reopened service snapshot")

    nextNetworkStatus = 401
    nextNetworkBody = #"{"code":"INVALID_SESSION"}"#
    holdNextNetwork = true
    let staleSession = Task { await model.refreshNetwork(sameNameOtherAccount) }
    while slowNetwork == nil { await Task.yield() }
    model.connect(client, token: "fixture-session")
    nextNetworkStatus = 200
    nextNetworkBody = fullNetworkBody
    await model.loadAccounts()
    await model.open(dedicated)
    slowNetwork?.resume()
    slowNetwork = nil
    await staleSession.value
    expect(expiry == nil && model.selected == dedicated && model.detail.network.value?.vmac?.supported == true && !model.isLoadingNetwork, "late unauthorized specs do not expire a new session")
    expect(writes.isEmpty, "specs detail and refresh add no writes")
    print("Dedicated network specifications fixtures passed")
    expect(model.detail.interfaces.value?.failedCount == 1, "partial NIC data")
    expect(model.detail.tasks.value?.tasks.first?.identifier == "9007199254740993", "exact task ID")
    expect(model.displayName(model.services.value!.first!) == "Lab example", "scoped aliases")
    holdIP = true
    let waitingOnNetwork = Task { await model.open(dedicated) }
    while slowIP == nil { await Task.yield() }
    let canReviewMonitoringWhileIPWaits = model.prepare(.monitoring(false))
    if let canReviewMonitoringWhileIPWaits { model.cancel(canReviewMonitoringWhileIPWaits) }
    holdIP = false
    slowIP?.resume()
    slowIP = nil
    await waitingOnNetwork.value
    expect(canReviewMonitoringWhileIPWaits != nil, "slow IP details must not lock out monitoring after its own state is loaded")
    dedicatedTaskUnreadable = true
    await model.refresh(dedicated)
    expect(model.prepare(.reboot) == nil && model.unavailableReason(.reboot)?.contains("任务状态不完整") == true,
           "boot-state omits reboot lookup failures; independent unreadable tasks still block reboot")
    expect(model.allows(.monitoring(false)), "unreadable power task does not block monitoring")
    dedicatedTaskUnreadable = false
    dedicatedPower = "unknown"
    await model.refresh(dedicated)
    expect(model.prepare(.reboot) == nil, "do not reboot when power state is unknown")
    dedicatedPower = "poweron"
    await model.refresh(dedicated)
    let cancelled = model.prepare(.monitoring(false))!
    model.cancel(cancelled)
    await model.confirm(cancelled)
    expect(writes.isEmpty, "cancel writes nothing")
    let approved = model.prepare(.monitoring(false))!
    expect(writes.isEmpty, "prepare writes nothing")
    await model.confirm(approved)
    await model.confirm(approved)
    expect(writes.count == 1 && model.detail.monitoring.value == false, "single-use write with readback")
    let reboot = model.prepare(.reboot)!
    await model.confirm(reboot)
    expect(model.notice == .accepted(.reboot, taskID: "9007199254740993") && writes.last?.url?.lastPathComponent == "reboot", "dedicated reboot accepted, not called completed")
    await model.confirm(model.prepare(.alias(""))!)
    expect(model.displayName(model.services.value!.first!) == "ns.fixture.test", "cleared alias is read back")
    let stale = model.prepare(.reboot)!
    model.close(dedicated)
    await model.confirm(stale)
    expect(writes.count == 3, "leaving a detail invalidates approvals")
    invalidList = true
    await model.reloadList()
    expect(model.services.error == .invalidResponse && model.services.value?.count == 1, "invalid list preserves stale snapshot")
    expect(model.target(for: "aliases") == nil, "reject reserved names")
    invalidList = false

    await model.select(accountID: "fixture-a", kind: .vps)
    let vps = model.target(for: "vps.fixture.test")!
    expect(model.services.value?.first?.memoryMB == 4096, "VPS specs")
    await model.open(vps)
    expect(model.detail.ips.value?.first?.address == "2001:db8::2" && model.detail.os.value != nil, "VPS IPv6 and null current OS")
    expect(model.prepare(.start) == nil && model.prepare(.monitoring(true)) == nil, "require supported action and matching state")
    vpsTaskUnreadable = true
    await model.refresh(vps)
    expect(model.prepare(.stop) == nil, "incomplete task status must block power changes")
    vpsTaskUnreadable = false
    await model.refresh(vps)
    await model.confirm(model.prepare(.reboot)!)
    expect(writes.last?.url?.path == "/api/vps-control/vps.fixture.test/reboot", "VPS reboot uses VPS route")
    expect(model.notice == .accepted(.reboot, taskID: "987"), "VPS power returns nested task ID")
    stopResult = 409
    let stop = model.prepare(.stop)!
    await model.confirm(stop)
    await model.confirm(stop)
    expect(writes.count == 5 && model.notice == .uncertain(.http(409)), "no retry after conflict; outcome shown")
    expect(model.detail.tasks.value?.tasks.first?.identifier == "987", "refresh tasks on ambiguous write")
    expect(model.prepare(.stop) == nil, "pending VPS task blocks another power action")
    vpsTaskPending = false
    vpsState = "stopped"
    await model.refresh(vps)
    await model.confirm(model.prepare(.start)!)
    expect(writes.last?.url?.path == "/api/vps-control/vps.fixture.test/start", "stopped VPS can explicitly start")
    let cross = model.prepare(.start)!
    holdIP = true
    let late = Task { await model.open(vps) }
    while slowIP == nil { await Task.yield() }
    await model.select(accountID: "fixture-b", kind: .vps)
    slowIP?.resume()
    await late.value
    await model.confirm(cross)
    expect(model.accountID == "fixture-b" && model.services.value?.isEmpty == true && model.detail.ips.value == nil && writes.count == 6, "discard late detail on account switch")
    holdIP = false
    await model.select(accountID: "fixture-a", kind: .vps)
    revoked = true
    await model.open(vps)
    expect(expiry == .invalidSession && model.services.value == nil && model.detail.ips.value == nil, "drop data and invalidate session")
    revoked = false
    model.connect(client, token: "fixture-session")
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    slowIP = nil
    holdIP = true
    let beforeDisconnect = Task { await model.open(vps) }
    while slowIP == nil { await Task.yield() }
    model.reset()
    slowIP?.resume()
    await beforeDisconnect.value
    expect(model.accountID == nil && model.detail.ips.value == nil && !model.isLoadingDetail, "discard an in-flight result on disconnect")
    holdIP = false
    writes.removeAll()
    model.connect(client, token: "fixture-session")
    await model.loadAccounts()
    await model.open(dedicated)
    await model.loadBootModes(dedicated)
    expect(model.prepare(.bootMode(1)) == nil && model.prepare(.bootMode(3)) == nil && model.prepare(.bootMode(4)) == nil,
           "cannot select current, unreadable or unlisted boot options")
    let mode = model.prepare(.bootMode(2))!
    await model.refresh(dedicated)
    expect(!model.canConfirm(mode), "refresh invalidates the reviewed boot change even if still selectable")
    await model.confirm(mode)
    expect(writes.isEmpty, "stale boot confirmation sends nothing")
    await model.loadBootModes(dedicated)
    await model.confirm(model.prepare(.bootMode(2))!)
    expect(writes.map { $0.url!.lastPathComponent } == ["boot-mode"], "boot-mode change never chains a reboot")
    expect(model.detail.boot.value?.bootId == 2 && model.detail.bootModes.value == nil, "read back boot state, discard the previous option catalog")
    await model.loadBootModes(dedicated)
    expect(model.prepare(.bootMode(2)) == nil && model.prepare(.bootMode(1)) != nil, "changed bootId becomes current on reread")
    print("Dedicated-server and VPS management fixtures passed")
    await testRescueWorkflow()
}
