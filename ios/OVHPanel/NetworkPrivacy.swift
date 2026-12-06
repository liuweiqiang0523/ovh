import Combine
import CoreFoundation
import Foundation

/// One app-local presentation preference, independent of the panel/session.
@MainActor
final class NetworkPrivacy: ObservableObject {
    static let key = "hideNetworkIdentifiers"
    private let defaults: UserDefaults

    @Published var hidden: Bool {
        didSet { defaults.set(hidden, forKey: Self.key) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let shared = defaults.object(forKey: Self.key) {
            hidden = Self.bool(shared) ?? true
        } else {
            // The old log switch defaulted to on; the old service switch defaulted to off.
            // Either effective opt-in wins. Malformed stored values do not unmask.
            let logs = defaults.object(forKey: "maskPanelLogAddresses").map { Self.bool($0) ?? true } ?? true
            let services = defaults.object(forKey: "serviceManagementHideNetwork").map { Self.bool($0) ?? true } ?? false
            hidden = logs || services
            defaults.set(hidden, forKey: Self.key)
        }
    }

    func identifier(_ value: String?) -> String? {
        guard hidden, let value, !value.isEmpty, value != "N/A" else { return value }
        return "已隐藏"
    }

    func serviceTitle(_ title: String, kind: ServiceKind, index: Int? = nil) -> String {
        guard hidden else { return title }
        return index.map { "\(kind.title) \($0 + 1)" } ?? kind.title
    }

    func matchesService(_ row: ManagedService, title: String, query: String) -> Bool {
        let publicFields = [row.zone, row.datacenter, row.model, row.commercialRange]
        let candidates = hidden ? publicFields : publicFields + [row.serviceName, title, row.ip]
        return query.isEmpty || candidates.compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private static func bool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
