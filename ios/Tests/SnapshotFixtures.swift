import Foundation

@MainActor
private final class SnapshotFixtureReceiptStorage: ServiceReceiptStorage {
    var denyRead = false
    var failArtifact: URL?
    private(set) var artifactWrites: [URL] = []
    lazy var storage = LocalServiceReceiptStorage(file: file) { [unowned self] data, url, options in
        artifactWrites.append(url)
        if url == failArtifact { throw CocoaError(.fileWriteNoPermission) }
        try data.write(to: url, options: options)
    }
    private let file: URL
    init(file: URL) { self.file = file }
    func read() throws -> Data? {
        if denyRead { throw CocoaError(.fileReadNoPermission) }
        return try storage.read()
    }
    func write(_ data: Data) throws { try storage.write(data) }
}

@MainActor
func testSnapshotReads() async throws {
    let address = URL(string: "https://snapshot.example.test:8443/console")!
    let target = ServiceTarget(accountID: "fixture-a", kind: .vps, name: "vps.fixture.test")
    let path = "/api/vps-control/vps.fixture.test"
    var status = 200
    var body = #"{"success":true,"snapshot":{"id":9007199254740993,"description":"before","creationDate":"2030-01-01T00:00:00Z","region":"GRA"}}"#
    var backup = false
    var calls = 0
    let client = PanelAPI(address: address) { request in
        calls += 1
        let url = request.url!
        expect(url.host == address.host && url.port == 8443 && url.path == path + (backup ? "/automated-backup" : "/snapshot"), "exact origin-root snapshot and backup endpoints")
        expect(url.query == "account=fixture-a" && request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "explicit snapshot scope and auth")
        expect(request.httpMethod == "GET" && request.httpBody == nil, "bodyless read")
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let existing = try await client.vpsSnapshot(target, token: "fixture-session")
    expect(existing?.id == "9007199254740993" && existing?.description == "before" && existing?.region == "GRA" && existing?.creationDate == "2030-01-01T00:00:00Z", "read exact snapshot identity and metadata")
    body = #"{"success":true,"snapshot":null}"#
    let missing = try await client.vpsSnapshot(target, token: "fixture-session")
    expect(missing == nil, "panel normalizes upstream 404 to explicit null")
    for (code, json, expected) in [(404, "{}", PanelError.http(404)), (500, "{}", .http(500)),
                                    (200, #"{"success":true}"#, .invalidResponse),
                                    (200, #"{"success":true,"snapshot":{}}"#, .invalidResponse),
                                    (200, #"{"success":false,"snapshot":null}"#, .invalidResponse)] {
        status = code
        body = json
        do { _ = try await client.vpsSnapshot(target, token: "fixture-session"); fatalError("failure is not an empty snapshot") }
        catch let error as PanelError { expect(error == expected, "read failure preserved") }
    }
    backup = true
    status = 200
    body = #"{"success":true,"automatedBackup":{"rotation":7,"schedule":"02:00","state":"enabled"}}"#
    let info = try await client.vpsAutomatedBackup(target, token: "fixture-session")
    expect(info?.rotation == 7 && info?.schedule == "02:00" && info?.state == "enabled", "read backup metadata from audited GET")
    body = #"{"success":true,"automatedBackup":null}"#
    let absent = try await client.vpsAutomatedBackup(target, token: "fixture-session")
    expect(absent == nil, "explicit backup null")
    status = 404
    do { _ = try await client.vpsAutomatedBackup(target, token: "fixture-session"); fatalError("panel 404 is not absent backup") }
    catch let error as PanelError { expect(error == .http(404), "unsupported/unavailable backup route preserved") }
    let before = calls
    for invalid in [ServiceTarget(accountID: target.accountID, kind: .dedicated, name: target.name),
                    ServiceTarget(accountID: target.accountID, kind: .vps, name: "list"),
                    ServiceTarget(accountID: "", kind: .vps, name: target.name)] {
        do { _ = try await client.vpsSnapshot(invalid, token: nil); fatalError("invalid target") }
        catch let error as PanelError { expect(error == .invalidResponse, "reject unsafe targets") }
    }
    expect(calls == before, "invalid target never reaches transport")
    print("VPS snapshot and automated backup read fixtures passed")
}

@MainActor
func testSnapshotWorkflow() async throws {
    let address = URL(string: "https://snapshot.example.test/console")!
    let path = "/api/vps-control/vps.fixture.test"
    var record = "null"
    func snapshot(_ id: Int, _ description: String = "before") -> String {
        #"{"id":"\#(id)","creationDate":"2030-01-01T00:00:00Z","description":"\#(description)"}"#
    }
    var reads = 0
    var writes: [String] = []
    var readStatus = 200
    var writeStatus = 200
    var snapshotOnWrite: String?
    var expectedDescription: String? = "before"
    var taskState = "done"
    var taskID = "9007199254740993"
    var taskWireID: String?
    var createReceiptID = "9007199254740993"
    var duringWrite: (() async throws -> Void)?
    var listStatus = 200
    var exactTaskReads = 0
    var holdRead = false
    var suspendedRead: CheckedContinuation<Void, Never>?
    let transport: PanelAPI.Transport = { request in
        let url = request.url!
        if url.path != "/api/accounts" {
            expect(url.query == "account=fixture-a" || url.query == "account=fixture-b", "explicit account for all workflow requests")
        }
        var status = 200
        let json: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/accounts"):
            json = #"{"accounts":[{"id":"fixture-a","name":"A","zone":"IE"},{"id":"fixture-b","name":"B","zone":"US"}]}"#
        case ("GET", "/api/server-control/list"): json = #"{"success":true,"servers":[]}"#
        case ("GET", "/api/vps-control/list"):
            status = listStatus
            json = #"{"success":true,"vps":[{"serviceName":"vps.fixture.test"},{"serviceName":"other.fixture.test"}]}"#
        case ("GET", path + "/tasks/9007199254740993"):
            exactTaskReads += 1
            let wireID = taskWireID ?? "\"\(taskID)\""
            json = #"{"success":true,"task":{"id":\#(wireID),"type":"createSnapshot","state":"\#(taskState)"}}"#
        case ("GET", "/api/server-control/aliases"): json = "{}"
        case ("GET", _) where url.path.hasSuffix("/tasks"): json = #"{"success":true,"tasks":[]}"#
        case ("GET", _) where url.path.hasSuffix("/serviceinfo"): json = #"{"success":true,"serviceInfo":{}}"#
        case ("GET", _) where url.path.hasSuffix("/ips"): json = #"{"success":true,"ips":[]}"#
        case ("GET", _) where url.path.hasSuffix("/current-os"): json = #"{"success":true,"currentOS":null}"#
        case ("GET", _) where url.path.hasSuffix("/automated-backup"):
            status = 404; json = "{}"
        case ("GET", _) where url.path.hasSuffix("/snapshot"):
            reads += 1
            status = readStatus
            json = #"{"success":true,"snapshot":\#(record)}"#
            if holdRead {
                holdRead = false
                await withCheckedContinuation { suspendedRead = $0 }
            }
        case (_, path + "/snapshot"), (_, path + "/snapshot/revert"):
            expect(url.query == "account=fixture-a", "write never falls through to another account")
            let method = request.httpMethod!
            writes.append(method + " " + url.path)
            let payload = try request.httpBody.map { try JSONSerialization.jsonObject(with: $0) }
            switch (method, url.path) {
            case ("POST", path + "/snapshot"):
                let expected = expectedDescription.map { ["description": $0] } ?? [:]
                expect(payload as? [String: String] == expected, "create sends reviewed optional description")
            case ("PUT", path + "/snapshot"):
                expect(payload as? [String: String] == ["description": ""], "rename sends only description, including clear")
            case ("POST", path + "/snapshot/revert"), ("DELETE", path + "/snapshot"):
                fatalError("destructive snapshot requests must never reach transport")
            default: fatalError("unexpected snapshot write")
            }
            try await duringWrite?()
            status = writeStatus
            if let snapshotOnWrite { record = snapshotOnWrite }
            json = method == "PUT" ? #"{"success":true}"# : #"{"success":true,"task":{"id":\#(createReceiptID)}}"#
        default: fatalError("unexpected fixture route: \(url.path)")
        }
        if request.httpBody != nil { expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json", "write content type") }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let client = PanelAPI(address: address, transport: transport)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("receipts.json")
    let failedInitFile = directory.appendingPathComponent("interrupted.json")
    var storage = SnapshotFixtureReceiptStorage(file: failedInitFile)
    var model = ServiceManagementModel(receiptStorage: storage) { _ in fatalError("unexpected expiry") }
    model.connect(client, token: nil)
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    let target = model.target(for: "vps.fixture.test")!
    await model.open(target)
    readStatus = 404
    await model.loadSnapshots(target)
    expect(model.snapshot.error == .http(404) && model.prepareSnapshot(.create("before"), for: target) == nil, "panel 404 blocks creation")
    readStatus = 200
    await model.loadSnapshots(target)
    await model.loadAutomatedBackup(target)
    expect(model.automatedBackup.error == .http(404), "unsupported backup does not gate snapshot actions")
    let cancelled = model.prepareSnapshot(.create("before"), for: target)!
    model.cancelSnapshot(cancelled)
    await model.confirmSnapshot(cancelled)
    expect(writes.isEmpty, "review and cancel cause no write")
    let initMarker = failedInitFile.appendingPathExtension("initialized")
    let unsavable = model.prepareSnapshot(.create("before"), for: target)!
    storage.failArtifact = initMarker
    await model.confirmSnapshot(unsavable)
    let fm = FileManager.default
    expect(writes.isEmpty && model.snapshotNotice == .preflightFailed(.receiptStorageUnavailable) &&
           storage.artifactWrites == [initMarker] && !fm.fileExists(atPath: failedInitFile.path) && !fm.fileExists(atPath: initMarker.path),
           "a failed marker write prevents both ledger publication and dispatch")

    let interrupted = model.prepareSnapshot(.create("before"), for: target)!
    storage.failArtifact = failedInitFile
    await model.confirmSnapshot(interrupted)
    expect(writes.isEmpty && model.snapshotNotice == .preflightFailed(.receiptStorageUnavailable) &&
           storage.artifactWrites == [initMarker, initMarker, failedInitFile] &&
           fm.fileExists(atPath: initMarker.path) && !fm.fileExists(atPath: failedInitFile.path),
           "a failed first ledger write leaves the marker-only crash state and sends no request")
    let afterCrash = ServiceManagementModel(receiptStorage: LocalServiceReceiptStorage(file: failedInitFile)) { _ in
        fatalError("unexpected expiry")
    }
    afterCrash.connect(client, token: nil)
    await afterCrash.loadAccounts()
    await afterCrash.select(accountID: "fixture-a", kind: .vps)
    await afterCrash.open(target)
    await afterCrash.loadSnapshots(target)
    expect(afterCrash.prepareSnapshot(.create("before"), for: target) == nil && writes.isEmpty,
           "marker-only restart must not authorize a fresh approval")

    // Start the happy path in a genuinely new synthetic store.
    storage = SnapshotFixtureReceiptStorage(file: file)
    model = ServiceManagementModel(receiptStorage: storage) { _ in fatalError("unexpected expiry") }
    model.connect(client, token: nil)
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    let create = model.prepareSnapshot(.create("before"), for: target)!
    expect(create.target == target && create.snapshot == nil && writes.isEmpty, "creation review freezes target and empty slot")
    snapshotOnWrite = snapshot(7)
    await model.confirmSnapshot(create)
    await model.confirmSnapshot(create)
    expect(writes == ["POST " + path + "/snapshot"] && model.snapshot.value.flatMap { $0 }?.description == "before", "single creation with readback")
    expect(model.snapshotNotice == .reconciled(.snapshotCreate, taskID: "9007199254740993", state: "done"), "reconciled receipt preserves exact task ID")

    for action in [VPSSnapshotAction.delete, .revert] {
        expect(model.prepareSnapshot(action, for: target) == nil, "destructive snapshot actions cannot be approved")
        let forged = ServiceManagementModel.SnapshotApproval(target: target, accountLabel: "A", action: action, snapshot: model.snapshot.value ?? nil)
        await model.confirmSnapshot(forged)
        let before = writes.count
        do {
            _ = try await client.applySnapshotAction(action, to: target, token: nil)
            fatalError("destructive snapshot API action must throw before transport")
        } catch let error as PanelError {
            expect(error == .invalidResponse && writes.count == before, "destructive snapshot API action never reaches transport")
        }
    }
    expect(writes.count == 1, "neither boundary sends a destructive request")

    let failedReview = model.prepareSnapshot(.rename(""), for: target)!
    readStatus = 500
    await model.confirmSnapshot(failedReview)
    expect(writes.count == 1 && model.snapshotNotice == .preflightFailed(.http(500)), "failed preflight never submits edit")
    readStatus = 200
    await model.loadSnapshots(target)
    let replace = model.prepareSnapshot(.rename(""), for: target)!
    record = snapshot(8)
    await model.confirmSnapshot(replace)
    expect(writes.count == 1 && model.snapshotNotice == .changed, "changed snapshot rejected after fresh preflight")
    expect(model.snapshot.value.flatMap { $0 }?.id == "8", "preflight shows replacement")

    snapshotOnWrite = snapshot(9, "")
    let rename = model.prepareSnapshot(.rename(""), for: target)!
    writeStatus = 500
    let before = reads
    await model.confirmSnapshot(rename)
    expect(writes.last == "PUT " + path + "/snapshot", "only reviewed description sent")
    expect(reads == before + 2 && model.snapshot.value.flatMap { $0 }?.description == "", "failure gets preflight and readback, not a retry")
    expect(model.prepareSnapshot(.rename("other"), for: target) == nil, "matching description on replacement does not reconcile uncertain edit")
    storage = SnapshotFixtureReceiptStorage(file: file)
    model = ServiceManagementModel(receiptStorage: storage) { _ in fatalError("unexpected expiry") }
    model.connect(client, token: nil)
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.rename("other"), for: target) == nil,
           "restored description edit remains blocked by a different snapshot identity")
    record = snapshot(8, "")
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.rename("other"), for: target) != nil, "same identity and exact changed description reconcile uncertain edit")

    record = "null"
    snapshotOnWrite = nil
    writeStatus = 200
    taskState = "doing"
    expectedDescription = nil
    await model.loadSnapshots(target)
    let pending = model.prepareSnapshot(.create(""), for: target)!
    duringWrite = {
        let ledger = try ReceiptFixtureEnvelope.payload(at: file)
        let marker = file.appendingPathExtension("initialized")
        expect(FileManager.default.fileExists(atPath: marker.path) && ledger.contains("snapshotCreate"),
               "initialization evidence and reservation are already on disk before transport")
        let restarted = ServiceManagementModel(receiptStorage: LocalServiceReceiptStorage(file: file)) { _ in
            fatalError("unexpected expiry")
        }
        restarted.connect(client, token: "replacement-session")
        await restarted.loadAccounts()
        await restarted.select(accountID: "fixture-a", kind: .vps)
        await restarted.open(target)
        await restarted.loadSnapshots(target)
        expect(restarted.snapshotReceiptNotice(for: target) == .uncertain(.receiptOutcomeUnknown) &&
               restarted.prepareSnapshot(.create(""), for: target) == nil,
               "recreating the model before the response preserves the provisional lock")
    }
    await model.confirmSnapshot(pending)
    duringWrite = nil
    expect(model.prepareSnapshot(.create(""), for: target) == nil, "second approval blocked while accepted create is unresolved with empty snapshot and recent tasks")
    storage = SnapshotFixtureReceiptStorage(file: file)
    model = ServiceManagementModel(receiptStorage: storage) { _ in fatalError("unexpected expiry") }
    model.connect(PanelAPI(address: URL(string: "https://SNAPSHOT.example.test:443/other")!, transport: transport), token: "replacement-session")
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil && writes.count == 3,
           "a recreated model blocks a new approval for the same HTTPS origin, account and VPS")
    model.close(target)
    await model.open(target)
    taskID = "9007199254740994"
    taskState = "error"
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil, "navigation and a mismatched terminal task do not clear receipt")
    let otherVPS = model.target(for: "other.fixture.test")!
    await model.open(otherVPS)
    await model.loadSnapshots(otherVPS)
    expect(model.prepareSnapshot(.create(""), for: otherVPS) != nil, "receipt is scoped to one VPS")
    await model.open(target)
    taskID = "9007199254740993"
    taskState = "done"
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil, "successful task with an empty readback still blocks approval")
    taskState = "error"
    taskWireID = "9007199254740993.1"
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil,
           "fractional snapshot task ID cannot reconcile an exact pending task")
    taskWireID = nil
    storage.denyRead = true
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil, "unavailable storage never unlocks an unknown result")
    storage.denyRead = false
    storage.failArtifact = file
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil,
           "an exact terminal read cannot clear the block if durable removal fails")
    storage.failArtifact = nil
    await model.loadSnapshots(target)
    expect(exactTaskReads > 0 && model.prepareSnapshot(.create(""), for: target) != nil, "exact terminal task and fresh snapshot permit a new approval")

    listStatus = 500
    await model.reloadList()
    expect(model.services.error == .http(500), "fixture has stale service list")
    listStatus = 200
    await model.loadSnapshots(target)
    expect(model.services.error == nil, "snapshot refresh repairs list gate")
    let refreshed = model.prepareSnapshot(.create("before"), for: target)!
    await model.loadSnapshots(target)
    await model.confirmSnapshot(refreshed)
    expect(writes.count == 3, "refresh invalidates approval even when snapshot is unchanged")
    let stale = model.prepareSnapshot(.create("before"), for: target)!
    holdRead = true
    let confirmation = Task { await model.confirmSnapshot(stale) }
    while suspendedRead == nil { await Task.yield() }
    await model.select(accountID: "fixture-b", kind: .vps)
    let other = model.target(for: target.name)!
    suspendedRead?.resume()
    await confirmation.value
    expect(writes.count == 3 && model.snapshot.value == nil && model.snapshotNotice == nil, "late preflight cannot write across account switch")
    await model.open(other)
    holdRead = true
    let load = Task { await model.loadSnapshots(other) }
    while holdRead { await Task.yield() }
    model.connect(client, token: nil)
    suspendedRead?.resume()
    await load.value
    expect(model.snapshot.value == nil && model.automatedBackup.value == nil, "late detail response is discarded across reconnect")
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    writeStatus = 429
    let throttled = model.prepareSnapshot(.create(""), for: target)!
    let beforeThrottle = reads
    await model.confirmSnapshot(throttled)
    await model.confirmSnapshot(throttled)
    expect(writes.count == 4 && reads == beforeThrottle + 1 && model.snapshot.value == nil &&
           model.snapshotNotice == .uncertain(.rateLimited), "rate limit requires manual readback, never a write replay")
    model.connect(client, token: "new-fixture-session")
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil && writes.count == 4, "ambiguous create survives reconnect and empty readback without replay")
    await model.select(accountID: "fixture-b", kind: .vps)
    let sameNameOtherAccount = model.target(for: target.name)!
    await model.open(sameNameOtherAccount)
    await model.loadSnapshots(sameNameOtherAccount)
    expect(model.prepareSnapshot(.create(""), for: sameNameOtherAccount) != nil, "same VPS name in another account has its own approval gate")
    let anotherPanel = PanelAPI(address: URL(string: "https://another.example.test")!, transport: transport)
    model.connect(anotherPanel, token: nil)
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    record = "null"
    await model.open(target)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) != nil, "independent panel origin does not inherit unresolved receipt")
    expectedDescription = "reviewed new description"
    writeStatus = 500
    let uncertain = model.prepareSnapshot(.create("reviewed new description"), for: target)!
    await model.confirmSnapshot(uncertain)
    record = snapshot(12, "someone else's snapshot")
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.rename(""), for: target) == nil, "unrelated snapshot does not reconcile ambiguous create")
    record = snapshot(13, "reviewed new description")
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.rename(""), for: target) != nil && writes.count == 5, "positive observed create result clears receipt without retrying")
    let original = try Data(contentsOf: file)
    let damaged = Data(#"{"version":1,"records":{},"records":{}}"#.utf8)
    try damaged.write(to: file, options: .atomic)
    storage = SnapshotFixtureReceiptStorage(file: file)
    model = ServiceManagementModel(receiptStorage: storage) { _ in fatalError("unexpected expiry") }
    model.connect(client, token: nil)
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    record = "null"
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil, "malformed journal blocks new approvals")
    let afterMalformed = try Data(contentsOf: file)
    expect(afterMalformed == damaged, "malformed journal is not silently overwritten")
    try original.write(to: file, options: .atomic)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil && writes.count == 5,
           "restoring readable storage recovers the unresolved receipt without replay")

    model.connect(anotherPanel, token: "fixture-sensitive-token")
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    writeStatus = 200
    createReceiptID = "9007199254740993.1"
    expectedDescription = "fixture-sensitive-description"
    await model.confirmSnapshot(model.prepareSnapshot(.create(expectedDescription!), for: target)!)
    expect(model.snapshotReceiptNotice(for: target) == .uncertain(.invalidResponse) &&
           model.prepareSnapshot(.create(""), for: target) == nil, "fractional create receipt cannot establish a tracking task")
    let journal = try ReceiptFixtureEnvelope.payload(at: file)
    expect(!journal.contains("fixture-sensitive-token") && !journal.contains("fixture-sensitive-description"),
           "receipt bytes contain neither token nor raw reviewed description")
    let saved = try Data(contentsOf: file)
    try FileManager.default.removeItem(at: file)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil,
           "loss of a previously opened journal must not look like a first launch")
    model = ServiceManagementModel(receiptStorage: LocalServiceReceiptStorage(file: file)) { _ in
        fatalError("unexpected expiry")
    }
    model.connect(anotherPanel, token: nil)
    await model.loadAccounts()
    await model.select(accountID: "fixture-a", kind: .vps)
    await model.open(target)
    await model.loadSnapshots(target)
    expect(model.prepareSnapshot(.create(""), for: target) == nil && writes.count == 6,
           "surviving marker blocks a new approval after restart with a deleted ledger")
    try saved.write(to: file, options: .atomic)
    print("VPS snapshot management fixtures passed")
}
