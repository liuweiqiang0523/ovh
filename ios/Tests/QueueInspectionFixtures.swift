import Foundation

private func decodeTasks(_ json: String) -> [QueueTask] {
    (try? JSONDecoder().decode([QueueTask].self, from: Data(json.utf8))) ?? []
}

private func decodeHistory(_ json: String) -> [PurchaseRecord] {
    (try? JSONDecoder().decode([PurchaseRecord].self, from: Data(json.utf8))) ?? []
}

private let inspectionTasks = #"""
[
  {"id":"t1","planCode":"24sk1","planName":"Advance","accountId":"acc-a","status":"running","datacenter":"gra","retryCount":3,"options":["bandwidth-1"],"autoPay":false,"duration":"P1M","orderGroup":"g1","groupLimit":2},
  {"id":"t2","planCode":"24sk1","planName":"Advance","accountId":"acc-a","status":"paused","datacenter":"gra","retryCount":5,"options":["bandwidth-1"],"autoPay":false,"duration":"P1M","orderGroup":"g1","groupLimit":2},
  {"id":"t3","planCode":"24sk1","planName":"Advance","accountId":"acc-a","status":"running","datacenter":"fra","retryCount":1,"options":["bandwidth-1"],"autoPay":false,"duration":"P1M","orderGroup":"g1","groupLimit":2},
  {"id":"t4","planCode":"24sk1","planName":"Advance","accountId":"acc-b","status":"completed","datacenter":"gra","retryCount":9,"options":[],"autoPay":true,"duration":"P2M","orderId":"555"},
  {"id":"t5","planCode":"24sk1","planName":"Advance","accountId":"acc-a","status":"completed","datacenter":"gra","retryCount":7,"options":["bandwidth-1"],"autoPay":false,"duration":"P1M","orderId":"777","orderGroup":"g1","groupLimit":2},
  {"id":"t6","planCode":"25sk2","planName":"Rise","accountId":"acc-c","status":"failed","datacenter":"rbx","retryCount":2,"options":[],"stopReason":"maxRetries"}
]
"""#

@MainActor
func testQueueInspectionFixtures() async {
    let tasks = decodeTasks(inspectionTasks)
    expect(tasks.count == 6, "fixture queue decodes")

    // Group aggregation: account, plan, options, duration, auto-pay, coupon,
    // pre-order and order group define a bundle; DCs and statuses are summaries.
    let groups = QueueInspection.groups(tasks)
    expect(groups.count == 3, "three distinct bundles")
    let shared = groups[0]
    expect(shared.tasks.count == 4 && shared.total == 4, "shared bundle keeps all tasks")
    expect(shared.datacenters == [QueueGroup.DatacenterCount(code: "GRA", count: 3),
                                  QueueGroup.DatacenterCount(code: "FRA", count: 1)], "DC breakdown sorted by count")
    expect(shared.statuses.first?.status == "running" && shared.status == "running", "live status wins the group")
    expect(shared.orderedCount == 1, "completed tasks are counted inside the group")
    expect(shared.groupLimit == 2, "a single shared limit is surfaced")
    expect(groups[1].status == "completed" && groups[1].groupLimit == nil, "completed bundle without a limit")
    expect(groups[2].status == "failed" && groups[2].datacenters.first?.code == "RBX", "failed bundle")
    expect(QueueInspection.countOrders(tasks) == 3, "order count matches bundle count")
    expect(QueueInspection.groupStatus([tasks[1]]) == "paused", "paused-only group")
    expect(QueueInspection.groupStatus([tasks[3], tasks[4]]) == "completed", "all-completed group")
    expect(QueueInspection.groupStatus([tasks[3], tasks[5]]) == "failed", "mixed terminal group reports failure")

    let collision = decodeTasks(#"""
    [
      {"id":"comma","planCode":"24sk1","accountId":"acc-a","datacenter":"gra","status":"running","retryCount":0,"options":["a,b"]},
      {"id":"split","planCode":"24sk1","accountId":"acc-a","datacenter":"gra","status":"running","retryCount":0,"options":["a","b"]},
      {"id":"reordered","planCode":"24sk1","accountId":"acc-a","datacenter":"gra","status":"paused","retryCount":0,"options":["b","a"]}
    ]
    """#)
    expect(QueueInspection.groups(collision).map(\.total) == [1, 2], "bundle key keeps option boundaries and ignores list order")

    // Filter combinations: search terms AND status AND DC AND account facets.
    expect(QueueInspection.filter(tasks, query: "", status: .all).count == 6, "empty filter keeps all")
    expect(QueueInspection.filter(tasks, query: "24sk1", status: .active, datacenters: ["GRA"], accounts: ["acc-a"]).map(\.id) == ["t1"],
           "search, status, DC and account intersect")
    expect(QueueInspection.filter(tasks, query: "advance").count == 5, "plan name is searchable")
    expect(QueueInspection.filter(tasks, query: "gra 24sk1").map(\.id) == ["t1", "t2", "t4", "t5"], "all terms must match")
    expect(QueueInspection.filter(tasks, query: "acc-b").map(\.id) == ["t4"], "account ID is searchable")
    expect(QueueInspection.filter(tasks, query: "", status: .ended).map(\.id) == ["t4", "t5", "t6"], "ended filter")
    expect(QueueInspection.filter(tasks, query: "", accounts: ["acc-a"]).count == 4, "account facet only")

    let active = tasks.filter { QueueStatusFilter.active.includes($0.status) }
    let facets = QueueInspection.facets(active)
    expect(facets.datacenters == [QueueFacetOption(value: "FRA", count: 1), QueueFacetOption(value: "GRA", count: 1)],
           "DC facet counts follow the status scope")
    expect(facets.accounts == [QueueFacetOption(value: "acc-a", count: 2)], "account facet counts")
    let retained = QueueInspection.facets(active, selectedDatacenters: ["RBX"], selectedAccounts: ["acc-z"])
    expect(retained.datacenters.contains(QueueFacetOption(value: "RBX", count: 0)), "selected DC stays removable at zero")
    expect(retained.accounts.contains(QueueFacetOption(value: "acc-z", count: 0)), "selected account stays removable at zero")

    // Unpaid banner derivation: success + positive order + unpaid + unexpired.
    let now = ISO8601DateFormatter().date(from: "2026-12-06T10:00:00Z")!
    func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
    let history = decodeHistory(#"""
    [
      {"id":"h1","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"901","orderStatus":"notPaid","purchaseTime":"\#(iso(now.addingTimeInterval(-86_400)))","expirationTime":"\#(iso(now.addingTimeInterval(7_200)))","price":{"withTax":42.5,"currencyCode":"EUR"}},
      {"id":"h2","accountId":"acc-b","planCode":"24sk1","datacenter":"fra","status":"success","orderId":"902","orderStatus":"notPaid","purchaseTime":"\#(iso(now.addingTimeInterval(-86_400)))"},
      {"id":"h3","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"903","orderStatus":"paid","purchaseTime":"\#(iso(now.addingTimeInterval(-600)))","expirationTime":"\#(iso(now.addingTimeInterval(86_400)))"},
      {"id":"h4","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"0","orderStatus":"notPaid","purchaseTime":"\#(iso(now.addingTimeInterval(-600)))"},
      {"id":"h5","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"905","orderStatus":"notPaid","purchaseTime":"\#(iso(now.addingTimeInterval(-600)))","expirationTime":"\#(iso(now.addingTimeInterval(-60)))"},
      {"id":"h6","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"failed","orderId":"906","orderStatus":"notPaid","purchaseTime":"\#(iso(now.addingTimeInterval(-600)))"},
      {"id":"h7","accountId":"","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"907","orderStatus":"notPaid","purchaseTime":"\#(iso(now.addingTimeInterval(-600)))"},
      {"id":"h8","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"908","orderStatus":"notPaid","purchaseTime":"not a date"}
    ]
    """#)
    let unpaid = QueueInspection.unpaidOrders(history, now: now)
    expect(unpaid.map(\.orderId) == [901, 902], "unpaid orders filter and sort by deadline")
    expect(unpaid.first?.isDeadlineEstimated == false && unpaid.first?.orderId == 901 && unpaid.first?.amount == 42.5 && unpaid.first?.currency == "EUR", "price and order ID survive")
    expect(abs((unpaid.last?.deadline.timeIntervalSince(now) ?? 0) - 14 * 86_400) < 60, "missing expiry falls back to purchase + 15 days")

    func duplicate(_ account: String, _ order: String, _ status: String, expiry: String? = nil) -> PurchaseRecord {
        let expiryField = expiry.map {
            ",\"expirationTime\":" + String(decoding: try! JSONEncoder().encode($0), as: UTF8.self)
        } ?? ""
        return decodeHistory(#"[{"id":"copy","accountId":"\#(account)","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"\#(order)","orderStatus":"\#(status)","purchaseTime":"2026-12-05T10:00:00Z","retractionTime":"2099-01-01T00:00:00Z"\#(expiryField)}]"#)[0]
    }
    let firstOrder = history[0]
    let sameOrder = duplicate("acc-a", "901", "notPaid")
    expect(QueueInspection.unpaidOrders([firstOrder, sameOrder], now: now).count == 1,
           "duplicate rows must not inflate unpaid order count")
    for status in ["cancelled", "cancelling", "paid", "unknown", "expired"] {
        let conflict = duplicate("acc-a", "901", status)
        for rows in [[firstOrder, conflict], [conflict, firstOrder]] {
            expect(QueueInspection.unpaidOrders(rows, now: now).isEmpty, "conflicting \(status) cannot surface as unpaid")
        }
    }
    expect(QueueInspection.unpaidOrders([firstOrder, duplicate("ACC-A", "901", "cancelled"),
                                         duplicate("acc-a", "902", "cancelled")], now: now).count == 1,
           "another account or order must not suppress this one")
    expect(QueueInspection.unpaidOrders([duplicate("acc-a", "901", "")], now: now).isEmpty,
           "successful checkout without positive payment-state evidence is not a confirmed unpaid order")
    let retractionOnly = QueueInspection.unpaidOrders([sameOrder], now: now).first
    expect(retractionOnly?.isDeadlineEstimated == true && retractionOnly?.deadline == now.addingTimeInterval(14 * 86_400), "retraction must not be used as payment deadline")
    let expiredCopy = duplicate("acc-a", "901", "notPaid", expiry: "2026-12-06T09:00:00Z")
    expect(QueueInspection.unpaidOrders([firstOrder, expiredCopy], now: now).isEmpty,
           "expired duplicate must reconcile before deadline eligibility")
    for expiry in ["not a date", "2026-12-08T10:00:00Zgarbage", "2026-12-08T10:00:00.123Zgarbage",
                   "2026-12-08T10:00:00+00:60", "2026-12-08T24:00:00Z", "2027-02-29T10:00:00Z",
                   "2026-12-08T10:00:00+00", "2026-12-08T10:00:00.Z", "2026-12-08 10:00:00Z", "", "  "] {
        let malformed = duplicate("acc-a", "901", "notPaid", expiry: expiry)
        expect(QueueInspection.unpaidOrders([malformed], now: now).isEmpty,
               "malformed explicit expiry must not yield an explicit or estimated deadline: \(expiry.debugDescription)")
        expect(QueueInspection.unpaidOrders([firstOrder, malformed], now: now).isEmpty,
               "valid duplicate cannot override a malformed explicit expiry: \(expiry.debugDescription)")
    }
    // verify-queue-expiry.py checks these same fixtures against the Go watcher.
    struct ExpiryCase: Decodable {
        let expiry: String
        let unixSeconds: Int64?
        let nanosecond: Int?
        let clientRejects: Bool?
    }
    let cases = try! JSONDecoder().decode([ExpiryCase].self, from: Data(contentsOf: URL(fileURLWithPath: "Tests/queue-expiry.json")))
    expect(TimeZone.current.secondsFromGMT(for: now) == -8 * 3_600, "expiry fixtures require a non-UTC device timezone")
    var expiryFailures: [String] = []
    for fixture in cases {
        let row = duplicate("acc-a", "901", "notPaid", expiry: fixture.expiry)
        guard fixture.clientRejects != true, let seconds = fixture.unixSeconds, let ns = fixture.nanosecond else {
            if !QueueInspection.unpaidOrders([row], now: now).isEmpty ||
                !QueueInspection.unpaidOrders([firstOrder, row], now: now).isEmpty {
                expiryFailures.append("rejected explicit expiry allowed a cue (including fallback or duplicate): \(fixture.expiry.debugDescription)")
            }
            continue
        }
        // Split whole seconds and nanos so Date's Double precision at modern
        // dates doesn't hide truncation in the case near its 2001 reference date.
        let deadline = Date(timeIntervalSince1970: Double(seconds)).addingTimeInterval(Double(ns) / 1_000_000_000)
        let before = QueueInspection.unpaidOrders([row], now: deadline.addingTimeInterval(-0.001))
        if before.map(\.orderId) != [901] || before.first?.isDeadlineEstimated != false || before.first?.deadline != deadline {
            expiryFailures.append("expected explicit deadline and eligibility just before it: \(fixture.expiry.debugDescription)")
        }
        for tick in [deadline, deadline.addingTimeInterval(0.001)] {
            if !QueueInspection.unpaidOrders([row], now: tick).isEmpty {
                expiryFailures.append("still eligible at/after UTC deadline: \(fixture.expiry.debugDescription)")
            }
        }
    }
    expect(expiryFailures.isEmpty, expiryFailures.joined(separator: "\n"))
    let nextTick = QueueInspection.unpaidOrders(history, now: now.addingTimeInterval(7_200))
    expect(nextTick.map(\.orderId) == [902], "at the deadline tick the lead changes and the count shrinks")
    expect(QueueInspection.unpaidOrders(history, now: now.addingTimeInterval(15 * 86_400)).isEmpty,
           "after the final deadline the banner has no members")

    expect(QueueInspection.formatMs(210) == "210ms" && QueueInspection.formatMs(1_832) == "1.83s", "timing units switch at one second")
    expect(QueueInspection.parseDate("2026-12-06T10:00:00.000000") != nil, "panel local timestamp parses")
    expect(QueueInspection.parseDate("2026-12-06T10:00:00Z") != nil, "RFC 3339 timestamp parses")
    expect(QueueInspection.parseDate("not a date") == nil, "unparseable timestamps stay unknown")

    for latency in [-1, 0] {
        let json = #"{"totalMs":12,"outcome":"ordered","dispatch":{"wroteRequest":true,"detectionToWriteUs":\#(latency),"connectionReused":false,"prewarmed":false},"dispatchStats":{"samples":1,"p50Us":0,"p99Us":0}}"#
        let timing = try? JSONDecoder().decode(QueueTiming.self, from: Data(json.utf8))
        expect(timing?.totalMs == 12 && timing?.outcome == .ordered && timing?.dispatchStats?.samples == 1,
               "invalid dispatch latency must not drop the timing or valid stats")
        expect(timing?.dispatch?.detectionToWriteUs == (latency < 0 ? nil : 0),
               "negative dispatch latency is omitted even after a write; zero is valid (\(latency))")
    }

    // ---- Model + transport fixtures: timings read, tolerance and staleness ----
    let fullTimings = #"""
    {"timings":{
      "24sk1@gra":{"at":"2026-12-06T10:00:00.000000","totalMs":1832,
        "phases":[{"name":"查库存","ms":210},{"name":"建购物车","ms":180},{"name":"加购","ms":940}],
        "dispatch":{"wroteRequest":true,"detectionToWriteUs":12000,"connectionReused":true,"prewarmed":false},
        "dispatchStats":{"samples":256,"p50Us":8000,"p99Us":20000},"outcome":"unavailable"},
      "t4":{"at":"2026-12-06T11:00:00.000000","totalMs":900,"phases":[],"outcome":"ordered"},
      "bad":{"totalMs":-1},
      "worse":"not an object",
      "badstats":{"at":"2026-12-06T09:00:00.000000","totalMs":10,"phases":[],"outcome":"weird",
        "dispatch":{"wroteRequest":false,"detectionToWriteUs":123,"connectionReused":false,"prewarmed":false},
        "dispatchStats":{"samples":0,"p50Us":0,"p99Us":0}},
      "caf\u00e9":{"totalMs":4}
    }}
    """#
    let address = URL(string: "https://queue.example.test:8443/console/")!
    var timingBody = fullTimings
    var timingCode = 200
    var timingReads = 0
    var holdTiming = false
    var finishTiming: CheckedContinuation<Void, Never>?
    var historyBody = "[]"
    var historyCode = 200
    var requests: [URLRequest] = []
    let api = PanelAPI(address: address) { request in
        requests.append(request)
        let path = request.url?.path ?? ""
        let body: String
        var code = 200
        switch (request.httpMethod, path) {
        case ("GET", "/api/auth/status"):
            body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        case ("POST", "/api/auth/login"):
            body = #"{"success":true,"token":"queue-inspection-token"}"#
        case ("GET", "/api/monitor/status"):
            body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        case ("GET", "/api/monitor/subscriptions"): body = "[]"
        case ("GET", "/api/servers"): body = #"{"servers":[]}"#
        case ("GET", "/api/queue"): body = inspectionTasks
        case ("GET", "/api/queue/timings"):
            timingReads += 1
            body = timingBody
            code = timingCode
            if holdTiming { await withCheckedContinuation { finishTiming = $0 } }
        case ("GET", "/api/purchase-history"): body = historyBody; code = historyCode
        default: fatalError("unexpected queue inspection request: \(request.httpMethod ?? "") \(path)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = DashboardModel()
    await model.connect(api)
    await model.signIn(username: "user", password: "pass")
    expect(model.access == .ready, "fixture session ready")
    expect(model.queue.value?.count == 6, "queue snapshot decodes with inspection fields")
    expect(model.queue.value?.first?.duration == "P1M" && model.queue.value?.first?.orderGroup == "g1", "new queue fields decode")

    let timings = model.timings.value
    expect(timings?.timing(for: tasks[0]) == nil, "same plan and DC must not attribute a timing to this task")
    let legacyEntry = timings?.orderedEntries.first { $0.key == "24sk1@gra" }
    expect(legacyEntry?.isComposite == true, "composite diagnostic is explicitly classified as unattributed")
    let sharedTiming = legacyEntry?.timing
    expect(sharedTiming?.totalMs == 1_832 && sharedTiming?.outcome == .unavailable, "composite remains a standalone diagnostic")
    expect(timings?.orderedEntries.count == 4, "malformed entries dropped, valid siblings kept")
    expect(timings?.orderedEntries.contains { ["bad", "worse"].contains($0.key) } == false, "invalid entries never surface")
    let nonExact = decodeTasks(#"[{"id":"T4","planCode":"24sk1","datacenter":"GRA","status":"running","retryCount":0},{"id":"cafe\u0301","planCode":"24sk1","datacenter":"GRA","status":"running","retryCount":0},{"id":"café","planCode":"24sk1","datacenter":"gra","status":"running","retryCount":0}]"#)
    expect(timings?.timing(for: nonExact[0]) == nil, "no case folding for either key form")
    expect(timings?.timing(for: nonExact[1]) == nil && timings?.timing(for: nonExact[2])?.totalMs == 4, "exact UTF-8 task IDs")
    expect(sharedTiming?.slowestPhase?.name == "加购" && sharedTiming?.slowestPhase?.ms == 940, "slowest phase")
    expect(sharedTiming?.dispatch?.connectionReused == true && sharedTiming?.dispatchStats?.p99Us == 20_000, "dispatch diagnostics")
    expect(timings?.timing(for: model.queue.value![3])?.totalMs == 900, "task ID lookup")
    let failedTiming = timings?.orderedEntries.first { $0.key == "badstats" }?.timing
    expect(failedTiming?.dispatch == nil,
           "no dispatch latency when checkout did not write a request")
    expect(failedTiming?.outcome == .failed && failedTiming?.dispatchStats == nil,
           "unknown outcome fails closed and invalid stats are omitted")
    expect(timings?.orderedEntries.first?.key == "t4", "timings ordered newest first")

    // Missing / null maps are "no round yet", not an error.
    for empty in ["{}", #"{"timings":null}"#, #"{"timings":{}}"#, #"{"timings":{"":{"totalMs":1,"phases":[]}}}"#] {
        timingBody = empty
        await model.readTimings()
        expect(model.timings.error == nil && model.timings.value?.isEmpty == true, "missing timings map stays empty: \(empty)")
    }

    // A non-object map fails closed and keeps the previous value visible.
    timingBody = #"{"timings":"broken"}"#
    await model.readTimings()
    expect(model.timings.error == .invalidResponse && model.timings.value?.isEmpty == true,
           "non-object timings map is rejected")

    timingBody = fullTimings
    await model.readTimings()
    expect(model.timings.error == nil && model.timings.value?.orderedEntries.count == 4, "next successful read clears the error")

    // Overlapping reads: the newer request wins; the late older response is dropped.
    timingBody = #"{"timings":{"t4":{"at":"old","totalMs":5,"phases":[],"outcome":"ordered"}}}"#
    holdTiming = true
    let slow = Task { await model.readTimings() }
    while finishTiming == nil { await Task.yield() }
    timingBody = #"{"timings":{"t4":{"at":"newer","totalMs":7,"phases":[],"outcome":"ordered"}}}"#
    holdTiming = false
    await model.readTimings()
    expect(model.timings.value?.timing(for: tasks[3])?.totalMs == 7, "newer timing read applies")
    finishTiming?.resume()
    await slow.value
    expect(model.timings.value?.timing(for: tasks[3])?.totalMs == 7, "late older timing response is discarded")

    // Both directions across refresh paths; capture the payload and status before suspending.
    for generalStartsFirst in [true, false] {
        for oldCode in [200, 401, 429, 500] {
            finishTiming = nil
            holdTiming = true
            timingCode = oldCode
            timingBody = #"{"timings":{"t4":{"totalMs":11}}}"#
            let older = Task {
                if generalStartsFirst { await model.refresh() }
                else { await model.readTimings() }
            }
            while finishTiming == nil { await Task.yield() }
            holdTiming = false
            timingCode = 200
            timingBody = #"{"timings":{"t4":{"totalMs":22}}}"#
            if generalStartsFirst { await model.readTimings() }
            else { await model.refresh(.queue) }
            expect(model.timings.value?.timing(for: tasks[3])?.totalMs == 22, "newest distinct payload is published")
            finishTiming?.resume()
            await older.value
            expect(model.access == .ready && model.connectionError == nil && model.timings.error == nil
                   && model.timings.value?.timing(for: tasks[3])?.totalMs == 22 && !model.isReadingTimings,
                   "older timing \(oldCode) cannot overwrite newer result or change session/rate limit, general first: \(generalStartsFirst)")
        }
    }

    // A read that lands after a session change cannot repopulate state.
    holdTiming = true
    finishTiming = nil
    timingBody = fullTimings
    let stale = Task { await model.readTimings() }
    while finishTiming == nil { await Task.yield() }
    model.disconnect()
    finishTiming?.resume()
    await stale.value
    expect(model.timings.value == nil && !model.isReadingTimings, "old-session timings result is dropped")

    holdTiming = false
    timingBody = fullTimings
    timingCode = 200
    await model.connect(api)
    await model.signIn(username: "user", password: "pass")
    let beforeQueueRefresh = timingReads
    await model.refresh(.queue)
    expect(timingReads == beforeQueueRefresh + 1, "queue refresh also reads timings")

    historyBody = #"[{"id":"fresh","accountId":"acc-a","planCode":"24sk1","datacenter":"gra","status":"success","orderId":"901","orderStatus":"notPaid","purchaseTime":"2026-12-06T10:00:00Z"}]"#
    await model.refresh(.queue)
    expect(model.history.value?.map(\.id) == ["fresh"], "queue refresh rereads stored purchase history")
    historyCode = 500
    await model.refresh(.queue)
    expect(model.queue.error == nil && model.history.error == .http(500), "history failure stays separate from queue")
    historyCode = 200

    holdTiming = true
    finishTiming = nil
    let busy = Task { await model.refresh() }
    while finishTiming == nil { await Task.yield() }
    historyBody = "[]"
    var entered = false
    let entry = Task {
        entered = true
        await model.refreshOnEntry(.history)
    }
    while !entered { await Task.yield() }
    expect(model.history.value?.count == 1, "entry waits while the general refresh is busy")
    holdTiming = false
    finishTiming?.resume()
    await busy.value
    await entry.value
    expect(model.history.value?.isEmpty == true && model.history.error == nil, "busy queue entry does not drop the history reread")

    // A timing failure is supplementary: the queue snapshot stays valid.
    timingCode = 500
    timingBody = #"{"error":"private upstream detail"}"#
    await model.refresh(.queue)
    expect(model.queue.error == nil && model.queue.value?.count == 6, "timing failure does not invalidate the queue")
    expect(model.timings.error == .http(500) && model.timings.value != nil, "timing error is isolated and keeps prior data")

    // Rate limiting suppresses further timing reads until a refresh clears it.
    timingCode = 429
    await model.refresh(.queue)
    expect(model.connectionError == .rateLimited, "timing rate limit is surfaced")
    let blocked = timingReads
    await model.readTimings()
    expect(timingReads == blocked, "rate limit suppresses timing reads")

    // No write path is reachable from inspection.
    let timingRequests = requests.filter { $0.url?.path == "/api/queue/timings" }
    expect(!timingRequests.isEmpty, "timings endpoint was exercised")
    expect(timingRequests.allSatisfy { $0.httpMethod == "GET" && $0.url?.query == nil
        && $0.value(forHTTPHeaderField: "X-Auth-Token") == "queue-inspection-token"
        && $0.url?.host == "queue.example.test" && $0.url?.port == 8443 }, "timings reads stay on the authenticated origin root")
    for request in requests {
        let method = request.httpMethod ?? ""
        let path = request.url?.path ?? ""
        if method == "POST" { expect(path == "/api/auth/login", "only sign-in posts") }
        else { expect(method == "GET", "inspection never writes: \(method) \(path)") }
        expect(path == "/api/queue" || path == "/api/queue/timings" || !path.hasPrefix("/api/queue/"),
               "no per-task or bulk queue path is touched")
    }
    expect(requests.contains { $0.url?.path == "/api/queue/timings" }, "timings read happened")
    print("Queue inspection fixtures passed")
}
