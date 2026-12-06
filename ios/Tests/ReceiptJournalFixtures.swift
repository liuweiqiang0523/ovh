import CryptoKit
import Foundation

struct ReceiptFixtureEnvelope: Codable {
    let ledger: Data
    let checksum: Data

    static func payload(at file: URL) throws -> String {
        let envelope = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        return String(decoding: envelope.ledger, as: UTF8.self)
    }
}

@MainActor
func testReceiptJournalFiles() throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: directory) }
    let file = directory.appendingPathComponent("receipts.json")
    let marker = file.appendingPathExtension("initialized")
    let key = ServiceReceiptJournal.Key(origin: .init(host: "journal.example.test", port: 443),
                                       target: .init(accountID: "fixture", kind: .vps, name: "vps.fixture.test"))
    let record = ServiceReceipt(id: UUID(), operation: .snapshotCreate)
    func journal() -> ServiceReceiptJournal { .init(storage: LocalServiceReceiptStorage(file: file)) }
    var failures: [String] = []
    func check(_ condition: Bool, _ description: String) {
        if !condition { failures.append(description) }
    }
    func mustThrow(_ description: String, _ action: () throws -> Void) {
        do { try action(); failures.append(description) } catch { }
    }
    func checkBlocked(_ description: String) {
        let restarted = journal()
        mustThrow("\(description): read should fail") { _ = try restarted.read(key) }
        mustThrow("\(description): reserve should fail") { try restarted.reserve(record, for: key) }
    }

    let first = journal()
    check(try first.read(key) == nil, "genuine first launch should read empty")
    check(!fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: marker.path), "first read must not initialize")
    try first.reserve(record, for: key)
    check(try journal().read(key)?.id == record.id, "first reservation should survive recreation")
    let saved = try Data(contentsOf: file)
    let initialized = try? Data(contentsOf: marker)
    check(initialized != nil, "initialization evidence must be persisted separately")

    // Also works against the old plain ledger so the review probe can be reproduced before the fix.
    let json = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
    let ledger = (json["ledger"] as? String).flatMap { Data(base64Encoded: $0) } ?? saved
    let text = String(decoding: ledger, as: UTF8.self)
    let changedKey = (key.digest.first == "a" ? "b" : "a") + key.digest.dropFirst()
    let changed = Data(text.replacingOccurrences(of: key.digest, with: changedKey).utf8)
    check(ledger != changed, "fixture changes exactly one hex digit in the scope key")
    let changedJSON = try JSONSerialization.jsonObject(with: changed) as! [String: Any]
    check((changedJSON["records"] as? [String: Any])?[changedKey] != nil, "scope mutation leaves valid ledger JSON")
    let mutation: Data
    if let base64 = json["ledger"] as? String {
        mutation = Data(String(decoding: saved, as: UTF8.self)
            .replacingOccurrences(of: base64, with: changed.base64EncodedString()).utf8)
    } else { mutation = changed }
    check(saved != mutation, "fixture alters stored bytes without updating integrity metadata")
    try mutation.write(to: file, options: .atomic)
    checkBlocked("valid JSON scope-key mutation")
    check(try Data(contentsOf: file) == mutation, "corrupted bytes must never be overwritten")

    if let initialized {
        let envelope = try JSONDecoder().decode(ReceiptFixtureEnvelope.self, from: saved)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let spaced = envelope.ledger + Data("\n".utf8)
        try encoder.encode(ReceiptFixtureEnvelope(ledger: spaced, checksum: envelope.checksum)).write(to: file, options: .atomic)
        checkBlocked("same ledger semantics but different serialized bytes")
        let malformed = Data(#"{"records":{},"records":{},"version":1}"#.utf8)
        let checksum = Data(SHA256.hash(data: initialized + malformed))
        try encoder.encode(ReceiptFixtureEnvelope(ledger: malformed, checksum: checksum)).write(to: file, options: .atomic)
        checkBlocked("matching checksum does not bypass ledger schema validation")
    }

    try saved.write(to: file, options: .atomic)
    try fm.removeItem(at: file)
    checkBlocked("journal missing after restart (also the marker-only crash state)")
    try saved.write(to: file, options: .atomic)
    if initialized != nil { try fm.removeItem(at: marker) }
    checkBlocked("ledger exists without initialization evidence")
    if let initialized {
        try Data("broken marker".utf8).write(to: marker, options: .atomic)
        checkBlocked("malformed initialization evidence")
        let wrongMarker = Data(UUID().uuidString.utf8)
        try wrongMarker.write(to: marker, options: .atomic)
        checkBlocked("valid marker from a different initialization")
        try initialized.write(to: marker, options: .atomic)
        check(try journal().read(key)?.id == record.id, "restoring an intact pair recovers the reservation")
    }
    // A non-directory parent is an I/O error, not genuine absence.
    let obstruction = directory.appendingPathComponent("not-a-directory")
    try Data("fixture".utf8).write(to: obstruction)
    let inaccessible = ServiceReceiptJournal(storage: LocalServiceReceiptStorage(file: obstruction.appendingPathComponent("ledger")))
    mustThrow("an inaccessible store should fail reads") { _ = try inaccessible.read(key) }
    mustThrow("an inaccessible store should fail reservations") { try inaccessible.reserve(record, for: key) }
    expect(failures.isEmpty, failures.joined(separator: "\n"))
    print("Durable receipt journal file fixtures passed")
}
