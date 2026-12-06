import Foundation

@MainActor
func testCreationFixtures() async {
    let address = URL(string: "https://create.example.test:8443/panel")!
    var writes: [URLRequest] = []
    var reads = 0
    var paused = false
    var monitorWrites = 0
    var goodReceipt = true
    var hold = false
    var release: CheckedContinuation<Void, Never>?
    let api = PanelAPI(address: address) { request in
        let body: String
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/api/auth/status"): body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        case ("POST", "/api/auth/login"): body = #"{"success":true,"token":"fixture-create"}"#
        case ("GET", "/api/monitor/status"): body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        case ("GET", "/api/monitor/subscriptions"):
            body = """
            [{"planCode":"fixture-plan","options":["ram","disk"],"paused":\(paused)},{"planCode":"fixture-plan","options":[]}]
            """
        case ("POST", "/api/monitor/subscriptions/fixture-plan/pause"):
            let json = (try! JSONSerialization.jsonObject(with: request.httpBody!)) as! NSDictionary
            expect(json == ["optionsKey": "disk,ram", "paused": !paused], "pause and resume pin the exact configuration")
            monitorWrites += 1
            paused.toggle()
            body = paused ? #"{"status":"success","paused":true,"pausedTasks":1}"#
                : #"{"status":"success","paused":false,"pausedTasks":0,"heldTaskIds":["held-1"]}"#
        case ("GET", "/api/servers"):
            body = #"{"servers":[{"planCode":"stock-fixture","name":"Fixture Stock","datacenters":[{"datacenter":"TOR","availability":"unavailable"},{"datacenter":"gra,rbx","availability":"1H"}]}]}"#
        case ("GET", "/api/accounts"): body = #"{"accounts":[{"id":"one","name":"First","zone":"FR"},{"id":"two","name":"Second","zone":"FR"}]}"#
        case ("GET", "/api/purchase-history"):
            body = #"[{"id":"h1","planCode":"fixture-plan","datacenter":"gra","status":"uncertain","purchaseTime":"2026-01-01","accountId":"one","orderId":"42","orderStatus":"notPaid"}]"#
        case ("GET", "/api/ovh/account/orders"):
            expect(request.url?.query == "account=two", "orders pin explicitly selected account")
            body = #"[{"orderId":42,"accountId":"two","date":"2026-01-01","orderStatus":"delivering","priceWithTax":{"text":"10.00 EUR"}}]"#
        case ("GET", "/api/queue"): reads += 1; body = "[]"
        case ("GET", "/api/queue/timings"): body = "{}"
        case ("POST", "/api/queue"):
            writes.append(request)
            if hold { await withCheckedContinuation { release = $0 } }
            body = goodReceipt ? #"{"status":"success","id":"q1","ids":["q1","q2","q3","q4"],"count":4}"# : #"{"status":"success","count":0}"#
        default: fatalError("Unexpected creation fixture: \(request)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["X-Partial-Failures": "2"])!)
    }
    let model = DashboardModel()
    await model.connect(api)
    await model.signIn(username: "fixture-user", password: "fixture-input")
    let subscription = model.subscriptions.value!.first!.id
    let pause = model.prepareMonitorToggle(subscription)!
    expect(monitorWrites == 0, "staging monitor pause does not write")
    await model.confirmMonitorToggle(pause)
    await model.confirmMonitorToggle(pause)
    expect(monitorWrites == 1 && model.subscriptions.value?.first?.paused == true && model.monitorNotice == .saved(pausedTasks: 1, heldTasks: 0), "monitor mutation is single-use and reconciles")
    let resume = model.prepareMonitorToggle(subscription)!
    model.cancelMonitorToggle(resume)
    await model.confirmMonitorToggle(resume)
    expect(monitorWrites == 1, "cancelled monitor resume sends no write")
    await model.confirmMonitorToggle(model.prepareMonitorToggle(subscription)!)
    expect(monitorWrites == 2 && model.subscriptions.value?.first?.paused == false && model.monitorNotice == .saved(pausedTasks: 0, heldTasks: 1), "resume reports held tasks without writing to queue")
    await model.refresh(.history)
    expect(model.history.value?.first?.orderStatus == "notPaid", "history keeps purchase result separate from payment status")
    await model.refresh(.accounts)
    await model.readOrders(accountID: "missing")
    expect(model.orders.value == nil, "unknown account cannot request orders")
    await model.readOrders(accountID: "two")
    expect(model.orders.value?.items.first?.orderId == 42 && model.orders.value?.partialFailures == 2, "orders decode partial-failure metadata")
    var draft = QueueDraft()
    draft.accountIDs = ["two", "one"]
    draft.planCode = " fixture-plan "
    draft.datacenters = "GRA, rbx"
    draft.duration = " p1y "
    draft.options = "ram-fixture, disk-fixture"
    draft.retryInterval = "42"
    draft.coupon = " demo "
    draft.mode = .total
    let payload = draft.payload!
    expect(!payload.autoPay, "auto-pay defaults off")
    await model.refresh(.creation)
    let stock = model.catalog.value!.servers[0]
    let planOnly = QueueDraft(stockPlan: stock)
    expect(planOnly.planCode == "stock-fixture" && planOnly.datacenters.isEmpty, "a plan-only entry does not guess a site")
    var seeded = QueueDraft(stockPlan: stock, site: stock.datacenters[0])
    expect(seeded.planCode == "stock-fixture" && seeded.datacenters == "ca-east-tor-a", "an explicitly tapped site prefills one canonical target even if out of stock")
    expect(seeded.accountIDs.isEmpty && !seeded.autoPay && seeded.options.isEmpty && seeded.payload == nil, "stock context does not infer a purchasing account, options, or payment consent")
    expect(QueueDraft(stockPlan: stock, site: stock.datacenters[1]).datacenters.isEmpty, "malformed site data cannot seed multiple targets")
    seeded.accountIDs = ["two"]
    let stockReview = model.prepareCreation(seeded.payload!)!
    expect(stockReview.payload.planCode == "stock-fixture" && stockReview.payload.datacenters == ["ca-east-tor-a"] && stockReview.payload.account_ids == ["two"], "stock entry reaches the existing review with only the selected target and account")
    model.cancelCreation(stockReview)
    await model.confirmCreation(stockReview)
    expect(writes.isEmpty, "stock prefill, review and cancellation never submit")
    draft.datacenters = "GRA, gra"
    expect(draft.payload == nil, "duplicate datacenters rejected")
    draft.datacenters = "tor, ca-east-tor-a"
    expect(draft.payload == nil, "display/API aliases cannot create duplicate targets")
    draft.datacenters = "gra,rbx,sbg,lim"
    draft.quantity = "20"
    expect(draft.payload == nil, "fan-out cap enforced without silently changing quantity")
    let cancelled = model.prepareCreation(payload)!
    model.cancelCreation(cancelled)
    await model.confirmCreation(cancelled)
    expect(writes.isEmpty, "cancelled creation sends no request")
    let stale = model.prepareCreation(payload)!
    await model.refresh(.creation)
    await model.confirmCreation(stale)
    expect(writes.isEmpty, "refresh invalidates a staged creation")
    let approval = model.prepareCreation(payload)!
    expect(writes.isEmpty, "review does not submit")
    let before = reads
    await model.confirmCreation(approval)
    await model.confirmCreation(approval)
    expect(writes.count == 1 && reads == before + 1 && model.queueNotice == .created(4), "single-use confirmation submits and reloads once")
    let request = writes[0]
    expect(request.url?.port == 8443 && request.url?.query == nil && request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-create", "creation is same-origin and authenticated")
    let json = (try! JSONSerialization.jsonObject(with: request.httpBody!)) as! NSDictionary
    expect(json == ["account_id": "one", "account_ids": ["one", "two"], "planCode": "fixture-plan", "datacenters": ["gra", "rbx"], "quantity": 1, "purchaseMode": "total", "options": ["ram-fixture", "disk-fixture"], "retryInterval": 42, "autoPay": false, "duration": "P12M", "coupon": "demo"], "create wire shape matches queue handler")
    goodReceipt = false
    let beforeFailure = reads
    await model.confirmCreation(model.prepareCreation(payload)!)
    expect(writes.count == 2 && reads == beforeFailure + 1 && model.queueNotice == .uncertain(.invalidResponse), "ambiguous success reconciles without retrying")
    hold = true
    let pending = model.prepareCreation(payload)!
    let operation = Task { await model.confirmCreation(pending) }
    while release == nil { await Task.yield() }
    let oldReads = reads
    model.disconnect()
    release?.resume()
    await operation.value
    expect(reads == oldReads && model.queueNotice == nil && model.accounts.value == nil, "origin change ignores late creation response")
    print("Queue creation, orders/history and monitor mutation fixtures passed")
}
