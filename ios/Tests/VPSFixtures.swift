import Foundation

@MainActor
func testVPSFixtures() async throws {
    let address = URL(string: "https://vps-fixture.example.test:9443/panel")!
    var calls: [String] = []
    var running = false
    let api = PanelAPI(address: address) { request in
        expect(request.url?.host == address.host && request.url?.port == 9443, "stay on fixture origin")
        let key = "\(request.httpMethod!) \(request.url!.path)"
        calls.append(key)
        if !key.contains("/auth/") { expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "test-session", "VPS auth header") }
        var code = 200
        let body: String
        switch key {
        case "GET /api/auth/status": body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        case "POST /api/auth/login": body = #"{"success":true,"token":"test-session"}"#
        case "GET /api/monitor/status": body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        case "GET /api/monitor/subscriptions", "GET /api/queue": body = "[]"
        case "GET /api/queue/timings": body = "{}"
        case "GET /api/servers": body = #"{"servers":[]}"#
        case "GET /api/vps-monitor/status":
            body = """
            {"running":\(running),"check_interval":60,"subscriptions_count":1}
            """
        case "GET /api/vps-monitor/subscriptions":
            body = #"[{"id":"sub-1","planCode":"vps-a","ovhSubsidiary":"IE","datacenters":[],"monitorLinux":true,"monitorWindows":false,"notifyAvailable":true,"notifyUnavailable":false,"lastStatus":{"gra":"available"},"createdAt":"2026-01-01","retired":true}]"#
        case "GET /api/vps-monitor/subscriptions/sub-1/history":
            body = #"[{"timestamp":"2026-01-01","datacenter":"Gravelines","datacenterCode":"gra","status":"available","changeType":"initial","oldStatus":null}]"#
        case "GET /api/vps-monitor/models":
            expect(request.url?.query == "subsidiary=IE", "catalog is subsidiary-scoped")
            body = #"{"subsidiary":"IE","models":[{"planCode":"vps-a","name":"Fixture VPS","generation":"2026","datacenters":["gra"],"osChoices":["linux"]}]}"#
        case "POST /api/vps-monitor/check/vps-a":
            let data = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
            expect(data == ["ovhSubsidiary":"IE"], "manual check pins explicit subsidiary")
            body = #"{"status":"success","ovhSubsidiary":"IE","region":"EU","data":{"datacenters":[{"code":"gra","status":"available","linuxStatus":"available","windowsStatus":"unavailable","daysBeforeDelivery":1}]}}"#
        case "POST /api/vps-monitor/start": running = true; body = #"{"status":"info"}"#
        case "POST /api/vps-monitor/stop": running = false; code = 500; body = "{}"
        case "PUT /api/vps-monitor/interval":
            let data = try JSONSerialization.jsonObject(with: request.httpBody!) as! NSDictionary
            expect(data == ["interval":120], "interval payload uses seconds")
            body = #"{"status":"success"}"#
        case "POST /api/vps-monitor/subscriptions", "PUT /api/vps-monitor/subscriptions/sub-1":
            let data = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            expect(data["id"] == nil && data["autoPay"] as? Bool == false && data["ovhSubsidiary"] as? String == "IE", "encode only reviewed configuration")
            expect(data["planCode"] as? String == (key.hasPrefix("PUT") ? nil : "vps-b"), "edit cannot change plan")
            body = key.hasPrefix("PUT") ? #"{"status":"success"}"# : #"{"status":"warning"}"#
        case "DELETE /api/vps-monitor/subscriptions/sub-1", "DELETE /api/vps-monitor/subscriptions/clear": body = #"{"status":"success"}"#
        case "GET /api/accounts": body = #"{"accounts":[{"id":"eu","zone":"FR","name":"Fixture EU"},{"id":"us","zone":"US","name":"Fixture US"}]}"#
        default: fatalError("unexpected fixture request: \(key)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = DashboardModel()
    await model.connect(api)
    await model.signIn(username: "fixture", password: "fixture-only")
    await model.refresh(.vps)
    expect(model.vpsSubscriptions.value?.first?.retired == true, "retirement comes from server")
    let history = try await api.vpsHistory("sub-1", token: "test-session")
    expect(history.first?.datacenterCode == "gra", "history decodes separate endpoint")
    let catalog = try await api.vpsModels("IE", token: "test-session")
    expect(catalog.first?.osChoices == ["linux"], "catalog serves OS choices")
    expect(model.prepareWatch(.deleteVPS("clear")) == nil && model.prepareWatch(.vpsInterval(59)) == nil, "reject reserved ids and invalid interval")
    let stock = model.prepareWatch(.checkVPS(plan: "vps-a", subsidiary: "IE"))!
    await model.confirmWatch(stock)
    expect(model.vpsCheck.value?.data.datacenters.first?.windowsStatus == "unavailable", "manual check decodes per-OS state")
    let start = model.prepareWatch(.vpsRunning(true))!
    await model.confirmWatch(start)
    expect(model.vpsStatus.value?.running == true, "start info receipt reconciles")
    let stop = model.prepareWatch(.vpsRunning(false))!
    await model.confirmWatch(stop)
    await model.confirmWatch(stop)
    expect(Array(calls.suffix(3)) == ["POST /api/vps-monitor/stop", "GET /api/vps-monitor/status", "GET /api/vps-monitor/subscriptions"], "failed stop reconciles both snapshots without retry")
    expect(model.vpsStatus.value?.running == false, "reconciled stop may have taken effect")
    await model.confirmWatch(model.prepareWatch(.vpsInterval(120))!)
    await model.refresh(.accounts)
    var config = VPSConfig(ovhSubsidiary: "IE")
    config.autoOrder = true; config.autoOrderAccountId = "us"
    expect(model.prepareWatch(.saveVPS(id: nil, plan: "vps-b", config: config)) == nil, "reject cross-site order account")
    config.autoOrderAccountId = "eu"
    expect(model.prepareWatch(.saveVPS(id: nil, plan: "vps-a", config: config)) == nil, "reject duplicate subscription")
    await model.confirmWatch(model.prepareWatch(.saveVPS(id: nil, plan: "vps-b", config: config))!)
    await model.confirmWatch(model.prepareWatch(.saveVPS(id: "sub-1", plan: "vps-a", config: config))!)
    await model.confirmWatch(model.prepareWatch(.deleteVPS("sub-1"))!)
    await model.confirmWatch(model.prepareWatch(.clearVPS)!)
    expect(calls.contains("DELETE /api/vps-monitor/subscriptions/clear"), "clear uses explicit collection endpoint")
    print("VPS monitor fixtures passed")
}
