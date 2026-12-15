import Foundation
import Security

/// Non-secret configuration for the custom (OpenAI-compatible) translation
/// provider. The API key is NOT part of this struct: it lives in the Keychain
/// (see `CustomTranslationKeychainStore`) and never touches UserDefaults.
nonisolated struct CustomTranslationConfiguration: Equatable {
    var endpointString: String
    var model: String
    var systemPrompt: String
    var timeoutSeconds: Double

    static let defaultSystemPrompt = "You are a translation engine. Translate the user text into the requested target language. Output only the translation, with no explanation, notes, or quotation marks around it."
    static let defaultTimeoutSeconds: Double = 30
    static let minimumTimeoutSeconds: Double = 5
    static let maximumTimeoutSeconds: Double = 120
    static let maximumEndpointLength = 2048
    static let maximumModelLength = 256
    static let maximumPromptLength = 8192

    static let endpointKey = "customTranslationEndpoint"
    static let modelKey = "customTranslationModel"
    static let systemPromptKey = "customTranslationSystemPrompt"
    static let timeoutKey = "customTranslationTimeoutSeconds"

    init(endpointString: String = "",
         model: String = "",
         systemPrompt: String = CustomTranslationConfiguration.defaultSystemPrompt,
         timeoutSeconds: Double = CustomTranslationConfiguration.defaultTimeoutSeconds) {
        self.endpointString = endpointString
        self.model = model
        self.systemPrompt = systemPrompt
        self.timeoutSeconds = timeoutSeconds
    }

    static func load(defaults: UserDefaults = .standard) -> CustomTranslationConfiguration {
        let storedTimeout = defaults.double(forKey: timeoutKey)
        return CustomTranslationConfiguration(
            endpointString: defaults.string(forKey: endpointKey) ?? "",
            model: defaults.string(forKey: modelKey) ?? "",
            systemPrompt: defaults.string(forKey: systemPromptKey) ?? defaultSystemPrompt,
            timeoutSeconds: storedTimeout > 0 ? storedTimeout : defaultTimeoutSeconds
        )
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(endpointString, forKey: Self.endpointKey)
        defaults.set(model, forKey: Self.modelKey)
        defaults.set(systemPrompt, forKey: Self.systemPromptKey)
        defaults.set(timeoutSeconds, forKey: Self.timeoutKey)
    }

    var normalizedSystemPrompt: String {
        let trimmed = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultSystemPrompt : trimmed
    }

    func validated() throws -> Validated {
        let endpoint = endpointString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else { throw CustomTranslationError.missingEndpoint }
        guard endpoint.count <= Self.maximumEndpointLength else {
            throw CustomTranslationError.endpointTooLong
        }
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.fragment == nil
        else { throw CustomTranslationError.invalidEndpoint }
        if Self.containsEmbeddedSecret(in: url) {
            throw CustomTranslationError.invalidEndpoint
        }
        if scheme == "http", !Self.isLocalHost(host) {
            throw CustomTranslationError.insecureEndpoint
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { throw CustomTranslationError.missingModel }
        guard trimmedModel.count <= Self.maximumModelLength else {
            throw CustomTranslationError.modelTooLong
        }
        guard normalizedSystemPrompt.count <= Self.maximumPromptLength else {
            throw CustomTranslationError.promptTooLong
        }
        let base = timeoutSeconds.isFinite ? timeoutSeconds : Self.defaultTimeoutSeconds
        let boundedTimeout = min(max(base, Self.minimumTimeoutSeconds), Self.maximumTimeoutSeconds)
        return Validated(url: url, model: trimmedModel,
                         systemPrompt: normalizedSystemPrompt, timeoutSeconds: boundedTimeout)
    }

    /// Rejects endpoints that smuggle the credential into the query string
    /// (`?api_key=...`, `?token=...`). Those URLs get logged by proxies and
    /// land in history; the Keychain/Bearer header is the only secret channel.
    static func containsEmbeddedSecret(in url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        let secretNames: Set<String> = [
            "key", "apikey", "api_key", "api-key", "token", "access_token",
            "auth", "authorization", "secret", "password", "credential", "sig", "signature",
        ]
        return items.contains { item in
            let name = item.name.lowercased()
            return secretNames.contains(name)
                || name.contains("token")
                || name.contains("secret")
                || name.contains("apikey")
                || name.contains("api_key")
                || name.contains("password")
                || name.contains("credential")
        }
    }

    static func isLocalHost(_ host: String) -> Bool {
        var normalized = host.lowercased()
        if normalized.hasPrefix("["), normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }
        if normalized == "localhost" { return true }
        if normalized == "::1" { return true }
        if normalized.hasPrefix("127.") {
            let octets = normalized.split(separator: ".", omittingEmptySubsequences: false)
            return octets.count == 4 && octets.allSatisfy { octet in
                !octet.isEmpty && octet.allSatisfy({ $0.isNumber }) && (Int(octet) ?? 999) <= 255
            }
        }
        return false
    }

    struct Validated: Equatable {
        let url: URL
        let model: String
        let systemPrompt: String
        let timeoutSeconds: Double

        var cacheKey: String {
            let scheme = (url.scheme ?? "").lowercased()
            let host = (url.host ?? "").lowercased()
            let port = url.port.map { ":\($0)" } ?? ""
            // URLComponents.percentEncodedPath (not URL.percentEncodedPath,
            // which does not exist on this SDK's URL) — same choice as
            // S3Uploader.sign. Falls back to "/" for a bare host.
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            let normalizedPath = path.isEmpty ? "/" : path
            let query = url.query.map { "?\($0)" } ?? ""
            // Endpoint URL only (no model): changing the model at the same
            // address reuses the stored key; a different address never does.
            return "\(scheme)://\(host)\(port)\(normalizedPath)\(query)"
        }
    }
}

nonisolated enum CustomTranslationError: LocalizedError, Equatable {
    case missingEndpoint
    case invalidEndpoint
    case insecureEndpoint
    case endpointTooLong
    case missingModel
    case modelTooLong
    case promptTooLong
    case invalidSecret
    case keychain(OSStatus)
    case transport(String)
    case httpStatus(Int)
    case invalidResponse
    case emptyResult
    case requestTooLarge
    case responseTooLarge
    case batchTimeout
    case cancelled

    var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "Custom translation endpoint is empty. Enter the full API URL in Settings."
        case .invalidEndpoint:
            return "Custom translation endpoint is not a valid URL. Use the full URL, including https:// and the path."
        case .insecureEndpoint:
            return "Custom translation endpoint must use HTTPS. Plain HTTP is only allowed for localhost endpoints."
        case .endpointTooLong:
            return "Custom translation endpoint is too long."
        case .missingModel:
            return "Custom translation model is empty. Enter a model name in Settings."
        case .modelTooLong:
            return "Custom translation model name is too long."
        case .promptTooLong:
            return "Custom translation system prompt is too long."
        case .invalidSecret:
            return "The API key contains line breaks and cannot be sent. Re-enter it in Settings."
        case .keychain(let status):
            return "Could not access the API key in the Keychain (error \(status))."
        case .transport(let detail):
            return "Custom translation request failed: \(detail)"
        case .httpStatus(let code):
            return "Custom translation endpoint returned HTTP \(code)."
        case .invalidResponse:
            return "Custom translation endpoint returned an unexpected response."
        case .emptyResult:
            return "Custom translation endpoint returned an empty translation."
        case .requestTooLarge:
            return "Text is too large for custom translation in a single batch."
        case .responseTooLarge:
            return "Custom translation endpoint returned an oversized response."
        case .batchTimeout:
            return "Custom translation batch exceeded its time limit. Try translating fewer lines."
        case .cancelled:
            return "Custom translation was cancelled."
        }
    }
}

/// Stores the custom provider API key in ONE Keychain item under its own
/// service. The item's data is a JSON envelope `{"k": "<endpoint cacheKey>",
/// "s": "<secret>"}` written in a single SecItemAdd/Update, so the secret and
/// its endpoint binding can never disagree. The secret never touches
/// UserDefaults and the item is ThisDeviceOnly (never iCloud-synced).
///
/// UI usage: `CustomTranslationKeychainStore().save(secret:field,
/// forConfigurationKey: validated.cacheKey)`; reads go through
/// `loadSecret(forConfigurationKey:)`. There is deliberately no unbound read:
/// without a matching binding the key is treated as absent, never returned.
nonisolated struct CustomTranslationKeychainStore {
    static let service = "com.sw33tlie.macshot.macshot.custom-translation"
    static let account = "apiKey"
    static let shared = CustomTranslationKeychainStore()

    let service: String
    let account: String

    init(service: String = CustomTranslationKeychainStore.service,
         account: String = CustomTranslationKeychainStore.account) {
        self.service = service
        self.account = account
    }

    /// Whether any envelope is stored (does not check the binding).
    var hasStoredSecret: Bool {
        SecItemCopyMatching(baseQuery as CFDictionary, nil) == errSecSuccess
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// Binds the secret to `configurationKey` (the validated endpoint URL) in
    /// a single write. An empty secret clears the item.
    func save(secret: String, forConfigurationKey configurationKey: String) throws {
        guard Self.isValidSecret(secret) else { throw CustomTranslationError.invalidSecret }
        guard let normalized = Self.normalizedSecret(secret) else {
            try delete()
            return
        }
        let envelope: [String: String] = ["k": configurationKey, "s": normalized]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope) else {
            throw CustomTranslationError.invalidSecret
        }
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus == errSecItemNotFound {
            var addAttributes = baseQuery
            addAttributes[kSecValueData as String] = data
            addAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addAttributes as CFDictionary, nil)
            if addStatus != errSecSuccess { throw CustomTranslationError.keychain(addStatus) }
            return
        }
        throw CustomTranslationError.keychain(updateStatus)
    }

    /// Returns the secret ONLY when the stored binding equals
    /// `configurationKey`. A missing item, a corrupt envelope, or a binding
    /// made for a different endpoint all yield nil — never the raw key.
    func loadSecret(forConfigurationKey configurationKey: String) throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw CustomTranslationError.keychain(status)
        }
        guard let data = result as? Data,
              let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let boundKey = envelope["k"] as? String,
              let secret = envelope["s"] as? String,
              boundKey == configurationKey,
              let normalized = Self.normalizedSecret(secret)
        else { return nil }
        return normalized
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            throw CustomTranslationError.keychain(status)
        }
    }

    static func normalizedSecret(_ secret: String) -> String? {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) != nil { return nil }
        return trimmed
    }

    static func isValidSecret(_ secret: String) -> Bool {
        normalizedSecret(secret) != nil
            || secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
