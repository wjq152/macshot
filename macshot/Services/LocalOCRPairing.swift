import Foundation

nonisolated enum LocalOCRPairing {
    private static let service = "com.wjq152.macshot.local-ocr"
    private static let store = CustomTranslationKeychainStore(service: service, account: "pairing")

    static func load() throws -> String? {
        try store.loadSecret(forConfigurationKey: service)
    }

    static func save(_ token: String) throws {
        try store.save(secret: token, forConfigurationKey: service)
    }

    static func remove() throws {
        try store.delete()
    }
}
