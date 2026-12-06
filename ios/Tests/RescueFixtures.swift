import Foundation

@MainActor
func testRescueWorkflow() async {
    let address = URL(string: "https://rescue.example.test:8443/console")!
    let target = ServiceTarget(accountID: "fixture-a", kind: .dedicated, name: "ns.fixture.test")
    var current = 10
    var mail = "old@example.test"
    var taskState = "todo"
    var taskID: String?
    var bootRebootState: String?
    var writes: [String] = []
    var reads: [String] = []
    var wrongReceiptBoot = false
    var enterReply: (status: Int, body: String, current: Int)?
    var enterTimeout = false
    var exitReply = (status: 200, body: #"{"success":true,"bootChanged":true,"bootId":11,"task":{"taskId":9223372036854775807}}"#, current: 11)
    var exitTaskID: String?
    var exitTimeout = false
    var taskOperation = "hardReboot"
    var diskDescription = "Disk B"
    var failedTasks = 0
    var slowRead: CheckedContinuation<Void, Never>?
    var holdStatus = false
    let client = PanelAPI(address: address) { req in
        let url = req.url!
        let path = url.path
        let route = path.split(separator: "/").last.map(String.init)!
        let method = req.httpMethod!
        expect(url.port == 8443 && path.hasPrefix("/api/"), "rescue uses the panel API origin")
        expect(req.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "rescue uses panel session auth")
        if path != "/api/accounts" {
            expect(url.query == "account=fixture-a" || (url.query == "account=fixture-b" && ["list", "aliases"].contains(route)), "explicit reviewed account")
        }
        if path.hasPrefix("/api/server-control/ns.fixture.test/") == false {
            expect(["accounts", "list", "aliases"].contains(route), "exact dedicated service path")
        }
        var status = 200
        let body: String
        if method == "GET" { reads.append(route) }
        switch (method, route) {
        case ("GET", "accounts"):
            body = #"{"accounts":[{"id":"fixture-a","name":"Fixture A","zone":"IE","isDefault":true},{"id":"fixture-b","name":"Fixture B","zone":"IE"}]}"#
        case ("GET", "list"): body = #"{"success":true,"servers":[{"serviceName":"ns.fixture.test"}]}"#
        case ("GET", "aliases"): body = "{}"
        case ("GET", "rescue"):
            if holdStatus { await withCheckedContinuation { slowRead = $0 } }
            body = #"{"success":true,"currentBoot":\#(current),"rescueConfigured":\#(current == 20),"inRescue":\#(current == 20),"rescueMail":"\#(mail)","boots":[{"bootId":20,"bootType":"rescue","kernel":"customer"},{"bootId":21,"bootType":"rescue"}]}"#
        case ("GET", "boot-state"):
            let reboot = bootRebootState.map { #", "reboot":{"status":"\#($0)"}"# } ?? ""
            body = #"{"success":true,"bootId":\#(current),"bootType":"\#(current == 20 ? "rescue" : "harddisk")","powerState":"poweron","effect":"pending"\#(reboot)}"#
        case ("GET", "boot"):
            body = #"{"success":true,"currentBootId":\#(current),"failed":1,"boots":[{"id":10,"bootType":"harddisk","description":"Disk A","isCurrent":\#(current == 10)},{"id":11,"bootType":"harddisk","description":"\#(diskDescription)","isCurrent":\#(current == 11)},{"id":20,"bootType":"rescue","isCurrent":\#(current == 20)},{"id":99,"bootType":"unknown","isCurrent":false,"error":"detail failed"}]}"#
        case ("GET", "boot-mode"):
            body = #"{"success":true,"currentBootId":\#(current),"failed":0,"bootModes":[{"id":10,"bootType":"harddisk","active":\#(current == 10)},{"id":20,"bootType":"rescue","active":\#(current == 20)}]}"#
        case ("GET", "tasks"):
            let item = taskID.map { #"{"taskId":\#($0),"function":"\#(taskOperation)","status":"\#(taskState)"}"# } ?? ""
            body = #"{"success":true,"tasks":[\#(item)],"failed":\#(failedTasks)}"#
        case ("GET", "monitoring"): body = #"{"success":true,"monitoring":true}"#
        case ("GET", _): body = #"{"success":false}"# // unrelated detail reads do not gate rescue
        case ("POST", "rescue"):
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as! NSDictionary
            expect(json == ["confirm": true, "expectedBoot": 10, "bootId": 20, "email": "admin@example.test"], "enter sends only the reviewed boot and explicit recipient")
            writes.append(route)
            reads.removeAll()
            if enterTimeout { throw URLError(.timedOut) }
            if let reply = enterReply {
                status = reply.status
                body = reply.body
                current = reply.current
                taskID = nil
                break
            }
            mail = "admin@example.test"
            current = 20
            taskID = "9007199254740993"
            body = #"{"success":true,"bootId":\#(wrongReceiptBoot ? 21 : 20),"task":{"taskId":9007199254740993,"function":"hardReboot","status":"todo"}}"#
        case ("POST", "v2"):
            expect(path == "/api/server-control/ns.fixture.test/rescue/exit/v2", "exit is v2 only")
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as! NSDictionary
            expect(json == ["confirm": true, "expectedBoot": 20, "bootId": 11], "exit sends only the current boot and the specifically reviewed second disk")
            writes.append(route)
            reads.removeAll()
            if exitTimeout { throw URLError(.timedOut) }
            status = exitReply.status
            body = exitReply.body
            current = exitReply.current
            taskID = exitTaskID
        case ("POST", "exit"):
            fatalError("legacy rescue exit must never be called")
        default: fatalError("unexpected rescue request \(method) \(path)")
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("receipts.json")
    var model = ServiceManagementModel(receiptStorage: LocalServiceReceiptStorage(file: file)) { _ in fatalError("fixture session should not expire") }
    model.connect(client, token: "fixture-session")
    await model.loadAccounts()
    await model.open(target)
    await model.loadRescue(target)
    let enter = ServiceRescueAction.enter(bootID: 20, email: "admin@example.test")
    expect(model.prepareRescue(.enter(bootID: 20, email: "x@incomplete"), for: target) == nil, "reject invalid recipient")
    expect(model.prepareRescue(.enter(bootID: 99, email: "admin@example.test"), for: target) == nil, "reject unlisted rescue boot")
    let cancelled = model.prepareRescue(enter, for: target)!
    model.cancelRescue(cancelled)
    await model.confirmRescue(cancelled)
    expect(writes.isEmpty, "cancel never dispatches")
    let stale = model.prepareRescue(enter, for: target)!
    current = 11
    await model.confirmRescue(stale)
    expect(writes.isEmpty, "re-read detects changed configured boot before dispatch")
    current = 10
    await model.loadRescue(target)
    failedTasks = 1
    await model.confirmRescue(model.prepareRescue(enter, for: target)!)
    expect(writes.isEmpty, "fresh incomplete task read blocks reboot")
    failedTasks = 0
    await model.loadRescue(target)
    let cancelledInFlight = model.prepareRescue(enter, for: target)!
    holdStatus = true
    let preflight = Task { await model.confirmRescue(cancelledInFlight) }
    while slowRead == nil { await Task.yield() }
    model.invalidateRescueReview() // The view invokes this when backgrounded or left.
    holdStatus = false
    slowRead?.resume()
    slowRead = nil
    await preflight.value
    expect(writes.isEmpty, "backgrounding during preflight never dispatches")
    await model.loadRescue(target)
    let crossAccount = model.prepareRescue(enter, for: target)!
    await model.select(accountID: "fixture-b", kind: .dedicated)
    await model.confirmRescue(crossAccount)
    expect(writes.isEmpty, "account switch invalidates exact rescue approval")
    await model.select(accountID: target.accountID, kind: .dedicated)
    await model.open(target)
    await model.loadRescue(target)
    let approved = model.prepareRescue(enter, for: target)!
    await model.confirmRescue(approved)
    await model.confirmRescue(approved)
    expect(writes == ["rescue"], "dispatch once; never chain a client reboot")
    expect(reads.contains("rescue") && reads.contains("boot-state") && reads.contains("tasks"), "read back each affected surface")
    expect(model.rescueReceipt(for: target)?.taskID == "9007199254740993", "preserve exact nested dedicated task ID")
    expect(model.prepareRescue(enter, for: target) == nil && model.prepare(.reboot) == nil, "pending rescue gates both another approval and standalone reboot")
    model = ServiceManagementModel(receiptStorage: LocalServiceReceiptStorage(file: file)) { _ in fatalError("fixture session should not expire") }
    model.connect(client, token: "fixture-session")
    await model.loadAccounts()
    await model.open(target)
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.taskID == "9007199254740993" &&
           model.prepareRescue(enter, for: target) == nil && model.prepare(.reboot) == nil,
           "recreated rescue model preserves the exact pending task and both write gates")
    taskState = "done"
    taskID = "123"
    await model.loadRescue(target)
    expect(model.prepareRescue(enter, for: target) == nil, "unrelated terminal task cannot unlock")
    taskID = "9007199254740993.1"
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.terminalState == nil, "a fractional readback cannot complete rescue entry")
    taskID = "9007199254740993"
    mail = "Admin@example.test"
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.terminalState == nil, "restored rescue receipt still requires exact recipient")
    let stored = try! ReceiptFixtureEnvelope.payload(at: file)
    expect(!stored.contains("admin@example.test") && !stored.contains("fixture-session") && !stored.contains("old@example.test"),
           "receipt bytes omit credentials and both rescue email addresses")
    mail = "admin@example.test"
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.terminalState == "done", "exact task and configured readback reconcile without claiming OS state")
    let exit = ServiceRescueAction.exit(bootID: 11)
    expect(model.rescueDestination(exit, for: target) == 11, "rescue exit must allow explicit selection of the reviewed second harddisk")
    expect(model.prepareRescue(.exit(bootID: 99), for: target) == nil &&
           model.prepareRescue(.exit(bootID: 20), for: target) == nil, "unreadable and rescue rows cannot be exit destinations")
    let changedSource = model.prepareRescue(exit, for: target)!
    current = 10
    await model.confirmRescue(changedSource)
    expect(writes == ["rescue"], "a changed current boot invalidates the exit review without dispatch")
    current = 20
    await model.loadRescue(target)
    let changedDisk = model.prepareRescue(exit, for: target)!
    diskDescription = "Changed Disk B"
    await model.confirmRescue(changedDisk)
    expect(writes == ["rescue"], "a changed selected disk invalidates approval without dispatch")
    let exitApproval = model.prepareRescue(exit, for: target)!
    taskState = "done"
    exitTaskID = "9223372036854775806"
    await model.confirmRescue(exitApproval)
    await model.confirmRescue(exitApproval)
    expect(writes == ["rescue", "v2"] && model.rescueReceipt(for: target)?.taskID == "9223372036854775807",
           "one v2 POST and exact signed 64-bit task ID")
    expect(model.rescueReceipt(for: target)?.terminalState == nil && model.prepare(.reboot) == nil,
           "matching configured disk and unrelated done task are not completion")
    taskID = "9223372036854775807"
    taskOperation = "other"
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.terminalState == nil, "same task ID with incorrect operation is not completion")
    taskOperation = "hardReboot"
    current = 10
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.terminalState == nil, "exact done task with the wrong configured disk is not completion")
    current = 11
    await model.loadRescue(target)
    expect(model.rescueReceipt(for: target)?.terminalState == "done", "exact done hardReboot with matching configured disk reconciles")

    current = 10
    mail = "old@example.test"
    taskID = nil
    await model.loadRescue(target)
    wrongReceiptBoot = true
    await model.confirmRescue(model.prepareRescue(enter, for: target)!)
    expect(model.rescueReceipt(for: target)?.error == .invalidResponse &&
           model.prepareRescue(enter, for: target) == nil, "mismatched enter receipt remains unresolved even with a recent task")
    model.connect(client, token: "fixture-session")
    await model.loadAccounts()
    await model.open(target)
    await model.loadRescue(target)
    expect(model.prepareRescue(enter, for: target) == nil, "same-origin reconnect preserves the unresolved write gate")
    holdStatus = true
    let slow = Task { await model.loadRescue(target) }
    while slowRead == nil { await Task.yield() }
    model.reset()
    slowRead?.resume()
    await slow.value
    expect(model.rescue.value == nil && !model.isLoadingRescue, "discard late reads after disconnect")
    func freshModel(boot: Int = 10) async -> ServiceManagementModel {
        current = boot
        mail = "old@example.test"
        taskID = nil
        writes.removeAll()
        holdStatus = false
        let fresh = ServiceManagementModel { _ in fatalError("unexpected expiry") }
        fresh.connect(client, token: "fixture-session")
        await fresh.loadAccounts()
        await fresh.open(target)
        await fresh.loadRescue(target)
        return fresh
    }

    var terminalFailures: [String] = []
    for failure in ["ovhError", "customerError"] {
        let fresh = await freshModel(boot: 20)
        exitReply = (200, #"{"success":true,"bootChanged":true,"bootId":11,"task":{"taskId":9223372036854775807}}"#, 11)
        exitTaskID = "9223372036854775806"
        taskState = failure
        let approval = fresh.prepareRescue(exit, for: target)!
        await fresh.confirmRescue(approval)
        expect(fresh.rescueReceipt(for: target)?.taskID == "9223372036854775807" &&
               fresh.rescueReceipt(for: target)?.terminalState == nil && fresh.prepare(.reboot) == nil,
               "an unrelated \(failure) task cannot clear the pending receipt")

        taskID = "9223372036854775807"
        bootRebootState = failure
        current = 20 // The failed reboot must reconcile even without the intended boot readback.
        await fresh.loadRescue(target)
        if fresh.rescueReceipt(for: target)?.terminalState != failure {
            terminalFailures.append("exact \(failure) task did not reconcile as failure")
        }
        await fresh.loadBootModes(target)
        if fresh.prepare(.reboot) == nil || fresh.prepare(.bootMode(10)) == nil ||
            fresh.prepareRescue(exit, for: target) == nil {
            terminalFailures.append("previous \(failure) task still blocks fresh reboot, boot mode, or rescue review")
        }
        expect(writes == ["v2"] && !fresh.canConfirmRescue(approval), "\(failure) never retries or reuses approval")
        bootRebootState = nil
    }
    expect(terminalFailures.isEmpty, terminalFailures.joined(separator: "; "))
    taskState = "done"

    for status in [409, 502] {
        enterReply = (status, #"{"success":false,"code":"RESCUE_BOOT_CHANGED","error":"raw server text"}"#, 11)
        let fresh = await freshModel()
        let approval = fresh.prepareRescue(enter, for: target)!
        await fresh.confirmRescue(approval)
        expect(reads == ["tasks", "boot-state", "rescue"] && fresh.rescue.value?.currentBoot == 11,
               "known prewrite rejection refreshes affected state")
        expect(fresh.rescueReceipt(for: target) == nil && fresh.rescuePreflightMessage != nil,
               "RESCUE_BOOT_CHANGED is a prewrite rejection, not an unresolved write")
        expect(!fresh.canConfirmRescue(approval), "known rejection consumes the previous confirmation")
        await fresh.confirmRescue(approval)
        expect(writes == ["rescue"], "known rejection never retries or replays")
        let newReview = fresh.prepareRescue(enter, for: target)
        expect(newReview?.id != approval.id && newReview?.status.currentBoot == 11,
               "known rejection allows only a new review of refreshed state")
    }

    let ambiguousReplies: [(Int, String, Int, PanelError?)] = [
        (500, #"{"success":false,"error":"boot changed but reboot was not confirmed"}"#, 20, .http(500)),
        (200, #"{"success":true,"bootId":20}"#, 20, nil),
        (409, #"{"success":false,"code":"RESCUE_BOOT_CHANGED_OTHER"}"#, 10, .http(409)),
        (500, #"{"success":false,"code":"RESCUE_BOOT_CHANGED"}"#, 10, .http(500)),
    ]
    for (status, body, boot, error) in ambiguousReplies {
        enterReply = (status, body, boot)
        let fresh = await freshModel()
        await fresh.confirmRescue(fresh.prepareRescue(enter, for: target)!)
        expect(writes == ["rescue"] && fresh.rescue.value?.currentBoot == Int64(boot),
               "partial or taskless outcome gets readback but no automatic retry")
        let receipt = fresh.rescueReceipt(for: target)
        expect(receipt?.responded == true && receipt?.error == error && receipt?.taskID == nil &&
               fresh.prepareRescue(enter, for: target) == nil && fresh.prepare(.reboot) == nil,
               "ambiguous outcome retains the gate even after boot readback with empty tasks")
    }
    enterReply = (200, #"{"success":true,"bootId":20,"task":{"taskId":9007199254740993.1}}"#, 20)
    let malformedEntry = await freshModel()
    await malformedEntry.confirmRescue(malformedEntry.prepareRescue(enter, for: target)!)
    expect(malformedEntry.rescueReceipt(for: target)?.taskID == nil && malformedEntry.prepare(.reboot) == nil,
           "a fractional rescue entry receipt cannot establish an exact task or unblock reboot")
    enterTimeout = true
    let timedOut = await freshModel()
    await timedOut.confirmRescue(timedOut.prepareRescue(enter, for: target)!)
    expect(writes == ["rescue"] && timedOut.rescueReceipt(for: target)?.error == .offline &&
           timedOut.prepareRescue(enter, for: target) == nil && timedOut.prepare(.reboot) == nil,
           "enter timeout retains the unresolved gate and never retries")
    exitReply = (200, #"{"success":true,"bootChanged":true,"bootId":11,"task":{"taskId":9007199254740993}}"#, 11)
    exitTaskID = "9007199254740993.1"
    let fractionalReadback = await freshModel(boot: 20)
    await fractionalReadback.confirmRescue(fractionalReadback.prepareRescue(exit, for: target)!)
    expect(fractionalReadback.rescueReceipt(for: target)?.taskID == "9007199254740993" &&
           fractionalReadback.rescueReceipt(for: target)?.terminalState == nil,
           "a fractional task-list ID cannot round onto the accepted task and complete it")

    exitTaskID = nil
    exitReply = (404, "404 page not found", 20)
    let legacy = await freshModel(boot: 20)
    await legacy.confirmRescue(legacy.prepareRescue(exit, for: target)!)
    expect(writes == ["v2"] && legacy.rescueReceipt(for: target)?.error == .rescueExitUnavailable &&
           legacy.rescueReceipt(for: target)?.terminalState == nil, "legacy 404 is visible, never falls back or claims completion")

    exitReply = (502, #"{"success":false,"code":"RESCUE_EXIT_REBOOT_UNTRACKABLE","bootChanged":true,"bootId":11}"#, 11)
    let untrackable = await freshModel(boot: 20)
    await untrackable.confirmRescue(untrackable.prepareRescue(exit, for: target)!)
    expect(writes == ["v2"] && untrackable.rescue.value?.currentBoot == 11 &&
           untrackable.rescueReceipt(for: target)?.error == .rescueExitUntrackable &&
           untrackable.rescueReceipt(for: target)?.taskID == nil &&
           untrackable.rescueReceipt(for: target)?.terminalState == nil && untrackable.prepare(.reboot) == nil,
           "untrackable reboot preserves disk write acknowledgement but never completes or retries")

    for invalidID in ["9007199254740993.1", "1e0", "0", "9223372036854775808", #""9223372036854775807""#] {
        exitReply = (200, #"{"success":true,"bootChanged":true,"bootId":11,"task":{"taskId":\#(invalidID)}}"#, 11)
        let malformed = await freshModel(boot: 20)
        await malformed.confirmRescue(malformed.prepareRescue(exit, for: target)!)
        expect(writes == ["v2"] && malformed.rescueReceipt(for: target)?.error == .invalidResponse &&
               malformed.rescueReceipt(for: target)?.taskID == nil && malformed.prepare(.reboot) == nil,
               "malformed task ID \(invalidID) is not trackable")
    }

    for (status, body, error) in [
        (502, #"{"success":false,"code":"RESCUE_EXIT_REBOOT_UNTRACKABLE","bootChanged":true,"bootId":10}"#, PanelError.invalidResponse),
        (200, #"{"success":true,"code":"RESCUE_EXIT_REBOOT_ALREADY_REQUESTED","bootChanged":true,"bootId":11}"#, .rescueExitAlreadyRequested),
        (502, #"{"success":false,"code":"RESCUE_EXIT_REBOOT_FAILED","bootChanged":true,"bootId":11}"#, .rescueExitRebootFailed),
        (502, #"{"success":false,"code":"RESCUE_EXIT_BOOT_WRITE_FAILED"}"#, .rescueExitBootWriteFailed),
        (409, #"{"success":false,"code":"UNRELATED_CONFLICT"}"#, .http(409))
    ] {
        exitReply = (status, body, 20)
        let uncertain = await freshModel(boot: 20)
        await uncertain.confirmRescue(uncertain.prepareRescue(exit, for: target)!)
        expect(writes == ["v2"] && uncertain.rescueReceipt(for: target)?.error == error &&
               uncertain.prepareRescue(exit, for: target) == nil, "only contracted, matching acknowledgements are trusted; unresolved outcomes cannot be replayed")
    }

    exitTimeout = true
    let exitTimedOut = await freshModel(boot: 20)
    await exitTimedOut.confirmRescue(exitTimedOut.prepareRescue(exit, for: target)!)
    expect(writes == ["v2"] && exitTimedOut.rescueReceipt(for: target)?.error == .offline &&
           exitTimedOut.prepareRescue(exit, for: target) == nil, "exit timeout remains unresolved and does not retry")
    exitTimeout = false

    exitReply = (409, #"{"success":false,"code":"RESCUE_EXIT_BOOT_CHANGED"}"#, 20)
    let changed = await freshModel(boot: 20)
    let oldApproval = changed.prepareRescue(exit, for: target)!
    await changed.confirmRescue(oldApproval)
    await changed.confirmRescue(oldApproval)
    expect(writes == ["v2"] && changed.rescueReceipt(for: target) == nil &&
           changed.prepareRescue(exit, for: target)?.id != oldApproval.id,
           "exact v2 prewrite rejection allows a new review, not a replay")
    print("Dedicated rescue workflow fixtures passed")
}
