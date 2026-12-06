import CryptoKit
import Darwin
import Foundation

// Synchronous by design: all app scenes run receipt checks and commits on the main actor.
// No await may separate a fresh reservation from its durable write.
@MainActor
protocol ServiceReceiptStorage {
    func read() throws -> Data?
    func write(_ data: Data) throws
}

@MainActor
final class MemoryServiceReceiptStorage: ServiceReceiptStorage {
    private var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data) throws { self.data = data }
}

@MainActor
final class LocalServiceReceiptStorage: ServiceReceiptStorage {
    static let app = LocalServiceReceiptStorage(file: nil)
    private let file: URL?
    private let writeArtifact: (Data, URL, Data.WritingOptions) throws -> Void
    private var sawArtifacts = false

    private struct Envelope: Codable {
        let ledger: Data
        let checksum: Data

        // The marker binds the ledger to this initialization. It is not a secret:
        // this checksum detects corruption, not intentional edits or rollback.
        static func checksum(marker: Data, ledger: Data) -> Data {
            var hash = SHA256()
            hash.update(data: marker)
            hash.update(data: ledger)
            return Data(hash.finalize())
        }

        func encode() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    init(file: URL?, writeArtifact: @escaping (Data, URL, Data.WritingOptions) throws -> Void = {
        try $0.write(to: $1, options: $2)
    }) {
        self.file = file
        self.writeArtifact = writeArtifact
    }

    private func path() throws -> URL {
        if let file { return file }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: false)
            .appendingPathComponent("OVHPanelReceipts", isDirectory: true)
            .appendingPathComponent("service-receipts-v1.json")
    }

    private func readFile(_ url: URL) throws -> Data? {
        // Inspect the path itself: a broken symlink is not a first launch.
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw ReceiptStorageError.unavailable
        }
        sawArtifacts = true
        guard info.st_mode & S_IFMT == S_IFREG else { throw ReceiptStorageError.unavailable }
        return try Data(contentsOf: url)
    }

    private func load(_ url: URL) throws -> (marker: Data, ledger: Data)? {
        let marker = try readFile(url.appendingPathExtension("initialized"))
        let bytes = try readFile(url)
        if marker == nil, bytes == nil, !sawArtifacts { return nil }
        guard let marker, Self.validMarker(marker), let bytes else { throw ReceiptStorageError.unavailable }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard try envelope.encode() == bytes,
              Envelope.checksum(marker: marker, ledger: envelope.ledger) == envelope.checksum else {
            throw ReceiptStorageError.unavailable
        }
        return (marker, envelope.ledger)
    }

    private static func validMarker(_ data: Data) -> Bool {
        guard let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return false }
        return data == Data(id.uuidString.utf8)
    }

    func read() throws -> Data? { try load(path())?.ledger }

    func write(_ data: Data) throws {
        let url = try path()
        let existing = try load(url)
        let marker = existing?.marker ?? Data(UUID().uuidString.utf8)
        let envelope = Envelope(ledger: data, checksum: Envelope.checksum(marker: marker, ledger: data))
        let bytes = try envelope.encode()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var protectedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedDirectory.setResourceValues(values)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        if existing == nil {
            // Publish evidence first. If the second write fails or the process
            // stops here, the marker-only state must block on the next launch.
            try writeArtifact(marker, url.appendingPathExtension("initialized"), options)
            sawArtifacts = true
        }
        try writeArtifact(bytes, url, options)
    }
}

enum ReceiptStorageError: Error { case unavailable, pending }

// Stores comparison proofs rather than user-entered text. The per-receipt random
// key avoids a shared fingerprint; it is stored under the same file protection.
struct ReceiptProof: Codable {
    private let key: Data
    private let mac: Data

    init(_ fields: [String]) {
        let secret = SymmetricKey(size: .bits256)
        key = secret.withUnsafeBytes { Data($0) }
        mac = Data(HMAC<SHA256>.authenticationCode(for: Self.bytes(fields), using: secret))
    }

    var valid: Bool { key.count == 32 && mac.count == 32 }

    func matches(_ fields: [String]) -> Bool {
        valid && HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Self.bytes(fields),
                                                        using: SymmetricKey(data: key))
    }

    // Length framing preserves exact UTF-8 without ambiguity between fields.
    fileprivate static func bytes(_ fields: [String]) -> Data {
        var result = Data()
        for field in fields {
            var length = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
            result.append(contentsOf: field.utf8)
        }
        return result
    }
}

struct ServiceReceipt: Codable {
    enum Operation: String, Codable {
        case rescueEnter, rescueExit, snapshotCreate, snapshotRename

        var title: String {
            switch self {
            case .rescueEnter: return "进入救援模式"
            case .rescueExit: return "退出救援模式"
            case .snapshotCreate: return "创建快照"
            case .snapshotRename: return "修改快照描述"
            }
        }
    }
    let id: UUID
    let operation: Operation
    var destinationBoot: Int64?
    var proof: ReceiptProof?
    var taskID: String?
    var error: PanelError?
    var responded = false
    var terminalState: String?

    var valid: Bool {
        guard proof?.valid != false else { return false }
        if let taskID {
            guard let value = Int64(taskID), value > 0, String(value) == taskID,
                  responded, error == nil, operation != .snapshotRename else { return false }
        }
        if let terminalState {
            guard (operation == .rescueEnter || operation == .rescueExit), taskID != nil,
                  ["done", "cancelled", "error", "ovhError", "customerError"].contains(terminalState) else { return false }
        }
        guard responded || error == nil, error != .rescueBootChanged else { return false }
        switch operation {
        case .rescueEnter: return (destinationBoot ?? 0) > 0 && proof != nil
        case .rescueExit: return (destinationBoot ?? 0) > 0 && proof == nil
        case .snapshotCreate: return destinationBoot == nil
        case .snapshotRename: return destinationBoot == nil && proof != nil
        }
    }
}

@MainActor
struct ServiceReceiptJournal {
    struct Key {
        let digest: String
        let kind: ServiceKind

        init(origin: PanelAddress.Origin, target: ServiceTarget) {
            kind = target.kind
            let bytes = ReceiptProof.bytes([origin.host, String(origin.port), target.accountID,
                                            target.kind.rawValue, target.name])
            digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }

        func accepts(_ receipt: ServiceReceipt) -> Bool {
            switch receipt.operation {
            case .rescueEnter, .rescueExit: return kind == .dedicated
            case .snapshotCreate, .snapshotRename: return kind == .vps
            }
        }
    }

    private struct Ledger: Codable {
        var version = 1
        var records: [String: ServiceReceipt] = [:]
    }
    let storage: any ServiceReceiptStorage

    private func encode(_ ledger: Ledger) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(ledger)
    }

    private func load() throws -> Ledger {
        guard let bytes = try storage.read() else { return Ledger() }
        let ledger = try JSONDecoder().decode(Ledger.self, from: bytes)
        // This file has no external writer. Reject unknown fields, duplicate keys,
        // missing fields, noncanonical numbers, and any unsupported version.
        guard ledger.version == 1, try encode(ledger) == bytes,
              ledger.records.allSatisfy({ key, record in
                  key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                      && record.valid
              }) else { throw ReceiptStorageError.unavailable }
        return ledger
    }

    func read(_ key: Key) throws -> ServiceReceipt? {
        let record = try load().records[key.digest]
        if let record, !key.accepts(record) { throw ReceiptStorageError.unavailable }
        return record
    }

    func reserve(_ record: ServiceReceipt, for key: Key) throws {
        var ledger = try load()
        if let previous = ledger.records[key.digest] {
            guard key.accepts(previous) else { throw ReceiptStorageError.unavailable }
            guard previous.terminalState != nil else { throw ReceiptStorageError.pending }
        }
        guard key.accepts(record), record.valid else { throw ReceiptStorageError.unavailable }
        ledger.records[key.digest] = record
        try storage.write(encode(ledger))
    }

    @discardableResult
    func finish(_ key: Key, id: UUID, _ mutate: (inout ServiceReceipt?) -> Void) throws -> Bool {
        var ledger = try load()
        var record = ledger.records[key.digest]
        guard let previous = record, previous.id == id, previous.terminalState == nil else { return false }
        guard key.accepts(previous) else { throw ReceiptStorageError.unavailable }
        mutate(&record)
        if let record, !record.valid { throw ReceiptStorageError.unavailable }
        ledger.records[key.digest] = record
        try storage.write(encode(ledger))
        return true
    }
}
