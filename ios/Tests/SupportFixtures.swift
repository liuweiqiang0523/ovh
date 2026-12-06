import Foundation

@MainActor
func testSupportReads() async throws {
    let address = URL(string: "https://support.example.test:8443/console")!
    var body = #"{"accountId":"fixture-b","items":[{"ticketId":42,"subject":"Help 192.0.2.1"},{"ticketId":43,"error":"secret diagnostic","params":{"detail":"token"}}],"page":2,"hasMore":true,"failedCount":1}"#
    var status = 200
    var reads = 0
    let api = PanelAPI(address: address) { request in
        reads += 1
        expect(request.httpMethod == "GET" && request.httpBody == nil, "support never writes")
        expect(request.value(forHTTPHeaderField: "X-Auth-Token") == "fixture-token", "support session auth")
        let url = request.url!
        expect(url.host == address.host && url.port == 8443 && url.path.hasPrefix("/api/ovh/support/tickets"), "origin-root support route")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        expect(query.first(where: { $0.name == "account" })?.value == "fixture-b", "exact non-default account")
        if url.path == "/api/ovh/support/tickets" {
            expect(query.first(where: { $0.name == "subject" })?.value == "a&account=other + ?/中文", "filter cannot inject query")
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    let filter = SupportFilter(page: 2, status: "open", subject: " a&account=other + ?/中文 ")
    let list = try await api.supportTickets(accountID: "fixture-b", filter: filter, token: "fixture-token")
    expect(list.items.count == 2 && list.failedCount == 1 && list.hasMore, "partial rows and pagination retained")
    expect(list.items[1].unavailable, "failed fan-out is a placeholder, not a real ticket")
    expect(!String(describing: list).contains("secret diagnostic") && !String(describing: list).contains("token"), "untrusted diagnostics discarded at decode")
    body = #"{"accountId":"fixture-b","items":[],"page":2,"hasMore":false,"failedCount":0}"#
    let empty = try await api.supportTickets(accountID: "fixture-b", filter: filter, token: "fixture-token")
    expect(empty.items.isEmpty, "complete empty list")
    body = #"{"accountId":"fixture-b","items":[{"ticketId":43,"error":"private upstream"}],"page":2,"hasMore":false,"failedCount":1}"#
    let failedPage = try await api.supportTickets(accountID: "fixture-b", filter: filter, token: "fixture-token")
    expect(failedPage.failedCount == 1 && failedPage.items.count == 1, "total fan-out failure keeps a retryable placeholder, not empty")
    for invalid in ["{}", #"{"accountId":"fixture-a","items":[],"page":2,"hasMore":false,"failedCount":0}"#,
                    #"{"accountId":"fixture-b","items":[],"page":1,"hasMore":false,"failedCount":0}"#,
                    #"{"accountId":"fixture-b","items":[],"page":2,"hasMore":false,"failedCount":1}"#,
                    #"{"accountId":"fixture-b","items":[{"ticketId":42,"error":"sensitive"}],"page":2,"hasMore":false,"failedCount":0}"#,
                    #"{"accountId":"fixture-b","items":[{"ticketId":42},{"ticketId":42}],"page":2,"hasMore":false,"failedCount":0}"#] {
        body = invalid
        do { _ = try await api.supportTickets(accountID: "fixture-b", filter: filter, token: "fixture-token"); fatalError("invalid list") }
        catch let error as PanelError { expect(error == .invalidResponse, "missing/conflicting list metadata fails closed") }
    }
    body = #"{"accountId":"fixture-b","ticket":{"ticketId":42,"subject":"Help"},"messages":[{"messageId":9,"from":"support","body":"Plain <script> 192.0.2.1","creationDate":"2030-01-01"}]}"#
    let detail = try await api.supportTicket(accountID: "fixture-b", id: 42, token: "fixture-token")
    expect(detail.messages.first?.body == "Plain <script> 192.0.2.1", "messages decoded as text")
    for invalid in [#"{"accountId":"fixture-b","ticket":{"ticketId":42}}"#,
                    #"{"accountId":"fixture-b","ticket":{"ticketId":43},"messages":[]}"#,
                    #"{"accountId":"fixture-a","ticket":{"ticketId":42},"messages":[]}"#,
                    #"{"accountId":"fixture-b","ticket":{"ticketId":42,"error":"secret"},"messages":[]}"#] {
        body = invalid
        do { _ = try await api.supportTicket(accountID: "fixture-b", id: 42, token: "fixture-token"); fatalError("invalid detail") }
        catch let error as PanelError { expect(error == .invalidResponse, "detail identity and messages required") }
    }
    for (code, json, expected) in [(404, "{}", PanelError.http(404)), (502, #"{"error":"secret"}"#, .http(502)),
                                  (401, #"{"code":"SUPPORT_REQUEST_FAILED"}"#, .http(401)),
                                  (401, #"{"code":"INVALID_SESSION"}"#, .invalidSession)] {
        status = code; body = json
        do { _ = try await api.supportTicket(accountID: "fixture-b", id: 42, token: "fixture-token"); fatalError("failed detail") }
        catch let error as PanelError { expect(error == expected, "upstream 401 distinct from panel session failure") }
    }
    let prior = reads
    for account in ["", " ", "fixture-b&account=other"] {
        do { _ = try await api.supportTicket(accountID: account, id: 42, token: nil); fatalError("invalid account") }
        catch {}
    }
    for invalid in [SupportFilter(page: -1), SupportFilter(page: 100001), SupportFilter(status: "all"), SupportFilter(subject: String(repeating: "界", count: 256))] {
        do { _ = try await api.supportTickets(accountID: "fixture-b", filter: invalid, token: nil); fatalError("invalid filter") }
        catch {}
    }
    do { _ = try await api.supportTicket(accountID: "fixture-b", id: 0, token: nil); fatalError("invalid ID") } catch {}
    expect(reads == prior, "invalid scopes and filters never reach transport")
    let privateText = SupportPresentation.text("192.0.2.1 2001:db8::1 aa:bb:cc:dd:ee:ff", hidden: true)
    expect(!privateText.contains("192.0.2.1") && !privateText.contains("2001:db8::1") && !privateText.contains("aa:bb"), "support text uses shared network masker")
    expect(SupportPresentation.text("Plain <script>", hidden: false) == "Plain <script>", "plain text is never HTML")
    print("Support read transport fixtures passed")
}
