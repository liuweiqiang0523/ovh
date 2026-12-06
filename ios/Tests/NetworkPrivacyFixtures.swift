import Foundation

@MainActor
func testNetworkPrivacyPersistence() {
    let suite = "NetworkPrivacyFixtures.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    for (logs, services, expected) in [
        (nil, nil, true), (nil, false, true), (nil, true, true),
        (false, nil, false), (false, false, false), (false, true, true),
        (true, nil, true), (true, false, true), (true, true, true)
    ] as [(Bool?, Bool?, Bool)] {
        defaults.removePersistentDomain(forName: suite)
        defaults.set(logs, forKey: "maskPanelLogAddresses")
        defaults.set(services, forKey: "serviceManagementHideNetwork")
        let preference = NetworkPrivacy(defaults: defaults)
        expect(preference.hidden == expected, "migration retains either legacy masking choice and the default for logs")
        expect(defaults.object(forKey: NetworkPrivacy.key) as? Bool == expected, "migration persists one shared setting")
        preference.hidden = !expected
        expect(NetworkPrivacy(defaults: UserDefaults(suiteName: suite)!).hidden == !expected,
               "explicit setting persists across reconstruction and wins over both legacy keys")
    }

    defaults.removePersistentDomain(forName: suite)
    defaults.set("invalid", forKey: NetworkPrivacy.key)
    defaults.set(false, forKey: "maskPanelLogAddresses")
    expect(NetworkPrivacy(defaults: defaults).hidden, "unreadable shared value fails closed")
    defaults.removePersistentDomain(forName: suite)
    defaults.set("invalid", forKey: "maskPanelLogAddresses")
    expect(NetworkPrivacy(defaults: defaults).hidden, "unreadable legacy value does not unmask")
    print("Network privacy persistence and migration fixtures passed")
}

@MainActor
func testNetworkPrivacyPresentation() async throws {
    let suite = "NetworkPrivacyFixtures.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let privacy = NetworkPrivacy(defaults: defaults)
    let secrets = ["192.0.2.3/24", "2001:db8::4", "aa:bb:cc:dd:ee:ff", "aa-bb-cc-dd-ee-ff",
                   "ns123.ip-192-0-2.eu", "ip.192.0.2.25", "vps-demo.vps.ovh.net"]
    for value in secrets {
        expect(privacy.identifier(value) == "已隐藏", "render a placeholder, not a raw service identifier")
    }
    expect(privacy.identifier(nil) == nil && privacy.identifier("") == "", "absent identifiers stay absent")
    let logSecrets = secrets + ["ip-192.0.2.25", "ip.192-0-2-25"]
    let log = PanelLog(id: "secret", timestamp: "", level: "INFO", message: "probe " + logSecrets.joined(separator: " "), source: secrets[4])
    let snapshot = log.display(masked: privacy.hidden)
    for value in logSecrets {
        expect(!snapshot.message.contains(value) && !snapshot.source.contains(value), "log presentation masks \(value)")
        expect(!log.matches(value, level: "", masked: privacy.hidden), "masked log search does not reveal \(value)")
    }
    expect(log.matches("probe", level: "", masked: privacy.hidden), "non-sensitive log text remains searchable")

    let requests = PrivacyFixtureRequests()
    let model = ServiceManagementModel { _ in fatalError("unexpected session expiry") }
    let api = PanelAPI(address: URL(string: "https://privacy.example.test")!) { request in
        requests.count += 1
        let body: String
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/api/accounts"): body = #"{"accounts":[{"id":"fixture-a","name":"A","zone":"IE"}]}"#
        case ("GET", "/api/server-control/list"):
            body = #"{"success":true,"servers":[{"serviceName":"ns123.ip-192-0-2.eu","ip":"192.0.2.3","datacenter":"GRA"}]}"#
        case ("GET", "/api/server-control/aliases"): body = #"{"ns123.ip-192-0-2.eu":"Private alias"}"#
        default: fatalError("unexpected request while testing privacy")
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    model.connect(api, token: nil)
    await model.loadAccounts()
    let row = model.services.value!.first!
    let before = requests.count
    let target = model.target(for: row.id)
    expect(target == ServiceTarget(accountID: "fixture-a", kind: .dedicated, name: secrets[4]), "canonical service target is intact")
    let alias = model.displayName(row)
    expect(alias == "Private alias", "service fixture loads the real alias into the display model")
    expect(privacy.serviceTitle(alias, kind: .dedicated, index: 0) == "独立服务器 1", "masked row uses its ordinal")
    expect(privacy.serviceTitle(alias, kind: .dedicated) == "独立服务器", "masked detail title omits alias")
    expect(!privacy.matchesService(row, title: alias, query: "Private") &&
           !privacy.matchesService(row, title: alias, query: "192.0.2.3") &&
           !privacy.matchesService(row, title: alias, query: "ns123") &&
           privacy.matchesService(row, title: alias, query: "GRA"), "masked service search ignores hidden identifiers")
    privacy.hidden = false
    expect(privacy.identifier(secrets[4]) == secrets[4] && privacy.serviceTitle(alias, kind: .dedicated) == alias &&
           privacy.matchesService(row, title: alias, query: "Private"), "explicit opt-out restores original service values")
    expect(log.display(masked: privacy.hidden).message == log.message, "same setting restores original log values")
    expect(requests.count == before && model.target(for: row.id) == target, "privacy changes cause no transport and preserve the selected write target")
    print("Network privacy presentation and no-transport fixtures passed")
}

@MainActor
private final class PrivacyFixtureRequests { var count = 0 }
