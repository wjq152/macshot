import XCTest

/// Deterministic tests for the custom (OpenAI-compatible) translation backend.
/// All network behaviour goes through a fake transport; nothing here touches
/// the network, and the Keychain test uses a throwaway service name.
final class CustomTranslationTests: XCTestCase {

    // MARK: - Fakes & helpers

    nonisolated final class FakeTransport: CustomTranslationTransport {
        var handler: (URLRequest) throws -> (Data, HTTPURLResponse?)
        private(set) var requests: [URLRequest] = []

        init(handler: @escaping (URLRequest) throws -> (Data, HTTPURLResponse?)) {
            self.handler = handler
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse?) {
            requests.append(request)
            return try handler(request)
        }
    }

    struct StubError: LocalizedError {
        var errorDescription: String? { "stub transport failure" }
    }

    func httpResponse(status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api.example.com/v1/chat/completions")!,
                        statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func chatCompletionData(content: String) -> Data {
        let object: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": content]]],
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func makeConfiguration(
        endpoint: String = "https://api.example.com/v1/chat/completions",
        model: String = "gpt-4o-mini",
        systemPrompt: String = CustomTranslationConfiguration.defaultSystemPrompt,
        timeout: Double = 30
    ) -> CustomTranslationConfiguration {
        CustomTranslationConfiguration(endpointString: endpoint, model: model,
                                       systemPrompt: systemPrompt, timeoutSeconds: timeout)
    }

    func makeClient(
        configuration: CustomTranslationConfiguration? = nil,
        secret: String? = "sk-test-secret-1234",
        transport: CustomTranslationTransport
    ) throws -> CustomTranslationClient {
        try CustomTranslationClient(configuration: configuration ?? makeConfiguration(),
                                    secret: secret, transport: transport)
    }

    func bodyObject(_ request: URLRequest) throws -> [String: Any] {
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    /// Parses the indexed payload out of a chunk request body.
    func chunkPayload(_ request: URLRequest) throws -> [[String: Any]] {
        let body = try bodyObject(request)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let user = try XCTUnwrap(messages.last?["content"])
        let jsonText = try XCTUnwrap(user.split(separator: "\n", maxSplits: 1).last.map(String.init))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [[String: Any]])
    }

    /// Answers a chunk request from its own payload: one deterministic
    /// translation per requested index.
    func indexedEchoTransport() -> FakeTransport {
        FakeTransport { request in
            let payload = try self.chunkPayload(request)
            let entries: [[String: Any]] = payload.map { item in
                let index = (item["i"] as? NSNumber)?.intValue ?? -1
                return ["i": index, "t": "译文-\(index)"]
            }
            let content = String(data: try JSONSerialization.data(withJSONObject: entries), encoding: .utf8)!
            return (self.chatCompletionData(content: content), self.httpResponse(status: 200))
        }
    }

    // MARK: - Provider plumbing

    func testCustomProviderRawValueAndPersistence() {
        XCTAssertEqual(TranslationProvider.custom.rawValue, "custom")
        withDefaults(["translationProvider": nil]) {
            XCTAssertEqual(TranslationService.provider, .google, "missing key keeps the Google default")
        }
        withDefaults(["translationProvider": "custom"]) {
            XCTAssertEqual(TranslationService.provider, .custom)
        }
        withDefaults(["translationProvider": "not-a-provider"]) {
            XCTAssertEqual(TranslationService.provider, .google, "unknown raw value falls back to the default")
        }
    }

    func testCustomProviderFailureDoesNotFallBackToGoogle() {
        // Provider is custom and the endpoint is invalid: translateBatch must
        // fail with the custom error. Any fallback to Google would instead
        // reach the network (and likely succeed or fail differently).
        withDefaults([
            "translationProvider": "custom",
            CustomTranslationConfiguration.endpointKey: "not a url",
            CustomTranslationConfiguration.modelKey: "gpt-4o-mini",
        ]) {
            let finished = expectation(description: "custom batch completes")
            var received: Result<[String], Error>?
            TranslationService.translateBatch(texts: ["你好"], targetLang: "en") { result in
                received = result
                finished.fulfill()
            }
            wait(for: [finished], timeout: 5)
            guard case .failure(let error)? = received else {
                return XCTFail("expected failure, got \(String(describing: received))")
            }
            XCTAssertEqual(error as? CustomTranslationError, .invalidEndpoint)
        }
    }

    // MARK: - Configuration validation

    func testValidatedTrimsClampsAndDefaults() throws {
        let low = try makeConfiguration(model: "  gpt-4o-mini  ", systemPrompt: "   ", timeout: 0.5).validated()
        XCTAssertEqual(low.model, "gpt-4o-mini")
        XCTAssertEqual(low.systemPrompt, CustomTranslationConfiguration.defaultSystemPrompt,
                       "a cleared prompt falls back to the default instructions")
        XCTAssertEqual(low.timeoutSeconds, CustomTranslationConfiguration.minimumTimeoutSeconds)

        let high = try makeConfiguration(timeout: 9999).validated()
        XCTAssertEqual(high.timeoutSeconds, CustomTranslationConfiguration.maximumTimeoutSeconds)

        let nan = try makeConfiguration(timeout: .nan).validated()
        XCTAssertEqual(nan.timeoutSeconds, CustomTranslationConfiguration.defaultTimeoutSeconds)
    }

    func testMissingEndpointAndModelAreRejected() {
        XCTAssertThrowsError(try makeConfiguration(endpoint: "   ").validated()) {
            XCTAssertEqual($0 as? CustomTranslationError, .missingEndpoint)
        }
        XCTAssertThrowsError(try makeConfiguration(model: "  ").validated()) {
            XCTAssertEqual($0 as? CustomTranslationError, .missingModel)
        }
    }

    func testInvalidEndpointsAreRejected() {
        for endpoint in [
            "api.example.com/v1/chat/completions",              // no scheme
            "ftp://api.example.com/v1/chat/completions",        // wrong scheme
            "https://user:pass@api.example.com/v1/chat/completions", // embedded credentials
            "https://api.example.com/v1/chat/completions#frag", // fragment
            "https:///v1/chat/completions",                     // no host
            "https://api.example.com/v1/chat/completions?api_key=sk-hidden", // secret in query
            "https://api.example.com/v1/chat/completions?token=sk-hidden",
            "https://api.example.com/v1/chat/completions?access_token=sk-hidden",
            "https://api.example.com/v1/chat/completions?key=sk-hidden",
        ] {
            XCTAssertThrowsError(try makeConfiguration(endpoint: endpoint).validated(), endpoint) {
                XCTAssertEqual($0 as? CustomTranslationError, .invalidEndpoint, endpoint)
            }
        }
        // A non-secret query parameter stays legal.
        XCTAssertNoThrow(try makeConfiguration(endpoint: "https://api.example.com/v1/chat/completions?beta=1").validated())
    }

    func testPlainHTTPIsRejectedExceptForLoopback() throws {
        XCTAssertThrowsError(try makeConfiguration(endpoint: "http://api.example.com/v1/chat/completions").validated()) {
            XCTAssertEqual($0 as? CustomTranslationError, .insecureEndpoint)
        }
        for endpoint in [
            "http://localhost:11434/v1/chat/completions",
            "http://127.0.0.1:11434/v1/chat/completions",
            "http://[::1]:11434/v1/chat/completions",
        ] {
            XCTAssertNoThrow(try makeConfiguration(endpoint: endpoint).validated(), endpoint)
        }
        XCTAssertNoThrow(try makeConfiguration(endpoint: "https://api.example.com/v1/chat/completions").validated())
    }

    func testOversizedFieldsAreRejected() {
        let longEndpoint = "https://" + String(repeating: "a", count: 2100) + ".example.com/v1"
        XCTAssertThrowsError(try makeConfiguration(endpoint: longEndpoint).validated()) {
            XCTAssertEqual($0 as? CustomTranslationError, .endpointTooLong)
        }
        XCTAssertThrowsError(try makeConfiguration(model: String(repeating: "m", count: 300)).validated()) {
            XCTAssertEqual($0 as? CustomTranslationError, .modelTooLong)
        }
        XCTAssertThrowsError(try makeConfiguration(systemPrompt: String(repeating: "p", count: 9000)).validated()) {
            XCTAssertEqual($0 as? CustomTranslationError, .promptTooLong)
        }
    }

    func testIsLocalHostClassification() {
        for host in ["localhost", "127.0.0.1", "127.9.9.9", "::1", "[::1]"] {
            XCTAssertTrue(CustomTranslationConfiguration.isLocalHost(host), host)
        }
        for host in ["api.localhost", "0.0.0.0", "api.example.com", "127.0.0.256", "127.1", "localhost.example.com", "192.168.1.20"] {
            XCTAssertFalse(CustomTranslationConfiguration.isLocalHost(host), host)
        }
    }

    func testConfigurationSaveLoadRoundTrip() throws {
        let suiteName = "CustomTranslationTests-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let fresh = CustomTranslationConfiguration.load(defaults: suite)
        XCTAssertEqual(fresh.endpointString, "")
        XCTAssertEqual(fresh.model, "")
        XCTAssertEqual(fresh.systemPrompt, CustomTranslationConfiguration.defaultSystemPrompt)
        XCTAssertEqual(fresh.timeoutSeconds, CustomTranslationConfiguration.defaultTimeoutSeconds)

        let config = makeConfiguration(endpoint: "https://api.example.com/v1/chat/completions",
                                       model: "deepseek-chat", systemPrompt: " 只输出译文。 ", timeout: 45)
        config.save(defaults: suite)
        XCTAssertEqual(CustomTranslationConfiguration.load(defaults: suite), config)
    }

    func testCacheKeyTracksEndpointAndModel() throws {
        let base = try makeConfiguration().validated()
        let otherModel = try makeConfiguration(model: "other-model").validated()
        let otherEndpoint = try makeConfiguration(endpoint: "https://other.example.com/v1/chat/completions").validated()
        XCTAssertEqual(base.cacheKey, otherModel.cacheKey,
                       "endpoint-only binding: changing the model at the same address reuses the stored key")
        XCTAssertNotEqual(base.cacheKey, otherEndpoint.cacheKey)
        XCTAssertEqual(base.cacheKey, (try makeConfiguration().validated()).cacheKey)
    }

    // MARK: - Request construction

    func testMakeRequestBuildsOpenAICompatiblePost() throws {
        let transport = FakeTransport { _ in (Data(), nil) }
        let client = try makeClient(configuration: makeConfiguration(timeout: 42), transport: transport)
        let request = try client.makeRequest(text: "你好，世界", targetLanguage: "en")

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/chat/completions")
        XCTAssertEqual(request.timeoutInterval, 42)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test-secret-1234")

        let body = try bodyObject(request)
        XCTAssertEqual(body["model"] as? String, "gpt-4o-mini")
        XCTAssertEqual(body["stream"] as? Bool, false)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        XCTAssertEqual(messages[0]["content"], CustomTranslationConfiguration.defaultSystemPrompt)
        XCTAssertEqual(messages[1]["role"], "user")
        XCTAssertTrue((messages[1]["content"] ?? "").contains("en"), "user content names the target language")
        XCTAssertTrue((messages[1]["content"] ?? "").contains("你好，世界"), "user content carries only the text to translate")
    }

    func testMakeRequestOmitsAuthorizationWithoutSecret() throws {
        let transport = FakeTransport { _ in (Data(), nil) }
        let client = try makeClient(secret: nil, transport: transport)
        let request = try client.makeRequest(text: "Hello", targetLanguage: "zh-CN")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testSecretWithLineBreakIsRejected() {
        let transport = FakeTransport { _ in (Data(), nil) }
        XCTAssertThrowsError(try makeClient(secret: "sk-break\r\nen", transport: transport)) {
            XCTAssertEqual($0 as? CustomTranslationError, .invalidSecret)
        }
    }

    // MARK: - Translation behaviour (fake transport)

    func testTranslateSuccessTrimsResult() async throws {
        let transport = FakeTransport { _ in (self.chatCompletionData(content: "  Hello, world!  "), self.httpResponse(status: 200)) }
        let client = try makeClient(transport: transport)
        let result = try await client.translate(text: "你好，世界", targetLanguage: "en")
        XCTAssertEqual(result, "Hello, world!")
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testTranslateBlankTextSkipsRequest() async throws {
        let transport = FakeTransport { _ in (Data(), nil) }
        let client = try makeClient(transport: transport)
        let result = try await client.translate(text: "   ", targetLanguage: "en")
        XCTAssertEqual(result, "   ", "blank input passes through unchanged, matching Google/Apple paths")
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testTranslateHTTPErrorSurfacesStatusWithoutLeakingSecret() async {
        let transport = FakeTransport { _ in (Data("{\"error\":{\"message\":\"bad key\"}}".utf8), self.httpResponse(status: 401)) }
        let client = try? makeClient(transport: transport)
        do {
            _ = try await client?.translate(text: "你好", targetLanguage: "en")
            XCTFail("expected httpStatus error")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .httpStatus(401))
            XCTAssertFalse((error.errorDescription ?? "").contains("sk-test-secret-1234"),
                           "error text must never contain the API key")
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testTranslateRedirectStatusIsRejected() async {
        // The production transport refuses redirects, so a 3xx reaches the
        // client as a non-2xx response and must be an error, not a translation.
        let transport = FakeTransport { _ in (Data(), self.httpResponse(status: 302)) }
        let client = try? makeClient(transport: transport)
        do {
            _ = try await client?.translate(text: "你好", targetLanguage: "en")
            XCTFail("expected httpStatus error for redirect")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .httpStatus(302))
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testTranslateTransportFailureIsWrapped() async {
        let transport = FakeTransport { _ in throw StubError() }
        let client = try? makeClient(transport: transport)
        do {
            _ = try await client?.translate(text: "你好", targetLanguage: "en")
            XCTFail("expected transport error")
        } catch let error as CustomTranslationError {
            guard case .transport(let detail) = error else {
                return XCTFail("expected .transport, got \(error)")
            }
            XCTAssertTrue(detail.contains("stub transport failure"))
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testTranslateOversizedTextIsRejectedBeforeRequest() async {
        let transport = FakeTransport { _ in (Data(), nil) }
        let client = try? makeClient(transport: transport)
        let huge = String(repeating: "字", count: CustomTranslationClient.maximumTextCharacters + 1)
        do {
            _ = try await client?.translate(text: huge, targetLanguage: "en")
            XCTFail("expected requestTooLarge")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .requestTooLarge)
            XCTAssertTrue(transport.requests.isEmpty, "oversized text must not be sent")
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testBatchPreservesOrderAndPassesBlanksThrough() async throws {
        let transport = indexedEchoTransport()
        let client = try makeClient(transport: transport)
        let results = try await client.translateBatch(texts: ["第一", "  ", "第二"], targetLanguage: "en")
        XCTAssertEqual(results, ["译文-0", "  ", "译文-2"])
        XCTAssertEqual(transport.requests.count, 1, "one indexed request covers the whole small batch")
        let payload = try chunkPayload(transport.requests[0])
        XCTAssertEqual(payload.compactMap { ($0["i"] as? NSNumber)?.intValue }, [0, 2],
                       "blank lines are not sent and indexes stay aligned to the caller's array")
    }

    func testBatchSizeLimitsAreEnforced() async {
        let transport = FakeTransport { _ in (Data(), nil) }
        let client = try? makeClient(transport: transport)
        // Total character ceiling still fails fast, before any request.
        let tooLong = [String(repeating: "字", count: CustomTranslationClient.maximumBatchCharacters + 1)]
        do {
            _ = try await client?.translateBatch(texts: tooLong, targetLanguage: "en")
            XCTFail("expected requestTooLarge")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .requestTooLarge)
            XCTAssertTrue(transport.requests.isEmpty)
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
        // Line-count ceiling is only a fast-fail guard far above real batches.
        let tooMany = Array(repeating: "你好", count: CustomTranslationClient.maximumBatchCount + 1)
        do {
            _ = try await client?.translateBatch(texts: tooMany, targetLanguage: "en")
            XCTFail("expected requestTooLarge")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .requestTooLarge)
            XCTAssertTrue(transport.requests.isEmpty)
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testBatchOverSixtyFourLinesSucceedsWithBoundedRequests() async throws {
        // 150 lines used to be rejected outright (> 64). Now they cost
        // ceil(150 / 20) = 8 chunk requests, aligned by index.
        let lines = (0..<150).map { "第\($0)行订单状态" }
        let transport = indexedEchoTransport()
        let client = try makeClient(transport: transport)
        let results = try await client.translateBatch(texts: lines, targetLanguage: "en")
        XCTAssertEqual(results.count, 150)
        XCTAssertEqual(results[0], "译文-0")
        XCTAssertEqual(results[64], "译文-64", "line 65 is translated, not rejected")
        XCTAssertEqual(results[149], "译文-149")
        XCTAssertEqual(transport.requests.count, 8, "150 lines fit in ceil(150/20) chunk requests")
    }

    func testChunkSplittingRespectsLineAndCharacterCaps() {
        let many = (0..<45).map { "行\($0)" }
        let chunks = CustomTranslationClient.chunks(of: many)
        XCTAssertEqual(chunks.map(\.count), [20, 20, 5])
        XCTAssertEqual(chunks.flatMap { $0.map(\.index) }, Array(0..<45))

        let longLine = String(repeating: "字", count: 5_000)
        let charChunks = CustomTranslationClient.chunks(of: [longLine, longLine, longLine])
        XCTAssertEqual(charChunks.map(\.count), [1, 1, 1])

        let sparse = CustomTranslationClient.chunks(of: ["甲", " ", "乙", "", "丙"])
        XCTAssertEqual(sparse.count, 1)
        XCTAssertEqual(sparse[0].map(\.index), [0, 2, 4])
    }

    func testChunkReplyMustAlignWithRequestedIndexes() async throws {
        let cases: [(String, String)] = [
            ("missing index", "[{\"i\":0,\"t\":\"一\"}]"),
            ("duplicated index", "[{\"i\":0,\"t\":\"一\"},{\"i\":0,\"t\":\"重复\"},{\"i\":1,\"t\":\"二\"}]"),
            ("unknown index", "[{\"i\":0,\"t\":\"一\"},{\"i\":9,\"t\":\"九\"}]"),
            ("not json", "这不是JSON"),
            ("plain text reply", "一\n二"),
        ]
        for (name, content) in cases {
            let transport = FakeTransport { _ in (self.chatCompletionData(content: content), self.httpResponse(status: 200)) }
            let client = try makeClient(transport: transport)
            do {
                _ = try await client.translateBatch(texts: ["第一", "第二"], targetLanguage: "en")
                XCTFail("\(name): expected invalidResponse")
            } catch let error as CustomTranslationError {
                XCTAssertEqual(error, .invalidResponse, name)
            }
        }
        let blankTransport = FakeTransport { _ in
            (self.chatCompletionData(content: "[{\"i\":0,\"t\":\"一\"},{\"i\":1,\"t\":\"  \"}]"), self.httpResponse(status: 200))
        }
        let blankClient = try makeClient(transport: blankTransport)
        do {
            _ = try await blankClient.translateBatch(texts: ["第一", "第二"], targetLanguage: "en")
            XCTFail("expected emptyResult")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .emptyResult)
        }
        // Replies may arrive out of order; indexes, not positions, decide.
        let shuffled = FakeTransport { _ in
            (self.chatCompletionData(content: "[{\"i\":1,\"t\":\"Second\"},{\"i\":0,\"t\":\"First\"}]"), self.httpResponse(status: 200))
        }
        let shuffledClient = try makeClient(transport: shuffled)
        let result = try await shuffledClient.translateBatch(texts: ["第一行", "第二行"], targetLanguage: "en")
        XCTAssertEqual(result, ["First", "Second"])
    }

    func testBatchFailureAbortsWithThatError() async {
        let transport = FakeTransport { _ in (Data(), self.httpResponse(status: 500)) }
        let client = try? makeClient(transport: transport)
        do {
            _ = try await client?.translateBatch(texts: ["你好", "世界"], targetLanguage: "en")
            XCTFail("expected httpStatus error")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .httpStatus(500))
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testBatchBudgetScalesWithLinesButIsCapped() {
        // One line gets at least the per-request timeout.
        XCTAssertEqual(CustomTranslationClient.batchBudgetSeconds(nonBlankCount: 1, perRequestTimeout: 30), 30)
        // Small per-request timeouts still leave room per line.
        XCTAssertEqual(CustomTranslationClient.batchBudgetSeconds(nonBlankCount: 3, perRequestTimeout: 0.5),
                       2 * 3)
        // The historical blow-up case: 64 lines x 30s must not stay 1920s.
        XCTAssertEqual(CustomTranslationClient.batchBudgetSeconds(nonBlankCount: 64, perRequestTimeout: 30),
                       CustomTranslationClient.maximumBatchTimeoutSeconds)
        XCTAssertLessThanOrEqual(CustomTranslationClient.batchBudgetSeconds(nonBlankCount: 64, perRequestTimeout: 120),
                                 CustomTranslationClient.maximumBatchTimeoutSeconds)
    }

    func testBatchTimeoutCancelsSlowLinesInsteadOfWaitingForAll() async throws {
        struct SlowTransport: CustomTranslationTransport {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse?) {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return (Data(), nil)
            }
        }
        let client = try makeClient(transport: SlowTransport())
        do {
            _ = try await client.translateBatch(texts: ["订单已确认"], targetLanguage: "en", budgetLimit: 0.1)
            XCTFail("The translation should time out")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .batchTimeout)
        }
    }

    func testOversizedResponseIsRejected() async {
        let oversized = Data(repeating: 0x61, count: customTranslationMaximumResponseBytes + 1)
        let transport = FakeTransport { _ in (oversized, self.httpResponse(status: 200)) }
        let client = try? makeClient(transport: transport)
        do {
            _ = try await client?.translate(text: "你好", targetLanguage: "en")
            XCTFail("expected responseTooLarge")
        } catch let error as CustomTranslationError {
            XCTAssertEqual(error, .responseTooLarge)
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    // MARK: - Response parsing

    func testParseAcceptsStringAndPartsContent() throws {
        XCTAssertEqual(try CustomTranslationClient.parseTranslatedText(from: chatCompletionData(content: "你好")), "你好")
        let parts: [String: Any] = [
            "choices": [["message": ["content": [
                ["type": "text", "text": "Hel"],
                ["type": "text", "text": "lo"],
            ]]]],
        ]
        let partsData = try JSONSerialization.data(withJSONObject: parts)
        XCTAssertEqual(try CustomTranslationClient.parseTranslatedText(from: partsData), "Hello")
    }

    func testParseRejectsMalformedResponses() {
        let cases: [(String, Data)] = [
            ("not json", Data("garbage".utf8)),
            ("empty choices", Data(#"{"choices":[]}"#.utf8)),
            ("no message", Data(#"{"choices":[{}]}"#.utf8)),
            ("numeric content", Data(#"{"choices":[{"message":{"content":42}}]}"#.utf8)),
            ("error-shaped body", Data(#"{"error":{"message":"nope"}}"#.utf8)),
        ]
        for (name, data) in cases {
            XCTAssertThrowsError(try CustomTranslationClient.parseTranslatedText(from: data), name) {
                XCTAssertEqual($0 as? CustomTranslationError, .invalidResponse, name)
            }
        }
        XCTAssertThrowsError(try CustomTranslationClient.parseTranslatedText(from: chatCompletionData(content: "  \n "))) {
            XCTAssertEqual($0 as? CustomTranslationError, .emptyResult)
        }
    }

    // MARK: - Keychain store

    func testSecretNormalization() {
        XCTAssertEqual(CustomTranslationKeychainStore.normalizedSecret("  sk-abc  "), "sk-abc")
        XCTAssertNil(CustomTranslationKeychainStore.normalizedSecret("   "))
        XCTAssertNil(CustomTranslationKeychainStore.normalizedSecret("sk-a\nsk-b"))
        XCTAssertNil(CustomTranslationKeychainStore.normalizedSecret("sk-a\rsk-b"))
        XCTAssertTrue(CustomTranslationKeychainStore.isValidSecret(""))
        XCTAssertTrue(CustomTranslationKeychainStore.isValidSecret("sk-abc"))
        XCTAssertFalse(CustomTranslationKeychainStore.isValidSecret("sk-a\nb"))
    }

    func testKeychainStoreRoundTripAndEndpointBinding() throws {
        let store = CustomTranslationKeychainStore(service: "com.sw33tlie.macshot.tests.\(UUID().uuidString)",
                                                   account: "apiKey")
        defer { try? store.delete() }
        try store.delete()
        XCTAssertFalse(store.hasStoredSecret)
        XCTAssertNil(try store.loadSecret(forConfigurationKey: "endpoint-a"))

        // Single write binds secret + endpoint together.
        try store.save(secret: "  sk-roundtrip-42  ", forConfigurationKey: "endpoint-a")
        XCTAssertTrue(store.hasStoredSecret)
        XCTAssertEqual(try store.loadSecret(forConfigurationKey: "endpoint-a"), "sk-roundtrip-42",
                       "surrounding whitespace is trimmed")

        // Same endpoint (model change keeps cacheKey): still served. A
        // different endpoint never receives this key.
        XCTAssertEqual(try store.loadSecret(forConfigurationKey: "endpoint-a"), "sk-roundtrip-42")
        XCTAssertNil(try store.loadSecret(forConfigurationKey: "endpoint-b"))

        // Re-binding to endpoint-b replaces the single item in one write.
        try store.save(secret: "sk-second-7", forConfigurationKey: "endpoint-b")
        XCTAssertNil(try store.loadSecret(forConfigurationKey: "endpoint-a"))
        XCTAssertEqual(try store.loadSecret(forConfigurationKey: "endpoint-b"), "sk-second-7")

        // Saving an empty secret clears the item.
        try store.save(secret: "   ", forConfigurationKey: "endpoint-b")
        XCTAssertFalse(store.hasStoredSecret)
        XCTAssertNil(try store.loadSecret(forConfigurationKey: "endpoint-b"))
    }

    func testKeychainRefusesUnboundRawItem() throws {
        // Hand-write a bare secret (no envelope/binding) into the same slot:
        // the bound loader must treat it as absent, never return it.
        let service = "com.sw33tlie.macshot.tests.\(UUID().uuidString)"
        var addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "apiKey",
            kSecValueData as String: Data("sk-raw-unbound".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        addQuery[kSecValueData as String] = Data("sk-raw-unbound".utf8) // keep dict typed for cleanup below
        let store = CustomTranslationKeychainStore(service: service, account: "apiKey")
        defer { try? store.delete() }
        XCTAssertEqual(addStatus, errSecSuccess)
        XCTAssertNil(try store.loadSecret(forConfigurationKey: "endpoint-a"),
                     "an unbound item must never be returned")
    }

    func testKeychainDeleteClearsItem() throws {
        let store = CustomTranslationKeychainStore(service: "com.sw33tlie.macshot.tests.\(UUID().uuidString)",
                                                   account: "apiKey")
        try store.delete()
        defer { try? store.delete() }
        try store.save(secret: "sk-delete-me-1", forConfigurationKey: "endpoint-a")
        XCTAssertTrue(store.hasStoredSecret)
        try store.delete()
        XCTAssertFalse(store.hasStoredSecret)
        XCTAssertNil(try store.loadSecret(forConfigurationKey: "endpoint-a"))
        XCTAssertNoThrow(try store.delete(), "deleting twice is a no-op")
    }

    // MARK: - Error copy

    func testEveryErrorDescribesItselfWithoutSecrets() {
        let errors: [CustomTranslationError] = [
            .missingEndpoint, .invalidEndpoint, .insecureEndpoint, .endpointTooLong,
            .missingModel, .modelTooLong, .promptTooLong, .invalidSecret,
            .keychain(-25308), .transport("connection dropped"), .httpStatus(429),
            .invalidResponse, .emptyResult, .requestTooLarge, .responseTooLarge, .batchTimeout, .cancelled,
        ]
        for error in errors {
            let description = error.errorDescription ?? ""
            XCTAssertFalse(description.isEmpty, "\(error) must explain itself to the user")
        }
        XCTAssertTrue((CustomTranslationError.insecureEndpoint.errorDescription ?? "").contains("HTTPS"))
        XCTAssertTrue((CustomTranslationError.httpStatus(401).errorDescription ?? "").contains("401"))
    }
}
