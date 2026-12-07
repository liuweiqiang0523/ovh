import Foundation

@MainActor
func testRootLoginFixtures() async {
    let address = URL(string: "https://login.example.test/console")!
    var calls = 0
    let client = PanelAPI(address: address) { request in
        calls += 1
        return (Data(#"{"success":true,"authEnabled":true,"setupRequired":false}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let replacementClient = PanelAPI(address: URL(string: "https://replacement.example.test")!) { request in
        expect(request.url!.path == "/api/auth/status", "replacement dispatches only its own status query")
        let body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let model = DashboardModel()
    // A queued root task may be cancelled before SwiftUI first schedules it.
    let queued = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        await model.connect(client)
    }
    await queued.value
    expect(calls == 0 && model.access == .unconfigured, "cancelled root connection must not dispatch or replace auth")
    await model.connect(client)
    expect(calls == 1 && model.access == .loginRequired && !model.signedIn, "restored address restores no native token")
    let freshProcess = DashboardModel()
    expect(freshProcess.access == .unconfigured && !freshProcess.signedIn, "native credentials remain process-only")
    // Cancelling an already dispatched address check must not admit its result.
    var releaseStatus: CheckedContinuation<Void, Never>?
    let suspended = PanelAPI(address: address) { request in
        await withCheckedContinuation { releaseStatus = $0 }
        return (Data(#"{"success":true,"authEnabled":false,"setupRequired":false}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let pending = Task { await model.connect(suspended) }
    while releaseStatus == nil { await Task.yield() }
    pending.cancel()
    releaseStatus?.resume()
    await pending.value
    expect(model.access != .ready && !model.isConnecting, "cancelled status cannot admit business tabs or strand progress")
    // Rechecking a saved address does not require, collect, or submit credentials.
    var authPaths: [String] = []
    var loginEnabled = true
    let recheckClient = PanelAPI(address: address) { request in
        let path = request.url!.path
        if path.hasPrefix("/api/auth/") { authPaths.append(path) }
        let body: String
        switch path {
        case "/api/auth/status":
            expect(request.httpMethod == "GET" && request.httpBody == nil, "status check carries no credential body")
            body = "{\"success\":true,\"authEnabled\":\(loginEnabled),\"setupRequired\":false}"
        case "/api/monitor/status": body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
        case "/api/servers": body = #"{"servers":[]}"#
        case "/api/queue/timings": body = "{}"
        default: body = "[]"
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    await model.connect(recheckClient)
    let firstVisit = model.sessionID
    await model.recheckConnection(expectedSession: firstVisit)
    expect(model.access == .loginRequired && model.connectionError == nil, "recheck returns to login when auth stays enabled")
    expect(authPaths == ["/api/auth/status", "/api/auth/status"], "login-required recheck makes one status request and no login POST")
    await model.recheckConnection(expectedSession: firstVisit)
    expect(authPaths.count == 2, "queued recheck from an older visit cannot dispatch even on the same address")
    loginEnabled = false
    await model.recheckConnection(expectedSession: model.sessionID)
    expect(model.access == .ready && !model.signedIn && authPaths == Array(repeating: "/api/auth/status", count: 3), "same-address recheck admits no-password mode without a credential POST")
    await model.recheckConnection(expectedSession: model.sessionID)
    expect(authPaths.count == 3 && model.access == .ready, "recheck cannot reset a ready session")

    // Matrix through the real decoder: only explicit auth/setup responses expire admission.
    var authEnabled = true
    var setup = false
    var responseCode = 200
    var offline = false
    var malformed = false
    var badPassword = false
    let matrix = PanelAPI(address: address) { request in
        if offline { throw URLError(.notConnectedToInternet) }
        let path = request.url!.path
        var code = responseCode
        let body: String
        switch path {
        case "/api/auth/status":
            code = 200
            body = "{\"success\":true,\"authEnabled\":\(authEnabled),\"setupRequired\":\(setup)}"
        case "/api/auth/login":
            code = badPassword ? 403 : 200
            body = badPassword ? #"{"code":"AUTH_BAD_CREDENTIALS"}"# : #"{"success":true,"token":"fixture-root-session"}"#
        default:
            if code == 401 { body = #"{"code":"INVALID_SESSION"}"# }
            else if code == 409 { body = #"{"code":"SETUP_REQUIRED"}"# }
            else if malformed { body = "not-json" }
            else {
                switch path {
                case "/api/monitor/status": body = #"{"running":false,"check_interval":30,"subscriptions_count":0}"#
                case "/api/servers": body = #"{"servers":[]}"#
                case "/api/queue/timings": body = "{}"
                default: body = "[]"
                }
            }
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    await model.connect(matrix)
    badPassword = true
    await model.signIn(username: "fixture-user", password: "fixture-input")
    expect(model.access == .loginRequired && !model.signedIn && model.connectionError == .badCredentials, "wrong credentials stay on root login")
    badPassword = false
    await model.signIn(username: "fixture-user", password: "fixture-input")
    let verified = model.sessionID
    offline = true
    await model.refresh()
    expect(model.access == .ready && model.signedIn && model.sessionID == verified, "network outage must not expire verified session")
    offline = false
    malformed = true
    await model.refresh()
    expect(model.access == .ready && model.signedIn, "malformed read is not expiry")
    malformed = false
    responseCode = 429
    await model.refresh()
    expect(model.access == .ready && model.signedIn, "rate limiting is not expiry")
    responseCode = 401
    await model.refresh()
    expect(model.access == .loginRequired && !model.signedIn && model.sessionID != verified, "explicit session expiry returns to root")
    responseCode = 200
    setup = true
    await model.connect(matrix)
    expect(model.access == .setupRequired && !model.signedIn, "uninitialized panel remains outside tabs")
    setup = false
    authEnabled = false
    await model.connect(matrix)
    expect(model.access == .ready && !model.signedIn, "existing no-password mode admits tabs without a token")
    model.signOut()
    expect(model.access == .loginRequired && !model.signedIn, "retain existing local logout semantics")
    await model.connect(matrix)
    expect(model.access == .ready, "explicit recheck can re-admit no-password panel")
    responseCode = 409
    await model.refresh()
    expect(model.access == .setupRequired, "setup response removes business admission")

    // A late login success or error from address A cannot alter address B.
    for lateStatus in [200, 401, 403, 409] {
        var releaseLogin: CheckedContinuation<Void, Never>?
        let old = PanelAPI(address: address) { request in
            let body: String
            var status = 200
            if request.url!.path == "/api/auth/status" {
                body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
            } else {
                expect(request.url!.path == "/api/auth/login", "stale login performs no protected reads")
                await withCheckedContinuation { releaseLogin = $0 }
                status = lateStatus
                body = lateStatus == 200 ? #"{"success":true,"token":"old-fixture-session"}"# : #"{"code":"SETUP_REQUIRED"}"#
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        await model.connect(old)
        let login = Task { await model.signIn(username: "fixture-user", password: "fixture-input") }
        while releaseLogin == nil { await Task.yield() }
        model.disconnect()
        await model.connect(replacementClient)
        let replacement = model.sessionID
        releaseLogin?.resume()
        await login.value
        expect(model.sessionID == replacement && model.access == .loginRequired && !model.signedIn && model.connectionError == nil && !model.isConnecting, "late address login cannot affect replacement")
    }
    // A stale same-address recheck must not clear a replacement check's progress.
    var releaseRecheck: CheckedContinuation<Void, Never>?
    var releaseReplacement: CheckedContinuation<Void, Never>?
    var statusCalls = 0
    let racingClient = PanelAPI(address: address) { request in
        expect(request.url!.path == "/api/auth/status", "recheck race only dispatches status requests")
        statusCalls += 1
        switch statusCalls {
        case 2: await withCheckedContinuation { releaseRecheck = $0 }
        case 3: await withCheckedContinuation { releaseReplacement = $0 }
        default: break
        }
        let body = #"{"success":true,"authEnabled":true,"setupRequired":false}"#
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    await model.connect(racingClient)
    let visit = model.sessionID
    let recheck = Task { await model.recheckConnection(expectedSession: visit) }
    while releaseRecheck == nil { await Task.yield() }
    await model.recheckConnection(expectedSession: model.sessionID)
    expect(statusCalls == 2 && model.isConnecting, "manual recheck cannot start while another check is in flight")
    model.disconnect()
    let replacementCheck = Task { await model.connect(racingClient) }
    while releaseReplacement == nil { await Task.yield() }
    let replacementVisit = model.sessionID
    releaseRecheck?.resume()
    await recheck.value
    expect(model.sessionID == replacementVisit && model.access == .checking && model.isConnecting && model.connectionError == nil, "stale recheck cannot publish or clear the replacement's progress")
    releaseReplacement?.resume()
    await replacementCheck.value
    expect(model.access == .loginRequired && !model.isConnecting, "replacement check completes normally")

    // Superseded status success/error cannot overwrite a replacement address check.
    for lateStatus in [200, 401, 409] {
        var releaseOld: CheckedContinuation<Void, Never>?
        let old = PanelAPI(address: address) { request in
            await withCheckedContinuation { releaseOld = $0 }
            let body = lateStatus == 200 ? #"{"success":true,"authEnabled":false,"setupRequired":false}"# : #"{"code":"SETUP_REQUIRED"}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: lateStatus, httpVersion: nil, headerFields: nil)!)
        }
        let pendingOld = Task { await model.connect(old) }
        while releaseOld == nil { await Task.yield() }
        model.disconnect()
        await model.connect(replacementClient)
        let replacement = model.sessionID
        releaseOld?.resume()
        await pendingOld.value
        expect(model.sessionID == replacement && model.access == .loginRequired && model.connectionError == nil && !model.isConnecting, "late address status cannot admit or expire replacement")
    }
    print("Root login auth modes, cancellation, expiry, offline and address-race fixtures passed")
}