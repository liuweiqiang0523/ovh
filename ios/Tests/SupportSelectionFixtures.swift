import Foundation

@MainActor
func testSupportSelection() async {
    var held: CheckedContinuation<Void, Never>?
    var hold = false
    var status = 200
    var accountLabel = "A"
    var listRequests = 0
    var expirations: [PanelError] = []
    let api = PanelAPI(address: URL(string: "https://support.example.test/console")!) { request in
        let url = request.url!
        expect(request.httpMethod == "GET" && request.httpBody == nil, "all support navigation is read-only")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems ?? []
        let account = query.first(where: { $0.name == "account" })?.value ?? ""
        let page = query.first(where: { $0.name == "page" })?.value ?? "0"
        if url.path == "/api/ovh/support/tickets" { listRequests += 1 }
        let code = status
        let json: String
        if url.path == "/api/accounts" {
            expect(request.timeoutInterval == 20, "account requests retain the default timeout")
            json = code == 401 ? #"{"code":"INVALID_SESSION"}"# : #"{"accounts":[{"id":"fixture-a","name":"\#(accountLabel)","zone":"EU"},{"id":"fixture-b","name":"B","zone":"US"}]}"#
        } else if code == 401 { json = #"{"code":"INVALID_SESSION"}"# }
        else if url.path.hasSuffix("/42") { json = "{\"accountId\":\"\(account)\",\"ticket\":{\"ticketId\":42},\"messages\":[]}" }
        else { json = "{\"accountId\":\"\(account)\",\"items\":[{\"ticketId\":42}],\"page\":\(page),\"hasMore\":false,\"failedCount\":0}" }
        if hold { hold = false; await withCheckedContinuation { held = $0 } }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let model = SupportModel { expirations.append($0) }
    model.connect(api, token: "fixture-token")
    await model.loadAccounts()
    expect(model.accountID == nil && model.list.value == nil, "never default an account")
    await model.select(accountID: "unknown")
    expect(model.accountID == nil, "only explicitly listed accounts")
    await model.select(accountID: "fixture-a")
    expect(model.list.value?.accountId == "fixture-a", "explicit selection loads its list")
    for oldStatus in [200, 401] {
        hold = true; status = oldStatus; accountLabel = "Old"
        let oldRefresh = Task { await model.loadAccounts() }
        while held == nil { await Task.yield() }
        status = 200; accountLabel = "New"
        await model.loadAccounts()
        held?.resume(); held = nil; await oldRefresh.value
        expect(model.accounts.value?.first?.name == "New" && model.accounts.error == nil && expirations.isEmpty,
               "superseded account refresh cannot replace newer accounts or expire auth (\(oldStatus))")
    }
    expect(listRequests == 1, "refreshing accounts alone does not reload tickets")
    for reopen in [false, true] {
        let beforeEntry = listRequests
        hold = true; status = 401
        let oldEntry = Task { await model.enter() }
        while held == nil { await Task.yield() }
        model.leave()
        status = 200
        if reopen { await model.enter() }
        held?.resume(); held = nil; await oldEntry.value
        expect(listRequests == beforeEntry + (reopen ? 1 : 0) && expirations.isEmpty,
               "dismissed entry cannot reload or expire auth, even after reopening the same account")
        if !reopen { expect(model.list.value == nil, "dismissed entry leaves no ticket snapshot") }
    }
    hold = true
    let oldPage = Task { await model.reload() }
    while held == nil { await Task.yield() }
    await model.apply(SupportFilter(page: 1, status: "closed", subject: "new"))
    held?.resume(); held = nil; await oldPage.value
    expect(model.list.value?.page == 1, "stale page and filter cannot replace current list")
    hold = true; status = 401
    let oldAccount = Task { await model.open(42) }
    while held == nil { await Task.yield() }
    status = 200
    await model.select(accountID: "fixture-b")
    await model.open(42)
    held?.resume(); held = nil; await oldAccount.value
    expect(expirations.isEmpty && model.detail.value?.accountId == "fixture-b", "stale account detail/auth result discarded")
    hold = true
    let oldDetail = Task { await model.open(42) }
    while held == nil { await Task.yield() }
    model.closeDetail()
    await model.open(42)
    held?.resume(); held = nil; await oldDetail.value
    expect(model.detail.value?.accountId == "fixture-b", "same detail reopen has independent generation")
    hold = true; status = 401
    let oldSession = Task { await model.reload() }
    while held == nil { await Task.yield() }
    model.disconnect(); model.connect(api, token: "new-token")
    held?.resume(); held = nil; await oldSession.value
    expect(expirations.isEmpty && model.accountID == nil && model.list.value == nil, "stale session cannot expire or repopulate")
    status = 200; await model.loadAccounts(); await model.select(accountID: "fixture-a")
    status = 502
    await model.apply(SupportFilter(page: 1, status: "closed", subject: "same filter"))
    expect(model.list.error == .http(502) && model.list.value == nil && model.previousPage == 0,
           "Previous stays available after a later page fails without retaining stale rows")
    status = 200
    if let previous = model.previousPage {
        var filter = model.filter; filter.page = previous
        await model.apply(filter)
    }
    expect(model.list.value?.page == 0 && model.previousPage == nil && model.filter.status == "closed" && model.filter.subject == "same filter",
           "Previous recovers within the same filter and stops at the first page")
    status = 502; await model.open(42)
    expect(model.detail.value == nil && model.detail.error == .http(502), "failed messages are not empty conversation")
    hold = true
    let closedPage = Task { await model.reload() }
    while held == nil { await Task.yield() }
    model.leave()
    held?.resume(); held = nil; await closedPage.value
    expect(model.list.value == nil && model.detail.value == nil, "leaving page invalidates pending deliveries")
    status = 401; await model.reload()
    expect(expirations == [.invalidSession], "current session expiry propagated")
    print("Support selection and stale-response fixtures passed")
}
