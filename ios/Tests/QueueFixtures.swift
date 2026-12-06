import Foundation

@MainActor
func testQueueFixtures() async {
    let address = URL(string: "https://queue.example.test:8443/console/")!
    let goodQueue = #"[{"id":"fixture-1","planCode":"fixture-plan","accountId":"fixture-account","status":"paused","datacenter":"gra","retryCount":2,"retryInterval":60}]"#
    var queueBody = goodQueue
    var writeCode = 200
    var writeBody = #"{"status":"success"}"#
    var writes: [URLRequest] = []
    var queueReads = 0
    var holdWrite = false
    var finishWrite: CheckedContinuation<Void, Never>?
    let api = PanelAPI(address: address) { request in
        let body: String
        var code = 200
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/api/auth/status"):
            body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        case ("POST", "/api/auth/login"):
            body = #"{"success":true,"token":"fixture-queue-token"}"#
        case ("GET", "/api/monitor/status"):
            body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        case ("GET", "/api/monitor/subscriptions"): body = "[]"
        case ("GET", "/api/servers"): body = #"{"servers":[]}"#
        case ("GET", "/api/queue"):
            queueReads += 1
            body = queueBody
        case ("GET", "/api/queue/timings"): body = "{}"
        case ("GET", "/api/purchase-history"): body = "[]"
        case ("PUT", "/api/queue/fixture-1/status"), ("PUT", "/api/queue/fixture-1/interval"), ("DELETE", "/api/queue/fixture-1"):
            expect(request.url?.port == 8443 && request.url?.query == nil, "mutation stays at HTTPS origin root")
            expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-queue-token", "mutation uses native auth")
            writes.append(request)
            if holdWrite { await withCheckedContinuation { finishWrite = $0 } }
            code = writeCode
            body = writeBody
        default: fatalError("Unexpected queue fixture request: \(request)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = DashboardModel()
    let id = "fixture-1"
    await model.connect(api)
    await model.signIn(username: "fixture-user", password: "fixture-input")
    expect(model.queue.value?.first?.accountId == "fixture-account", "queue decodes account context")
    expect(model.prepare(.pause, for: id) == nil, "cannot pause a paused task")
    for seconds in [0, 86401, 60] {
        expect(model.prepare(.interval(seconds), for: id) == nil, "invalid or unchanged interval cannot be staged")
    }
    let cancelled = model.prepare(.resume, for: id)!
    expect(writes.isEmpty, "staging never sends a write")
    model.cancel(cancelled)
    await model.confirm(cancelled)
    expect(writes.isEmpty, "cancelled approval cannot send a write")
    let outdated = model.prepare(.resume, for: id)!
    await model.refresh(.queue)
    await model.confirm(outdated)
    expect(writes.isEmpty, "refresh invalidates existing approval")

    func payload() -> NSDictionary? {
        guard let data = writes.last?.httpBody else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary
    }
    let resume = model.prepare(.resume, for: id)!
    queueBody = goodQueue.replacingOccurrences(of: "paused", with: "running")
    let before = queueReads
    await model.confirm(resume)
    expect(payload() == ["status": "running"], "resume payload mirrors the web API")
    expect(queueReads == before + 1 && model.queue.value?.first?.status == "running" && model.queueNotice == .saved, "success reloads server state")
    await model.confirm(resume)
    expect(writes.count == 1, "confirmation is single use")

    let pause = model.prepare(.pause, for: id)!
    queueBody = goodQueue
    await model.confirm(pause)
    expect(payload() == ["status": "paused"], "pause payload mirrors the web API")

    let interval = model.prepare(.interval(86400), for: id)!
    queueBody = goodQueue.replacingOccurrences(of: "60", with: "86400")
    await model.confirm(interval)
    expect(writes.last?.url?.path.hasSuffix("/interval") == true && payload() == ["retryInterval": 86400], "interval sends only the documented field")
    expect(model.queue.value?.first?.retryInterval == 86400, "interval displays reloaded value")

    let failed = model.prepare(.delete, for: id)!
    writeCode = 500
    writeBody = #"{"status":"error","error":"fixture private details"}"#
    queueBody = "<html>fixture broken response</html>"
    await model.confirm(failed)
    expect(writes.last?.httpMethod == "DELETE" && writes.last?.httpBody == nil, "single-task delete has no body")
    expect(model.queueNotice == .uncertain(.http(500)) && model.queue.error == .invalidResponse, "write failure is distinct from failed reconciliation")
    expect(model.prepare(.delete, for: id) == nil, "stale snapshots cannot authorize writes")

    writeCode = 200
    writeBody = #"{"status":"error"}"#
    queueBody = goodQueue
    await model.refresh(.queue)
    await model.confirm(model.prepare(.delete, for: id)!)
    expect(model.queueNotice == .uncertain(.invalidResponse), "a 2xx error envelope is not a success")

    queueBody = goodQueue.replacingOccurrences(of: "fixture-1", with: "clear")
    await model.refresh(.queue)
    expect(model.prepare(.delete, for: "clear") == nil, "single delete cannot hit bulk clear")
    queueBody = goodQueue.replacingOccurrences(of: "fixture-1", with: "x%2F..")
    await model.refresh(.queue)
    expect(model.prepare(.delete, for: "x%2F..") == nil, "ambiguous path segments cannot be mutated")

    queueBody = goodQueue
    await model.refresh(.queue)
    writeCode = 409
    writeBody = #"{"code":"QUEUE_ALREADY_ORDERED"}"#
    await model.confirm(model.prepare(.resume, for: id)!)
    expect(model.queueNotice == .uncertain(.alreadyOrdered), "already ordered conflict is surfaced safely")

    writeCode = 429
    let beforeLimit = queueReads
    await model.confirm(model.prepare(.delete, for: id)!)
    expect(queueReads == beforeLimit && model.prepare(.delete, for: id) == nil, "rate limit suppresses follow-up reads and blocks writes until refresh")

    await model.refresh(.queue)
    writeCode = 200
    writeBody = #"{"status":"success"}"#
    let removal = model.prepare(.delete, for: id)!
    holdWrite = true
    let inFlight = Task { await model.confirm(removal) }
    while finishWrite == nil { await Task.yield() }
    let beforeDisconnect = queueReads
    expect(model.isChangingQueue && model.prepare(.delete, for: id) == nil, "one mutation at a time")
    model.disconnect()
    finishWrite?.resume()
    await inFlight.value
    expect(queueReads == beforeDisconnect && model.queue.value == nil && model.queueNotice == nil, "old-session write result cannot reload or repopulate state")

    holdWrite = false
    await model.connect(api)
    await model.signIn(username: "fixture-user", password: "fixture-input")
    let removal2 = model.prepare(.delete, for: id)!
    queueBody = "[]"
    await model.confirm(removal2)
    expect(model.queue.value?.isEmpty == true && model.queueNotice == .saved, "deleted task disappears after reconciliation")
    print("Queue management fixtures passed")
}
