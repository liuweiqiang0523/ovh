import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ description: String) {
    guard condition() else { fatalError(description) }
}

let panel = PanelAddress.parse("  HTTPS://panel.example.test:443/admin/  ")
expect(panel?.path == "/admin", "preserve a panel mounted under a path")
for address in ["", "panel.example.test", "http://panel.example.test", "https:///admin", "https://a:b@panel.example.test", "https://panel.example.test?token=x", "https://panel.example.test/#token", "https://panel.example.test:0", "https://panel.example.test:99999", "https://panel.example.test:\n443"] {
    expect(PanelAddress.parse(address) == nil, "reject malformed, insecure or credential-bearing address: \(address)")
}
expect(PanelAddress.parse("https://[2001:db8::1]:8443/") != nil, "support IPv6 and non-default TLS ports")
let base = panel!
for (url, accepted) in [("https://PANEL.example.test/login?next=%2Fadmin", true), ("https://panel.example.test:443/", true), ("https://panel.example.test:8443/", false), ("https://panel.example.test.evil.test/", false), ("http://panel.example.test/", false), ("https://user@panel.example.test/", false), ("file:///tmp/demo", false)] {
    expect(PanelAddress.sameOrigin(URL(string: url)!, as: base) == accepted, "navigation origin: \(url)")
}
print("Panel address and navigation origin tests passed")
await testRootLoginFixtures()
try await testDashboardFixtures()
await testQueueFixtures()
await testQueueInspectionFixtures()
try testStockFixtures()
await testCreationFixtures()
testNetworkPrivacyPersistence()
try await testNetworkPrivacyPresentation()
try await testWatchFixtures()
try await testVPSFixtures()
try await testVPSOptionsReads()
await testVPSOptionsVisits()
try await testServiceFixtures()
try testReceiptJournalFiles()
try await testSnapshotReads()
try await testSnapshotWorkflow()
try await testInterventionReads()
await testInterventionSelection()
try await testSecondaryDNSReads()
await testSecondaryDNSSelection()
try await testBurstReads()
await testBurstVisits()
try await testVirtualInterfaces()
try await testRenewalPricingReads()
await testRenewalPricingSelection()
try await testSupportReads()
await testSupportSelection()
await testSupportReply()
await testSupportReplyReceipts()
try await testAccountInventoryReads()
await testAccountInventorySelection()
