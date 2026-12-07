import Foundation

@MainActor
func testSupportReply() async {
    let origin = URL(string: "https://reply.example.test/console")!
    var log: [String] = []
    var sent: [[String: String]] = []
    var state = "open"
    var ticketID = "42"
    var messages = #"[{"messageId":1,"body":" \u0085Hello\nworld \n"}]"#
    var receipt = #"{"replyVersion":1,"accountId":"acct-a","ticketId":"42","status":"submitted"}"#
    var legacyMessages = "[]"
    var postHTTP = 200
    var detailHTTP = 200
    var detailJSON: String?
    var holdMethod: String?
    var held: CheckedContinuation<Void, Never>?
    var expires: [PanelError] = []
    let api = PanelAPI(address: origin) { request in
        let url = request.url!
        let method = request.httpMethod!
        expect(url.host == origin.host && request.value(forHTTPHeaderField: "X-Auth-Token") == "reply-test-session", "support auth and origin")
        log.append("\(method) \(url.path)")
        let http: Int
        let json: String
        switch url.path {
        case "/api/accounts":
            http = 200; json = #"{"accounts":[{"id":"acct-a","name":"A","zone":"EU"},{"id":"acct-b","name":"B","zone":"US"}]}"#
        case "/api/ovh/support/tickets":
            expect(method == "GET", "no collection write")
            let account = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "account" })?.value ?? ""
            http = 200; json = #"{"accountId":"\#(account)","items":[{"ticketId":42,"ticketNumber":700}],"page":0,"hasMore":false,"failedCount":0}"#
        case "/api/ovh/support/tickets/42":
            expect(method == "GET", "never POST to legacy detail")
            let account = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems![0].value!
            // Even a legacy body spoofing v1 fields must remain browse-only.
            http = 200; json = #"{"replyVersion":1,"accountId":"\#(account)","accountName":"Synthetic","ticketId":"42","ticket":{"ticketId":42,"state":"open"},"messages":\#(legacyMessages)}"#
        case "/api/ovh/support/tickets/42/reply/v1":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            expect(query.count == 1 && query.first?.name == "account" && ["acct-a", "acct-b"].contains(query.first?.value), "explicit detail and reply account")
            expect(request.timeoutInterval == 50, "budget for serial upstream calls")
            if method == "POST" {
                expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json", "reply JSON")
                sent.append(try JSONDecoder().decode([String: String].self, from: request.httpBody!))
                http = postHTTP; json = receipt
            } else {
                expect(method == "GET" && request.httpBody == nil, "only read-only reconciliation")
                http = detailHTTP
                json = detailJSON ?? (http == 401 ? #"{"code":"INVALID_SESSION"}"# : #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"\#(query[0].value!)","ticket":{"ticketId":\#(ticketID),"ticketNumber":700,"state":"\#(state)"},"messages":\#(messages)}"#)
            }
            if holdMethod == method { holdMethod = nil; await withCheckedContinuation { held = $0 } }
        default: fatalError("unexpected support path: \(url.path)")
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: http, httpVersion: nil, headerFields: nil)!)
    }
    let model = SupportModel { expires.append($0) }
    model.connect(api, token: "reply-test-session")
    model.editReply("no ticket")
    expect(model.reviewReply() == nil, "no approval without explicit scope and detail")
    await model.loadAccounts()
    await model.select(accountID: "acct-a")
    detailHTTP = 404; detailJSON = "404 page not found"
    await model.open(42)
    model.editReply("unsupported")
    expect(model.detail.value?.ticket.id == 42 && model.reviewReply() == nil && sent.isEmpty,
           "initial old-server detail remains browsable but even a v1-looking legacy body cannot enable reply")
    detailHTTP = 200; detailJSON = nil
    await model.refreshDetail(model.detailVisit!)
    model.editReply(" \t\n")
    expect(model.reviewReply() == nil, "blank reply rejected")
    model.editReply(" \u{0085}Hello\nworld \n")
    let cancelled = model.reviewReply()!
    expect(cancelled.body == " \u{0085}Hello\nworld \n" && cancelled.accountID == "acct-a" && cancelled.ticketID == 42, "review freezes exact unmodified text and internal ID")
    model.cancelReply(cancelled)
    let before = log
    await model.submitReply(cancelled)
    expect(log == before && sent.isEmpty, "cancelled review sends nothing")
    let edited = model.reviewReply()!
    model.editReply("another body")
    await model.submitReply(edited)
    expect(log == before, "editing invalidates approval")
    model.editReply(" \u{0085}Hello\nworld \n")
    let approved = model.reviewReply()!
    await model.submitReply(approved)
    await model.submitReply(approved)
    expect(Array(log.dropFirst(before.count)) == ["GET /api/ovh/support/tickets/42/reply/v1", "POST /api/ovh/support/tickets/42/reply/v1", "GET /api/ovh/support/tickets/42/reply/v1"], "single POST between scoped preflight and reconciliation")
    expect(sent.count == 1 && sent[0].keys.sorted() == ["body"] && sent[0]["body"]?.utf8.elementsEqual(" \u{0085}Hello\nworld \n".utf8) == true, "only approved payload is dispatched")
    expect(model.replyOutcome == .submitted(observed: false) && model.replyDraft.isEmpty, "receipt is not observation; preexisting identical message is not evidence")
    messages = #"[{"messageId":2,"from":"customer","body":" \u0085Hello\nworld \n","b\u006fdy":"Hello\nworld"}]"#
    await model.refreshDetail(model.detailVisit!)
    expect(model.replyOutcome == .submitted(observed: false) && sent.count == 1, "strict acknowledgment survives an ambiguous read without implying observation")
    messages = #"[{"messageId":1,"body":" \u0085Hello\nworld \n"},{"messageId":2,"from":"customer","body":" \u0085Hello\nworld \n"}]"#
    await model.refreshDetail(model.detailVisit!)
    expect(model.replyOutcome == .submitted(observed: true) && sent.count == 1, "independent refresh can observe a new matching message without sending")
    model.finishReply()
    print("Support reply confirmation, transport and reconciliation fixtures passed")

    model.editReply("draft to retain")
    postHTTP = 502; receipt = #"{"code":"SUPPORT_SUBMISSION_UNCONFIRMED","error":"discard upstream diagnostics"}"#
    let ambiguous = model.reviewReply()!
    await model.submitReply(ambiguous)
    expect(model.replyOutcome == .unconfirmed(observed: false) && model.replyDraft == "draft to retain", "ambiguous outcome preserves draft")
    model.closeDetail()
    await model.open(42)
    expect(model.reviewReply() == nil && model.replyDraft == "draft to retain", "a new approval after reopening cannot resend an unresolved reply")
    for candidate in [
        #"{"messageId":3,"from":"support","body":"draft to retain"}"#,
        #"{"messageId":3,"body":"draft to retain"}"#,
        #"{"messageId":3,"from":"Customer","body":"draft to retain"}"#,
        #"{"messageId":3,"from":"customer","body":"draft to retain\n"}"#,
        #"{"messageId":2,"from":"customer","body":"draft to retain"}"#,
        #"{"messageId":3.5,"from":"customer","body":"draft to retain"}"#,
        #"{"messageId":3.000000000000000000001,"from":"customer","body":"draft to retain"}"#,
        #"{"messageId":3e0,"from":"customer","body":"draft to retain"}"#
    ] {
        messages = #"[{"messageId":1,"body":" \u0085Hello\nworld \n"},{"messageId":2,"body":" \u0085Hello\nworld \n"},\#(candidate)]"#
        await model.refreshDetail(model.detailVisit!)
        expect(model.replyOutcome == .unconfirmed(observed: false) && !model.canFinishReply, "nonqualifying message cannot unlock ambiguous reply: \(candidate)")
        model.finishReply()
        expect(model.reviewReply() == nil && model.replyDraft == "draft to retain" && sent.count == 2, "nonqualifying message leaves draft and send gate intact")
    }
    let matching = #"[{"messageId":3,"from":"customer","body":"draft to retain"}]"#
    legacyMessages = matching; messages = matching
    for (status, raw) in [
        (404, "404 page not found"),
        (200, #"{"replyVersion":2,"accountId":"acct-a","accountName":"Synthetic","ticketId":"42","ticket":{"ticketId":42,"state":"open"},"messages":\#(matching)}"#),
        (200, #"{"replyVersion":1,"accountId":"acct-b","accountName":"Synthetic","ticketId":"42","ticket":{"ticketId":42,"state":"open"},"messages":\#(matching)}"#),
        (200, #"{"replyVersion":1,"accountId":"acct-a","accountName":"Synthetic","ticketId":"43","ticket":{"ticketId":42,"state":"open"},"messages":\#(matching)}"#)
    ] {
        detailHTTP = status; detailJSON = raw
        await model.refreshDetail(model.detailVisit!)
        expect(model.detail.value?.messages.first?.body == "draft to retain" && model.replyOutcome == .unconfirmed(observed: false) && !model.canFinishReply && sent.count == 2,
               "matching body from legacy or unscoped evidence cannot reconcile an unresolved send")
    }
    detailHTTP = 200; detailJSON = nil; legacyMessages = "[]"
    var acceptedDuplicates: [String] = []
    for candidate in [
        #"{"messageId":3,"messageId":3,"from":"customer","body":"draft to retain"}"#,
        #"{"messageId":3,"from":"customer","fr\u006fm":"customer","body":"draft to retain"}"#,
        #"{"messageId":3,"from":"customer","body":"draft to retain","b\u006fdy":"draft to retain"}"#,
        #"{"messageId":3,"from":"customer","body":"draft to retain","extra":[{"key":1,"k\u0065y":2}]}"#
    ] {
        messages = "[\(candidate)]"
        await model.refreshDetail(model.detailVisit!)
        if model.canEditReply || model.replyOutcome != .unconfirmed(observed: false) || model.canFinishReply {
            acceptedDuplicates.append(candidate)
        } else {
            model.finishReply()
            expect(model.reviewReply() == nil && model.replyDraft == "draft to retain" && sent.count == 2,
                   "ambiguous readback leaves draft and send gate intact")
        }
    }
    for candidate in [
        #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","account\u0049d":"acct-a","ticket":{"ticketId":42,"state":"open"},"messages":[{"messageId":3,"from":"customer","body":"draft to retain"}]}"#,
        #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","ticket":{"ticketId":42,"state":"open"},"messages":[{"messageId":3,"from":"customer","body":"draft to retain"}],"messages":[{"messageId":3,"from":"customer","body":"draft to retain"}]}"#,
        #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","ticket":{"ticketId":42,"state":"open"},"messages":[{"messageId":3,"from":"customer","body":"draft to retain",}]}"#
    ] {
        detailJSON = candidate
        await model.refreshDetail(model.detailVisit!)
        if model.canEditReply || model.replyOutcome != .unconfirmed(observed: false) || model.canFinishReply {
            acceptedDuplicates.append(candidate)
        }
    }
    detailJSON = nil
    expect(acceptedDuplicates.isEmpty, "duplicate readback cannot unlock ambiguous reply: \(acceptedDuplicates)")
    messages = #"[{"messageId":1,"body":" \u0085Hello\nworld \n"},{"messageId":2,"body":" \u0085Hello\nworld \n"},{"messageId":3,"from":"customer","body":"draft to retain"}]"#
    await model.refreshDetail(model.detailVisit!)
    expect(model.replyOutcome == .unconfirmed(observed: true) && model.replyDraft == "draft to retain" && sent.count == 2, "observation is distinct from acknowledgment and doesn't discard ambiguous draft")
    model.finishReply()

    model.editReply("state changed")
    let closed = model.reviewReply()!
    state = "closed"
    await model.submitReply(closed)
    expect(model.reviewReply() == nil && model.replyDraft == "state changed" && sent.count == 2, "closed preflight blocks POST")
    state = "open"; ticketID = "42.00000000000000000001"
    await model.refreshDetail(model.detailVisit!)
    expect(model.detail.value != nil && model.reviewReply() == nil, "fraction rounded to selected ID must not authorize a write")
    ticketID = "42"
    await model.refreshDetail(model.detailVisit!)
    for candidate in [
        #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","ticket":{"ticketId":42,"state":"open","st\u0061te":"open"},"messages":[]}"#,
        #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","ticket":{"ticketId":42,"state":"open"},"messages":[{"messageId":1,"message\u0049d":2}]}"#
    ] {
        let preflightReview = model.reviewReply()!
        detailJSON = candidate
        await model.submitReply(preflightReview)
        expect(sent.count == 2 && !model.canEditReply && model.replyOutcome == nil && model.replyDraft == "state changed",
               "ambiguous preflight blocks dispatch without consuming the draft")
        detailJSON = nil
        await model.refreshDetail(model.detailVisit!)
    }
    // Mutate one field at a time on a valid v1 envelope. A legacy GET may
    // display the thread but cannot replace a versioned preflight or readback.
    let good = #"{"replyVersion":1,"accountId":"acct-a","accountName":"Synthetic","ticketId":"42","ticket":{"ticketId":42,"state":"open"},"messages":[{"messageId":9,"from":"customer","body":"state changed"}]}"#
    let badCapabilities: [(Int, String)] = [
        (404, "404 page not found"), (405, "{}"), (302, good), (202, good),
        (200, good + " {}"),
        (200, good.replacingOccurrences(of: #""accountName":"Synthetic""#, with: #""accountName":false"#)),
        (200, good.replacingOccurrences(of: #""replyVersion":1,"#, with: "")),
        (200, good.replacingOccurrences(of: #""replyVersion":1"#, with: #""replyVersion":1,"replyVersi\u006fn":1"#)),
        (200, good.replacingOccurrences(of: #""replyVersion":1"#, with: #""replyVersion":1,"ReplyVersion":2"#)),
        (200, good.replacingOccurrences(of: #""accountId":"acct-a""#, with: #""accountId":"acct-b""#)),
        (200, good.replacingOccurrences(of: #""ticketId":"42""#, with: #""ticketId":"700""#)),
        (200, good.replacingOccurrences(of: #""ticketId":"42""#, with: #""ticketId":42"#)),
        (200, good.replacingOccurrences(of: #""ticketId":42,"#, with: #""ticketId":43,"#)),
        (200, good.replacingOccurrences(of: #""ticketId":42,"#, with: #""ticketId":4.2e1,"#))
    ] + ["2", "false", "null", "1.0", "1e0", "1.000000000000000000001", #""1""#].map {
        (200, good.replacingOccurrences(of: #""replyVersion":1"#, with: #""replyVersion":\#($0)"#))
    }
    for (status, raw) in badCapabilities {
        let approval = model.reviewReply()!
        detailHTTP = status; detailJSON = raw
        await model.submitReply(approval)
        expect(sent.count == 2 && model.detail.value != nil && model.replyOutcome == nil && !model.canEditReply && model.replyDraft == "state changed",
               "invalid preflight leaves browsing and draft; never falls back to a write (\(status) \(raw))")
        await model.submitReply(approval)
        expect(sent.count == 2 && model.reviewReply() == nil, "invalid capability cannot be reused for approval")
        detailHTTP = 200; detailJSON = nil
        await model.refreshDetail(model.detailVisit!)
    }
    let staleVisit = model.detailVisit!
    let queued = model.reviewReply()!
    model.closeDetail()
    await model.open(42)
    let noDispatch = log
    await model.refreshDetail(staleVisit)
    await model.submitReply(queued)
    expect(log == noDispatch, "queued refresh and confirmation reject stale same-ticket visits before transport")

    model.editReply("interrupted preflight")
    let interrupted = model.reviewReply()!
    holdMethod = "GET"
    let preflight = Task { await model.submitReply(interrupted) }
    while held == nil { await Task.yield() }
    await model.select(accountID: "acct-b")
    await model.open(42)
    held?.resume(); held = nil; await preflight.value
    expect(sent.count == 2 && model.detail.value?.accountId == "acct-b" && model.replyDraft.isEmpty, "switch during preflight prevents dispatch and stale delivery")

    model.editReply("stale auth result")
    let old = model.reviewReply()!
    holdMethod = "POST"; postHTTP = 401; receipt = #"{"code":"INVALID_SESSION"}"#
    let posting = Task { await model.submitReply(old) }
    while held == nil { await Task.yield() }
    await model.submitReply(old)
    expect(sent.count == 3, "duplicate confirmation while POST hangs cannot dispatch")
    model.connect(api, token: "reply-test-session")
    await model.loadAccounts(); await model.select(accountID: "acct-b"); await model.open(42)
    let afterReconnect = log
    held?.resume(); held = nil; await posting.value
    expect(log == afterReconnect && expires.isEmpty && model.replyOutcome == .unconfirmed(observed: false) && model.replyDraft == "stale auth result", "old session result cannot expire new session, reconcile from stale task, or lose unresolved draft")
    detailHTTP = 401
    await model.refreshDetail(model.detailVisit!)
    expect(expires == [.invalidSession] && model.replyDraft == "stale auth result" && sent.count == 3, "current read expiry propagates without retry or clearing draft")
    print("Support reply ambiguity, open-state and lifecycle fixtures passed")
    await testLateSupportReplyRejection()
}

@MainActor
private func testLateSupportReplyRejection() async {
    let conflict = #"{"success":false,"code":"SUPPORT_STATE_CONFLICT","error":"ticket no longer open"}"#
    for (status, raw, releases) in [
        (409, conflict, true),
        (400, conflict, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT"}"#, false),
        (409, #"{"success":false,"code":"SUPPORT_STATE_CONFLICT","c\u006fde":"SUPPORT_STATE_CONFLICT","error":"synthetic"}"#, false),
        (409, #"{"success":false,"code":"SUPPORT_SUBMISSION_UNCONFIRMED","error":"synthetic"}"#, false),
        (401, #"{"code":"INVALID_SESSION"}"#, false),
        (0, "", false)
    ] {
        let address = URL(string: "https://late-reply.example.test/console")!
        let path = "/api/ovh/support/tickets/42/reply/v1"
        var requests: [String] = []
        var held: CheckedContinuation<Void, Never>?
        var expirations: [PanelError] = []
        let api = PanelAPI(address: address) { request in
            let url = request.url!
            let session = request.value(forHTTPHeaderField: "X-Auth-Token")!
            requests.append("\(session) \(request.httpMethod!) \(url.path)")
            let account = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
            let result: (Int, String)
            switch (request.httpMethod, url.path) {
            case ("GET", "/api/accounts"):
                result = (200, #"{"accounts":[{"id":"acct-a","name":"A","zone":"EU"},{"id":"acct-b","name":"B","zone":"US"}]}"#)
            case ("GET", "/api/ovh/support/tickets"):
                result = (200, #"{"accountId":"\#(account)","items":[{"ticketId":42}],"page":0,"hasMore":false,"failedCount":0}"#)
            case ("GET", path):
                expect(url.query == "account=\(account)" && ["acct-a", "acct-b"].contains(account), "detail stays scoped after reconnect")
                result = (200, #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"\#(account)","ticket":{"ticketId":42,"state":"open","subject":"\#(session)"},"messages":[]}"#)
            case ("POST", path):
                if releases && session == "new-fixture" && url.query == "account=acct-b" {
                    throw URLError(.timedOut)
                }
                expect(session == "old-fixture" && url.query == "account=acct-a", "only the old approval may dispatch to acct-a")
                await withCheckedContinuation { held = $0 }
                if status == 0 { throw URLError(.timedOut) }
                result = (status, raw)
            default: fatalError("unexpected request in late reply fixture: \(url.path)")
            }
            return (Data(result.1.utf8), HTTPURLResponse(url: url, statusCode: result.0, httpVersion: nil, headerFields: nil)!)
        }
        let model = SupportModel { expirations.append($0) }
        model.connect(api, token: "old-fixture")
        await model.loadAccounts(); await model.select(accountID: "acct-a"); await model.open(42)
        model.editReply("old approved body")
        let old = model.reviewReply()!
        let posting = Task { await model.submitReply(old) }
        while held == nil { await Task.yield() }

        model.connect(api, token: "new-fixture")
        await model.loadAccounts()
        if releases {
            // The same ticket ID on another account already has its own unresolved send.
            await model.select(accountID: "acct-b"); await model.open(42)
            model.editReply("unrelated pending body")
            await model.submitReply(model.reviewReply()!)
            expect(model.replyOutcome == .unconfirmed(observed: false), "unrelated attempt is reserved")
        }
        await model.select(accountID: "acct-a"); await model.open(42)
        let visit = model.detailVisit!
        expect(model.replyOutcome == .unconfirmed(observed: false) && model.reviewReply() == nil,
               "the in-flight reservation survives a same-origin reconnect")
        let before = requests
        held?.resume(); held = nil
        await posting.value
        await model.submitReply(old)

        expect(requests == before && requests.filter { $0.contains(" POST ") }.count == (releases ? 2 : 1),
               "late response and consumed approval send no reconciliation, replay or legacy POST")
        expect(model.detailVisit == visit && model.detail.value?.ticket.subject == "new-fixture" && !model.loadingDetail &&
               !model.sendingReply && model.replyError == nil && model.replyReview == nil && expirations.isEmpty,
               "late response must not change replacement visit UI or expire new auth")
        if releases {
            expect(model.replyOutcome == nil && model.canEditReply && model.replyDraft.isEmpty,
                   "late exact v1 rejection must release the matching attempt without copying its draft to the new visit")
            model.editReply("newly reviewed body")
            expect(model.reviewReply()?.body == "newly reviewed body" && requests == before,
                   "a new review is possible but does not write")
            await model.select(accountID: "acct-b"); await model.open(42)
            expect(model.replyOutcome == .unconfirmed(observed: false) && model.replyDraft == "unrelated pending body" &&
                   model.reviewReply() == nil, "late rejection must not release another account's attempt for the same ticket ID")
        } else {
            expect(model.replyOutcome == .unconfirmed(observed: false) && model.replyDraft == "old approved body" &&
                   !model.canFinishReply && model.reviewReply() == nil, "late ambiguous result must keep the draft and gate (HTTP \(status))")
        }
    }
    print("Support reply late rejection across reconnect fixtures passed")
}

@MainActor
func testSupportReplyReceipts() async {
    let path = "/api/ovh/support/tickets/42/reply/v1"
    var failures: [String] = []
    for (status, receipt, knownConflict, expectsExpiry) in [
        // The v1 handler's pre-write state rejection (not an upstream 409).
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":"工单状态已变化或不允许此操作,请刷新后重试","success":false}"#, true, false),
        (409, #"{"error":"details with \"code\": and }","c\u006fde":"SUPPORT_STATE_CONFLICT","success":false}"#, true, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT"}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":"synthetic","success":true}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":"synthetic","success":false,"status":"submitted"}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":"synthetic","success":0}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":"synthetic","success":null}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":null,"success":false}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","error":"","success":false}"#, false, false),
        (400, #"{"code":"SUPPORT_STATE_CONFLICT","error":"synthetic","success":false}"#, false, false),
        (409, #"{"code":"SUPPORT_REQUEST_FAILED","error":"synthetic","params":{"detail":"synthetic"},"success":false}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","code":"SUPPORT_STATE_CONFLICT"}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","code":"OTHER_CONFLICT"}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","c\u006fde":"OTHER_CONFLICT"}"#, false, false),
        (409, #"{"code":"OTHER_CONFLICT","c\u006fde":"SUPPORT_STATE_CONFLICT"}"#, false, false),
        (401, #"{"code":"INVALID_SESSION","c\u006fde":"SUPPORT_REQUEST_FAILED"}"#, false, false),
        (401, #"{"code":"INVALID_SESSION"}"#, false, true),
        (200, #"{"status":"submitted","status":"submitted"}"#, false, false),
        (200, #"{"status":"submitted","status":"ok"}"#, false, false),
        (200, #"{"status":"submitted","st\u0061tus":"ok"}"#, false, false),
        (200, #"{"status":"ok","st\u0061tus":"submitted"}"#, false, false),
        (409, #"{"code":"OTHER_CONFLICT"}"#, false, false),
        (409, #"{"code":"SUPPORT_STATE_CONFLICT","params":[{"key":0,"k\u0065y":1}]}"#, false, false),
        (200, #"{"status":"submitted",}"#, false, false),
        (200, #"{"status":"submitted","success":false}"#, false, false),
        (200, #"{"status":"ok"}"#, false, false),
        (200, #"{"status":"submitted"}"#, false, false), // legacy acknowledgment
        (200, #"{"replyVersion":1,"accountId":"acct-b","ticketId":"42","status":"submitted"}"#, false, false),
        (200, #"{"replyVersion":1,"accountId":"acct-a","ticketId":"700","status":"submitted"}"#, false, false),
        (200, #"{"replyVersion":1,"accountId":"acct-a","ticketId":42,"status":"submitted"}"#, false, false),
        (200, #"{"replyVersion":1.0,"accountId":"acct-a","ticketId":"42","status":"submitted"}"#, false, false),
        (200, #"{"replyVersion":1,"replyVersi\u006fn":1,"accountId":"acct-a","ticketId":"42","status":"submitted"}"#, false, false),
        (200, #"{"replyVersion":1,"accountId":"acct-a","ticketId":"42","status":"submitted"} {}"#, false, false),
        (202, #"{"replyVersion":1,"accountId":"acct-a","ticketId":"42","status":"submitted"}"#, false, false),
        (404, "404 page not found", false, false),
        (403, #"{"success":false,"code":"SUPPORT_SUBMISSION_UNCONFIRMED","error":"fixture"}"#, false, false),
        (409, #"{"success":false,"code":"SUPPORT_SUBMISSION_UNCONFIRMED","error":"fixture"}"#, false, false),
        (401, #"{"success":false,"code":"SUPPORT_SUBMISSION_UNCONFIRMED","error":"fixture"}"#, false, false),
        (401, #"{"code":"SUPPORT_REQUEST_FAILED"}"#, false, false),
        (0, "", false, false)
    ] {
        var writes = 0
        var reads = 0
        var expires = false
        let api = PanelAPI(address: URL(string: "https://reply.example.test")!) { request in
            let url = request.url!
            let result: (Int, String)
            if request.httpMethod == "POST" {
                expect(url.path == path, "scoped write path")
                writes += 1
                if status == 0 { throw URLError(.timedOut) }
                result = (status, receipt)
            } else {
                switch url.path {
                case "/api/accounts": result = (200, #"{"accounts":[{"id":"acct-a","name":"A","zone":"EU"}]}"#)
                case path:
                    reads += 1
                    result = (200, #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","ticket":{"ticketId":42,"state":"open"},"messages":[]}"#)
                default: result = (200, #"{"accountId":"acct-a","items":[{"ticketId":42}],"page":0,"hasMore":false,"failedCount":0}"#)
                }
            }
            return (Data(result.1.utf8), HTTPURLResponse(url: url, statusCode: result.0, httpVersion: nil, headerFields: nil)!)
        }
        let model = SupportModel { _ in expires = true }
        model.connect(api, token: nil)
        await model.loadAccounts(); await model.select(accountID: "acct-a"); await model.open(42)
        model.editReply("some draft")
        let review = model.reviewReply()!
        await model.submitReply(review)
        let expectedOutcome: SupportReplyOutcome? = knownConflict ? nil : .unconfirmed(observed: false)
        if writes != 1 || reads != (expectsExpiry ? 2 : 3) || expires != expectsExpiry
            || model.replyDraft != "some draft" || (model.reviewReply() != nil) != knownConflict
            || model.replyOutcome != expectedOutcome {
            failures.append("HTTP \(status) \(receipt)")
        }
    }
    expect(failures.isEmpty, "ambiguous receipts must keep the draft and gate; only exact conflict/expiry may change flow: \(failures)")
    print("Support reply receipt and error classification fixtures passed")
    await testSupportReplyWithoutBaselineIDs()
    await testSupportReplyLargeID()
}

@MainActor
private func testSupportReplyWithoutBaselineIDs() async {
    for acknowledged in [true, false] {
        var payloads: [SupportReplyPayloadFixture] = []
        var messages = #"[{"from":"customer","body":"prior message with no ID"}]"#
        let api = PanelAPI(address: URL(string: "https://reply.example.test")!) { request in
            let url = request.url!
            let result: (Int, String)
            switch (request.httpMethod, url.path) {
            case ("GET", "/api/accounts"):
                result = (200, #"{"accounts":[{"id":"acct-a","name":"A","zone":"EU"}]}"#)
            case ("GET", "/api/ovh/support/tickets"):
                result = (200, #"{"accountId":"acct-a","items":[{"ticketId":42}],"page":0,"hasMore":false,"failedCount":0}"#)
            case ("GET", "/api/ovh/support/tickets/42/reply/v1"):
                result = (200, #"{"replyVersion":1,"ticketId":"42","accountName":"Synthetic","accountId":"acct-a","ticket":{"ticketId":"42","state":"open"},"messages":\#(messages)}"#)
            case ("POST", "/api/ovh/support/tickets/42/reply/v1"):
                payloads.append(try JSONDecoder().decode(SupportReplyPayloadFixture.self, from: request.httpBody!))
                result = acknowledged ? (200, #"{"replyVersion":1,"ticketId":"42","accountId":"acct-a","status":"submitted"}"#) : (502, #"{"code":"SUPPORT_SUBMISSION_UNCONFIRMED"}"#)
            default: fatalError("unexpected request in baseline fixture")
            }
            return (Data(result.1.utf8), HTTPURLResponse(url: url, statusCode: result.0, httpVersion: nil, headerFields: nil)!)
        }
        let model = SupportModel { _ in fatalError("unexpected session expiry in baseline fixture") }
        model.connect(api, token: nil)
        await model.loadAccounts(); await model.select(accountID: "acct-a"); await model.open(42)
        model.editReply("first reply")
        let first = model.reviewReply()!
        await model.submitReply(first)
        messages = #"[{"messageId":1,"from":"customer","body":"first reply"}]"#
        model.closeDetail()
        await model.open(42)
        expect(model.replyOutcome == (acknowledged ? .submitted(observed: false) : .unconfirmed(observed: false)), "without baseline IDs even a matching customer message cannot establish observation")
        expect(model.canFinishReply == acknowledged, "exact acknowledgment, not an unconfirmed send, can be finished without baseline IDs")
        model.finishReply()
        await model.submitReply(first)
        expect(payloads.map(\.body) == ["first reply"], "finishing, reopening and stale approval never replay the POST")
        if acknowledged {
            model.editReply("separately reviewed reply")
            guard let next = model.reviewReply() else { fatalError("acknowledgment without baseline must allow a separate review") }
            await model.submitReply(next)
            expect(payloads.map(\.body) == ["first reply", "separately reviewed reply"], "only the newly reviewed body can be submitted next")
        } else {
            expect(model.reviewReply() == nil && model.replyDraft == "first reply", "missing baseline leaves ambiguous draft and gate intact")
        }
    }
    print("Support reply missing-baseline fixtures passed")
}

private struct SupportReplyPayloadFixture: Decodable { let body: String }

// Matches the backend registrar's large-ID wire test: nested vendor numeric ID,
// canonical string envelope ID, different display number, and body-only POST.
@MainActor
private func testSupportReplyLargeID() async {
    let id: Int64 = 9007199254740993
    let path = "/api/ovh/support/tickets/\(id)/reply/v1"
    let address = URL(string: "https://big-id.example.test:8443/console")!
    var reads = 0
    var writes = 0
    var listID = "9007199254740993.0"
    let body = "  Exact e\u{301} / \\ 雪\r\ntext  "
    let api = PanelAPI(address: address) { request in
        let url = request.url!
        expect(url.port == 8443 && request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-session", "same authenticated origin")
        let raw: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/accounts"):
            raw = #"{"accounts":[{"id":"us","name":"US","zone":"US"}]}"#
        case ("GET", "/api/ovh/support/tickets"):
            raw = #"{"accountId":"us","accountName":"US","items":[{"ticketId":\#(listID),"ticketNumber":123}],"page":0,"hasMore":false,"failedCount":0}"#
        case ("GET", path):
            reads += 1
            expect(url.query == "account=us", "one explicit account on the versioned read")
            raw = #"{"replyVersion":1,"accountId":"us","accountName":"US","ticketId":"9007199254740993","ticket":{"ticketId":9007199254740993,"state":"open","ticketNumber":123},"messages":[{"messageId":9007199254740994}]}"#
        case ("POST", path):
            writes += 1
            expect(url.query == "account=us", "one explicit account on the versioned write")
            let payload = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
            expect(payload.keys.sorted() == ["body"] && payload["body"]?.utf8.elementsEqual(body.utf8) == true, "body bytes are preserved, including whitespace, decomposition and line endings")
            raw = #"{"replyVersion":1,"accountId":"us","ticketId":"9007199254740993","status":"submitted"}"#
        default: fatalError("unexpected support request in large ID fixture: \(url.path)")
        }
        return (Data(raw.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let model = SupportModel { _ in fatalError("unexpected auth failure") }
    model.connect(api, token: "fixture-session")
    await model.loadAccounts(); await model.select(accountID: "us")
    expect(model.beginDetail(id) == nil, "a noninteger-token list ID cannot select a reply target")
    listID = #""9007199254740993""#
    await model.reload(); await model.open(id)
    model.editReply(body)
    let review = model.reviewReply()!
    expect(review.ticketID == id && review.body.utf8.elementsEqual(body.utf8), "review binds internal ID and exact body")
    await model.submitReply(review)
    expect(reads == 3 && writes == 1 && model.replyOutcome == .submitted(observed: false), "exact large internal ID round-trips through v1, not the display number")
    print("Support reply large-ID and exact-body fixtures passed")
}
