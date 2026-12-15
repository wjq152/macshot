import Foundation

/// Network seam for `CustomTranslationClient`. Production uses
/// `URLSessionCustomTranslationTransport`; tests inject a deterministic fake.
/// Only the request and raw response cross this boundary. The secret travels
/// inside the request Authorization header and is never logged or returned.
nonisolated protocol CustomTranslationTransport {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse?)
}

/// Hard cap on a translation response body (1 MiB).
nonisolated let customTranslationMaximumResponseBytes = 1_048_576

/// Refuses every redirect. A redirected POST could otherwise carry the
/// translated text (and a re-issued Authorization header) to a host the user
/// never configured. Returning nil completes the task with the 3xx response
/// itself, which the client then rejects.
nonisolated final class CustomTranslationRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Production transport: dedicated session (never `URLSession.shared`, so the
/// redirect policy applies), bounded timeouts, no cookies/cache, streamed
/// size-capped body.
nonisolated struct URLSessionCustomTranslationTransport: CustomTranslationTransport {
    static let shared = URLSessionCustomTranslationTransport()
    let session: URLSession
    let maximumResponseBytes: Int

    init(maximumResponseBytes: Int = customTranslationMaximumResponseBytes) {
        self.maximumResponseBytes = maximumResponseBytes
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = CustomTranslationConfiguration.maximumTimeoutSeconds
        configuration.timeoutIntervalForResource = CustomTranslationConfiguration.maximumTimeoutSeconds
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        self.session = URLSession(configuration: configuration,
                                  delegate: CustomTranslationRedirectBlocker(),
                                  delegateQueue: nil)
    }

    init(session: URLSession, maximumResponseBytes: Int = customTranslationMaximumResponseBytes) {
        self.session = session
        self.maximumResponseBytes = maximumResponseBytes
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse?) {
        let limit = max(0, maximumResponseBytes)
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        data.reserveCapacity(min(limit, 65_536))
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit {
                throw CustomTranslationError.responseTooLarge
            }
        }
        return (data, response as? HTTPURLResponse)
    }
}

/// Minimal OpenAI-compatible chat-completions client for translation.
/// Privacy contract: the body carries only the text to translate, the model
/// and the system prompt. No image or screen content crosses this boundary.
/// Failures propagate to the caller; there is no fallback to another provider.
nonisolated struct CustomTranslationClient {
    /// Fast-fail bound on the number of lines accepted in one batch call.
    /// Lines are grouped into indexed JSON chunk requests below, so the old
    /// 64-line ceiling (which existed because every line was its own request)
    /// no longer applies; this cap only stops pathological inputs early.
    static let maximumBatchCount = 1_000
    static let maximumBatchCharacters = 200_000
    static let maximumTextCharacters = 50_000
    /// Chunking for multi-line batches: one indexed JSON request per chunk.
    static let maximumLinesPerChunk = 20
    static let maximumCharactersPerChunk = 8_000
    /// Whole-batch wall-clock cap. Requests run chunk by chunk, each with its
    /// own timeout, so without a total deadline a batch of slow replies could
    /// run chunks x timeout. The budget scales with line count (at least the
    /// per-request timeout per line) but never exceeds this.
    static let maximumBatchTimeoutSeconds: Double = 120
    static let batchTimeoutSecondsPerLine: Double = 2

    let validatedConfiguration: CustomTranslationConfiguration.Validated
    let secret: String?
    let transport: CustomTranslationTransport

    init(configuration: CustomTranslationConfiguration,
         secret: String?,
         transport: CustomTranslationTransport) throws {
        self.validatedConfiguration = try configuration.validated()
        self.secret = Self.normalizedOrNil(secret)
        if let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           CustomTranslationKeychainStore.normalizedSecret(secret) == nil {
            throw CustomTranslationError.invalidSecret
        }
        self.transport = transport
    }

    /// Loads persisted configuration plus the Keychain secret bound to it.
    init(transport: CustomTranslationTransport = URLSessionCustomTranslationTransport.shared) throws {
        let configuration = CustomTranslationConfiguration.load()
        let validated = try configuration.validated()
        let stored = try CustomTranslationKeychainStore.shared.loadSecret(forConfigurationKey: validated.cacheKey)
        try self.init(configuration: configuration, secret: stored, transport: transport)
    }

    static func normalizedOrNil(_ secret: String?) -> String? {
        guard let secret else { return nil }
        return CustomTranslationKeychainStore.normalizedSecret(secret)
    }

    /// Total budget for a batch of `nonBlankCount` lines. Pure and testable.
    static func batchBudgetSeconds(nonBlankCount: Int, perRequestTimeout: Double) -> Double {
        let perLine = max(perRequestTimeout, batchTimeoutSecondsPerLine)
        return min(perLine * Double(max(1, nonBlankCount)), maximumBatchTimeoutSeconds)
    }

    func makeRequest(text: String, targetLanguage: String) throws -> URLRequest {
        try makeRequest(text: text, targetLanguage: targetLanguage,
                        timeoutSeconds: validatedConfiguration.timeoutSeconds)
    }

    func makeRequest(text: String, targetLanguage: String, timeoutSeconds: TimeInterval) throws -> URLRequest {
        if let secret, secret.contains("\n") || secret.contains("\r") {
            throw CustomTranslationError.invalidSecret
        }
        let config = validatedConfiguration
        let userContent = "Translate into \(targetLanguage):\n\(text)"
        let body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": config.systemPrompt],
                ["role": "user", "content": userContent],
            ],
            "stream": false,
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            throw CustomTranslationError.invalidResponse
        }
        var request = URLRequest(url: config.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.httpBody = httpBody
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let secret {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func translate(text: String, targetLanguage: String) async throws -> String {
        try await translate(text: text, targetLanguage: targetLanguage,
                            timeoutSeconds: validatedConfiguration.timeoutSeconds)
    }

    func translate(text: String, targetLanguage: String, timeoutSeconds: TimeInterval) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        guard trimmed.count <= Self.maximumTextCharacters else {
            throw CustomTranslationError.requestTooLarge
        }
        let boundedTimeout = min(max(timeoutSeconds, 0.1),
                                 CustomTranslationConfiguration.maximumTimeoutSeconds)
        let request = try makeRequest(text: trimmed, targetLanguage: targetLanguage, timeoutSeconds: boundedTimeout)
        let (data, response): (Data, HTTPURLResponse?)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as CustomTranslationError {
            throw error
        } catch is CancellationError {
            throw CustomTranslationError.cancelled
        } catch {
            throw CustomTranslationError.transport(error.localizedDescription)
        }
        if let response {
            guard (200..<300).contains(response.statusCode) else {
                throw CustomTranslationError.httpStatus(response.statusCode)
            }
        }
        guard data.count <= customTranslationMaximumResponseBytes else {
            throw CustomTranslationError.responseTooLarge
        }
        return try Self.parseTranslatedText(from: data)
    }

    func translateBatch(texts: [String], targetLanguage: String, budgetLimit: TimeInterval = maximumBatchTimeoutSeconds) async throws -> [String] {
        guard texts.count <= Self.maximumBatchCount,
              texts.reduce(0, { $0 + $1.count }) <= Self.maximumBatchCharacters
        else { throw CustomTranslationError.requestTooLarge }

        let nonBlankCount = texts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        guard nonBlankCount > 0 else { return texts }

        // Single non-blank line keeps the original one-text request path.
        if nonBlankCount == 1 {
            let budget = min(budgetLimit, Self.batchBudgetSeconds(nonBlankCount: 1,
                                                                  perRequestTimeout: validatedConfiguration.timeoutSeconds))
            return try await withBatchDeadline(budget: budget) { deadline in
                var results = texts
                for (index, text) in texts.enumerated()
                where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else { throw CustomTranslationError.batchTimeout }
                    let lineTimeout = min(validatedConfiguration.timeoutSeconds, remaining)
                    results[index] = try await translate(text: text, targetLanguage: targetLanguage, timeoutSeconds: lineTimeout)
                }
                return results
            }
        }

        let budget = min(budgetLimit, Self.batchBudgetSeconds(nonBlankCount: nonBlankCount,
                                             perRequestTimeout: validatedConfiguration.timeoutSeconds))
        return try await withBatchDeadline(budget: budget) { deadline in
            var results = texts
            for chunk in Self.chunks(of: texts) {
                if Task.isCancelled { throw CustomTranslationError.batchTimeout }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw CustomTranslationError.batchTimeout }
                let chunkTimeout = min(validatedConfiguration.timeoutSeconds, remaining)
                let translated = try await translateChunk(chunk, targetLanguage: targetLanguage, timeoutSeconds: chunkTimeout)
                for (item, value) in zip(chunk, translated) {
                    results[item.index] = value
                }
            }
            return results
        }
    }

    /// A non-blank line plus its position in the caller's batch. Chunk
    /// requests carry these original indexes so responses can be verified
    /// line by line instead of trusting reply order.
    struct BatchItem {
        let index: Int
        let text: String
    }

    /// Splits the non-blank lines into request-sized chunks. Blank lines are
    /// never sent; callers pass them through unchanged. Pure and testable.
    static func chunks(of texts: [String]) -> [[BatchItem]] {
        var chunks: [[BatchItem]] = []
        var current: [BatchItem] = []
        var characters = 0
        for (index, text) in texts.enumerated() {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !current.isEmpty,
               current.count >= maximumLinesPerChunk || characters + trimmed.count > maximumCharactersPerChunk {
                chunks.append(current)
                current = []
                characters = 0
            }
            current.append(BatchItem(index: index, text: trimmed))
            characters += trimmed.count
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Runs `operation` against a whole-batch deadline. A timer task cancels
    /// the work task at the deadline; cancellation surfacing at or after the
    /// deadline is reported as `batchTimeout`, never as a bare cancel.
    private func withBatchDeadline(budget: TimeInterval,
                                   operation: @Sendable @escaping (Date) async throws -> [String]) async throws -> [String] {
        let deadline = Date().addingTimeInterval(budget)
        let work = Task { try await operation(deadline) }
        let timer = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, budget) * 1_000_000_000))
            } catch {
                return
            }
            work.cancel()
        }
        defer { timer.cancel() }

        do {
            return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        } catch let error as CustomTranslationError {
            if error == .cancelled, Date() >= deadline {
                throw CustomTranslationError.batchTimeout
            }
            throw error
        } catch is CancellationError {
            throw CustomTranslationError.batchTimeout
        }
    }

    /// Translates one chunk with a single indexed-JSON request and verifies
    /// the reply covers exactly the requested indexes, each once, non-blank.
    func translateChunk(_ chunk: [BatchItem], targetLanguage: String, timeoutSeconds: TimeInterval) async throws -> [String] {
        let request = try makeChunkRequest(chunk, targetLanguage: targetLanguage, timeoutSeconds: timeoutSeconds)
        let (data, response): (Data, HTTPURLResponse?)
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as CustomTranslationError {
            throw error
        } catch is CancellationError {
            throw CustomTranslationError.cancelled
        } catch {
            throw CustomTranslationError.transport(error.localizedDescription)
        }
        if let response {
            guard (200..<300).contains(response.statusCode) else {
                throw CustomTranslationError.httpStatus(response.statusCode)
            }
        }
        guard data.count <= customTranslationMaximumResponseBytes else {
            throw CustomTranslationError.responseTooLarge
        }
        let content = try Self.parseTranslatedText(from: data)
        let translations = try Self.parseChunkTranslations(from: content, expectedIndexes: chunk.map(\.index))
        return chunk.map { translations[$0.index]! }
    }

    func makeChunkRequest(_ chunk: [BatchItem], targetLanguage: String, timeoutSeconds: TimeInterval) throws -> URLRequest {
        if let secret, secret.contains("\n") || secret.contains("\r") {
            throw CustomTranslationError.invalidSecret
        }
        let config = validatedConfiguration
        for item in chunk where item.text.count > Self.maximumTextCharacters {
            throw CustomTranslationError.requestTooLarge
        }
        let payloadItems: [[String: Any]] = chunk.map { ["i": $0.index, "t": $0.text] }
        guard let payload = try? JSONSerialization.data(withJSONObject: payloadItems),
              let payloadText = String(data: payload, encoding: .utf8)
        else { throw CustomTranslationError.invalidResponse }
        let userContent = "Translate into \(targetLanguage) the JSON array below. Reply with only a JSON array of objects {\"i\": <index>, \"t\": <translation>} covering every index exactly once, preserving each index.\n\(payloadText)"
        let body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": config.systemPrompt],
                ["role": "user", "content": userContent],
            ],
            "stream": false,
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            throw CustomTranslationError.invalidResponse
        }
        var request = URLRequest(url: config.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.httpBody = httpBody
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let secret {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Parses and strictly validates a chunk reply: a JSON array of
    /// `{"i", "t"}` objects whose indexes are exactly the expected set, each
    /// once, with non-blank translations. Anything else is `invalidResponse`
    /// (or `emptyResult` for a blank translation) instead of a guess.
    static func parseChunkTranslations(from content: String, expectedIndexes: [Int]) throws -> [Int: String] {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let entries = object as? [[String: Any]]
        else { throw CustomTranslationError.invalidResponse }

        var result: [Int: String] = [:]
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard let index = (entry["i"] as? NSNumber)?.intValue,
                  let text = entry["t"] as? String
            else { throw CustomTranslationError.invalidResponse }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw CustomTranslationError.emptyResult }
            guard result[index] == nil else { throw CustomTranslationError.invalidResponse }
            result[index] = value
        }
        guard result.count == expectedIndexes.count,
              Set(result.keys) == Set(expectedIndexes)
        else { throw CustomTranslationError.invalidResponse }
        return result
    }

    /// Extracts `choices[0].message.content`, accepting a plain string or an
    /// array of text parts as some compatible APIs emit.
    static func parseTranslatedText(from data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any]
        else { throw CustomTranslationError.invalidResponse }
        let content: String?
        if let text = message["content"] as? String {
            content = text
        } else if let parts = message["content"] as? [[String: Any]] {
            let joined = parts.compactMap { $0["text"] as? String }.joined()
            content = joined.isEmpty ? nil : joined
        } else {
            content = nil
        }
        guard let content else { throw CustomTranslationError.invalidResponse }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CustomTranslationError.emptyResult }
        return trimmed
    }
}
