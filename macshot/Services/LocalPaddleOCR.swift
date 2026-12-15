import CryptoKit
import Foundation
import ImageIO

/// Fixed loopback endpoint for the personal local OCR service.
///
/// The address is never taken from settings or server input. The client first
/// asks `/health` without the pairing token, sending a fresh random nonce,
/// and verifies HMAC-SHA256(token, nonce) locally before sending a screenshot.
/// That stops an
/// unrelated process already listening on this port from receiving captures
/// merely because a token happens to be configured. The subsequent POST still
/// carries the Bearer token because the service requires it as authorization.
nonisolated enum LocalPaddleOCR {
    static let baseURLString = "http://127.0.0.1:18761"
    static let healthURLString = "\(baseURLString)/health"
    static let ocrURLString = "\(baseURLString)/ocr"

    static let enabledDefaultsKey = "useLocalPaddleOCR"

    /// 16MP mirrors the service-side PNG guard and keeps a single request
    /// bounded before any bytes leave the process.
    static let maxPixelCount = 16_000_000
    static let maxDimension = 8192
    static let maxPNGBytes = 32 * 1024 * 1024
    static let maxResponseBytes = 1024 * 1024
    static let maxLines = 512
    static let maxConcurrentRequests = 1
    static let requestTimeout: TimeInterval = 10
    static let healthTimeout: TimeInterval = 2
    /// Header carrying the per-request health nonce.
    static let healthNonceHeader = "X-Local-OCR-Nonce"
    /// 32 random bytes, hex encoded, so a captured proof cannot be replayed.
    static let healthNonceByteCount = 32
    /// After a connection-level failure, new local attempts wait this long
    /// before touching the loopback service again. Vision still runs meanwhile.
    static let failureCooldown: TimeInterval = 5

    /// Unbundled builds keep the original opt-in external service. A saved
    /// choice always wins, including when the user explicitly disabled OCR.
    static func isEnabled(defaults: UserDefaults = .standard,
                          bundled: Bool = EmbeddedOCRWorker.isBundled) -> Bool {
        guard defaults.object(forKey: enabledDefaultsKey) != nil else { return bundled }
        return defaults.bool(forKey: enabledDefaultsKey)
    }

    /// Pure routing decision, kept separate from UserDefaults so tests and the
    /// fallback path can pin it down without a server.
    ///
    /// Local OCR is opt-in per call. Annotation/pin OCR and redaction always
    /// stay on Vision, including the character-box path in AutoRedactor.
    static func shouldUseLocal(enabled: Bool, allowLocalOCR: Bool,
                               includeCharacterBoxes: Bool) -> Bool {
        enabled && allowLocalOCR && !includeCharacterBoxes
    }

    static func shouldUseLocal(allowLocalOCR: Bool, includeCharacterBoxes: Bool,
                               defaults: UserDefaults = .standard) -> Bool {
        shouldUseLocal(enabled: isEnabled(defaults: defaults),
                       allowLocalOCR: allowLocalOCR,
                       includeCharacterBoxes: includeCharacterBoxes)
    }

    static func makeHealthNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: healthNonceByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            // Internal callers treat a failed nonce as a failed health check
            // and fall back to Vision; never reuse a predictable value.
            return ""
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isValidHealthNonce(_ nonce: String) -> Bool {
        nonce.count == healthNonceByteCount * 2
            && nonce.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func expectedHealthProof(token: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        return HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func isValidHealthProof(_ proof: String, token: String, nonce: String) -> Bool {
        guard isValidHealthNonce(nonce) else { return false }
        let expected = expectedHealthProof(token: token, nonce: nonce)
        guard proof.count == expected.count,
              proof.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            return false
        }
        var difference: UInt8 = 0
        for (lhs, rhs) in zip(Data(proof.utf8), Data(expected.utf8)) {
            difference |= lhs ^ rhs
        }
        return difference == 0
    }

    static func decodeHealth(_ data: Data, token: String, nonce: String) throws -> LocalPaddleOCRHealth {
        guard data.count <= maxResponseBytes else { throw LocalPaddleOCRError.responseTooLarge }
        let health = try LocalPaddleOCRHealth.decode(data)
        guard health.ready, isValidHealthProof(health.proof, token: token, nonce: nonce) else {
            throw LocalPaddleOCRError.untrustedService
        }
        return health
    }

    static func decodeLines(_ data: Data) throws -> [OCRTextObservation] {
        guard data.count <= maxResponseBytes else { throw LocalPaddleOCRError.responseTooLarge }
        let response = try LocalPaddleOCRResponse.decode(data)
        guard response.lines.count <= maxLines else { throw LocalPaddleOCRError.tooManyLines }
        return response.lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { OCRTextObservation(text: $0.text, boundingBox: $0.visionBoundingBox) }
    }

    static func makeHealthRequest(nonce: String = makeHealthNonce(),
                                  timeout: TimeInterval = healthTimeout) -> URLRequest {
        var request = URLRequest(url: URL(string: healthURLString)!, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(nonce, forHTTPHeaderField: healthNonceHeader)
        // Deliberately no Authorization header here: the token never leaves
        // the app during the trust check. The fresh nonce makes the returned
        // HMAC single-use, so a captured health response cannot be replayed
        // against a later request.
        return request
    }

    static func makeOCRRequest(pngData: Data, token: String,
                               timeout: TimeInterval = requestTimeout) throws -> URLRequest {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalPaddleOCRError.missingToken
        }
        guard !pngData.isEmpty, pngData.count <= maxPNGBytes else {
            throw LocalPaddleOCRError.imageTooLarge
        }
        var request = URLRequest(url: URL(string: ocrURLString)!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("image/png", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(pngData.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = pngData
        return request
    }
}

nonisolated struct LocalPaddleOCRHealth: Equatable, Sendable {
    let ready: Bool
    let proof: String

    static func decode(_ data: Data) throws -> LocalPaddleOCRHealth {
        try JSONDecoder().decode(Wire.self, from: data).value
    }

    private struct Wire: Decodable {
        let ready: Bool
        let proof: String
        var value: LocalPaddleOCRHealth { LocalPaddleOCRHealth(ready: ready, proof: proof) }
    }
}

nonisolated struct LocalPaddleOCRResponse: Equatable, Sendable {
    let lines: [Line]

    struct Line: Equatable, Sendable {
        let text: String
        /// [x, y, width, height], normalized, top-left origin.
        let box: [Double]

        /// Vision uses a bottom-left origin, so flip Y for the shared
        /// bounding-box contract used by translation overlays and OCR tools.
        var visionBoundingBox: CGRect {
            let x = min(max(box[0], 0), 1)
            let y = min(max(box[1], 0), 1)
            let width = min(max(box[2], 0), 1 - x)
            let height = min(max(box[3], 0), 1 - y)
            return CGRect(x: x, y: 1 - y - height, width: width, height: height)
        }
    }

    static func decode(_ data: Data) throws -> LocalPaddleOCRResponse {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        return LocalPaddleOCRResponse(lines: wire.lines.map { Line(text: $0.text, box: $0.box) })
    }

    private struct Wire: Decodable {
        let lines: [WireLine]

        struct WireLine: Decodable {
            let text: String
            let box: [Double]

            enum CodingKeys: String, CodingKey { case text, box }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                text = try container.decode(String.self, forKey: .text)
                box = try container.decode([Double].self, forKey: .box)
                guard box.count == 4, box.allSatisfy({ $0.isFinite }) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .box, in: container,
                        debugDescription: "box must contain four finite numbers")
                }
            }
        }
    }
}

nonisolated enum LocalPaddleOCRError: Error, Equatable, Sendable {
    case missingToken
    case imageTooLarge
    case responseTooLarge
    case tooManyLines
    case untrustedService
    case busy
    case redirected
    case emptyResult
    case coolingDown
    case httpStatus(Int)

}

extension LocalPaddleOCRError: LocalizedError {
    nonisolated var errorDescription: String? {
        switch self {
        case .missingToken: return "Local OCR pairing token is not configured."
        case .imageTooLarge: return "Image is too large for local OCR."
        case .responseTooLarge: return "Local OCR response is too large."
        case .tooManyLines: return "Local OCR returned too many lines."
        case .untrustedService: return "Local OCR service identity check failed."
        case .busy: return "Local OCR is busy."
        case .redirected: return "Local OCR service attempted a redirect."
        case .emptyResult: return "Local OCR returned no text."
        case .coolingDown: return "Local OCR is cooling down after a connection failure."
        case .httpStatus(let code): return "Local OCR service returned HTTP \(code)."
        }
    }
}

/// Transport seam for unit tests. Production uses URLSession with redirects
/// rejected; tests inject canned bytes and never touch the network.
nonisolated protocol LocalPaddleOCRTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, URLResponse)
}

nonisolated final class LocalPaddleOCRURLSessionTransport: LocalPaddleOCRTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = LocalPaddleOCR.requestTimeout
        configuration.timeoutIntervalForResource = LocalPaddleOCR.requestTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        // Never honor a system HTTP/SOCKS proxy: 127.0.0.1 must stay on the loopback interface.
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: CustomTranslationRedirectBlocker(), delegateQueue: nil)
    }

    var sessionConfigurationForTesting: URLSessionConfiguration { session.configuration }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < LocalPaddleOCR.maxResponseBytes else { throw LocalPaddleOCRError.responseTooLarge }
            data.append(byte)
        }
        return (data, response)
    }
}

/// One-in-flight gate. The personal service is single-worker; queueing more
/// work here would only hide latency. When busy, callers fall back to Vision.
actor LocalPaddleOCRSemaphore {
    private var active = 0

    func acquire() -> Bool {
        guard active < LocalPaddleOCR.maxConcurrentRequests else { return false }
        active += 1
        return true
    }

    func release() {
        active = max(0, active - 1)
    }
}

/// Brief backoff after connection-level failures so a dead or hostile
/// loopback listener is not hammered on every OCR action. Vision is
/// unaffected: the caller falls back immediately while this cools down.
actor LocalPaddleOCRCooldown {
    private var blockedUntil: Date?

    static let shared = LocalPaddleOCRCooldown()

    func isCoolingDown(now: Date = Date()) -> Bool {
        guard let blockedUntil else { return false }
        return now < blockedUntil
    }

    func trip(now: Date = Date(), interval: TimeInterval = LocalPaddleOCR.failureCooldown) {
        blockedUntil = now.addingTimeInterval(interval)
    }

    func clear() {
        blockedUntil = nil
    }
}

nonisolated final class LocalPaddleOCRClient: Sendable {
    static let shared = LocalPaddleOCRClient(embedded: EmbeddedOCRWorker.isBundled ? .shared : nil)
    private let embedded: EmbeddedOCRWorker?

    private let transport: LocalPaddleOCRTransport
    private let pngEncoder: @Sendable (CGImage) -> Data?
    private let tokenProvider: @Sendable () -> String?
    private let semaphore = LocalPaddleOCRSemaphore()
    private let cooldown: LocalPaddleOCRCooldown

    init(embedded: EmbeddedOCRWorker? = nil,
         transport: LocalPaddleOCRTransport = LocalPaddleOCRURLSessionTransport(),
         cooldown: LocalPaddleOCRCooldown = .shared,
         pngEncoder: @escaping @Sendable (CGImage) -> Data? = { image in
             ImageEncoder.encodeWithCGImageDestination(cgImage: image, type: "public.png", lossyQuality: nil)
         },
         tokenProvider: @escaping @Sendable () -> String? = {
             try? LocalOCRPairing.load()
         }) {
        self.embedded = embedded
        self.transport = transport
        self.cooldown = cooldown
        self.pngEncoder = pngEncoder
        self.tokenProvider = tokenProvider
    }

    func recognize(cgImage: CGImage) async throws -> [OCRTextObservation] {
        guard Self.hasValidImageGeometry(cgImage) else { throw LocalPaddleOCRError.imageTooLarge }
        guard await semaphore.acquire() else { throw LocalPaddleOCRError.busy }
        if await cooldown.isCoolingDown() {
            await semaphore.release()
            throw LocalPaddleOCRError.coolingDown
        }
        do {
            // A bundled build never connects to the legacy loopback endpoint.
            var token: String?
            if embedded == nil {
                guard let key = tokenProvider(),
                      !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw LocalPaddleOCRError.missingToken
                }
                _ = try await verifyHealth(token: key, nonce: LocalPaddleOCR.makeHealthNonce())
                token = key
            }
            guard let pngData = pngEncoder(cgImage) else { throw LocalPaddleOCRError.imageTooLarge }
            guard pngData.count <= LocalPaddleOCR.maxPNGBytes else { throw LocalPaddleOCRError.imageTooLarge }
            let data: Data
            if let embedded {
                data = try await embedded.recognize(png: pngData)
            } else if let token {
                let request = try LocalPaddleOCR.makeOCRRequest(pngData: pngData, token: token)
                let reply = try await transport.send(request)
                try Self.validateResponse(reply.1, expectedURLString: LocalPaddleOCR.ocrURLString)
                data = reply.0
            } else {
                throw LocalPaddleOCRError.missingToken
            }
            let lines = try LocalPaddleOCR.decodeLines(data)
            guard !lines.isEmpty else { throw LocalPaddleOCRError.emptyResult }
            await cooldown.clear()
            await semaphore.release()
            return lines
        } catch {
            if Self.isConnectionFailure(error) {
                await cooldown.trip()
            }
            await semaphore.release()
            throw error
        }
    }

    private func verifyHealth(token: String, nonce: String) async throws {
        let request = LocalPaddleOCR.makeHealthRequest(nonce: nonce)
        let (data, response) = try await transport.send(request)
        try Self.validateResponse(response, expectedURLString: LocalPaddleOCR.healthURLString)
        _ = try LocalPaddleOCR.decodeHealth(data, token: token, nonce: nonce)
    }

    /// Only transport-level failures trip the cooldown. A wrong proof, a
    /// redirect, or an HTTP error page is a trust/policy failure: cooling
    /// down would just delay the inevitable fallback, and a successful
    /// health check already proves reachability.
    static func isConnectionFailure(_ error: Error) -> Bool {
        if let local = error as? LocalPaddleOCRError {
            switch local {
            case .missingToken, .imageTooLarge, .responseTooLarge, .tooManyLines,
                 .untrustedService, .busy, .redirected, .emptyResult, .coolingDown,
                 .httpStatus:
                return false
            }
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }

    private static func validate(response: URLResponse, maxBytes: Int) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LocalPaddleOCRError.untrustedService
        }
        guard (300..<400).contains(http.statusCode) == false else {
            throw LocalPaddleOCRError.redirected
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LocalPaddleOCRError.httpStatus(http.statusCode)
        }
        if http.expectedContentLength > maxBytes {
            throw LocalPaddleOCRError.responseTooLarge
        }
    }

    /// Redirects are rejected twice: the URLSession delegate cancels them,
    /// and a manually followed/injected redirect still fails here before the
    /// body is trusted.
    static func validateResponse(_ response: URLResponse, expectedURLString: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LocalPaddleOCRError.untrustedService
        }
        if let url = http.url, url.absoluteString != expectedURLString {
            throw LocalPaddleOCRError.redirected
        }
        try validate(response: response, maxBytes: LocalPaddleOCR.maxResponseBytes)
    }

    static func hasValidImageGeometry(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0,
              image.width <= LocalPaddleOCR.maxDimension,
              image.height <= LocalPaddleOCR.maxDimension else { return false }
        let pixels = Int64(image.width) * Int64(image.height)
        return pixels <= Int64(LocalPaddleOCR.maxPixelCount)
    }
}
