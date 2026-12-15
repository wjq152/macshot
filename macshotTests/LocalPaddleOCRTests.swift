import CoreGraphics
import CryptoKit
import Foundation
import XCTest

nonisolated final class LocalPaddleOCRTests: XCTestCase {
    private let token = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899"

    private let nonce = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

    private func proof(for token: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        return HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Builds a health body whose proof is computed for the nonce the client
    /// actually sent, read back from the recorded health request.
    private func healthData(ready: Bool = true, proof: String? = nil,
                            nonce: String? = nil) -> Data {
        let payload = #"{"ready":\#(ready),"proof":"\#(proof ?? self.proof(for: token, nonce: nonce ?? self.proofNonce))"}"#
        return Data(payload.utf8)
    }

    private var proofNonce: String { nonce }

    private func healthStep(proofToken: String? = nil,
                            url: String = LocalPaddleOCR.healthURLString) -> StubTransport.Step {
        StubTransport.Step(data: Data(), url: url, status: 200) { [token] request in
            let sentNonce = request.value(forHTTPHeaderField: LocalPaddleOCR.healthNonceHeader) ?? ""
            let proof = self.proof(for: proofToken ?? token, nonce: sentNonce)
            return Data(#"{"ready":true,"proof":"\#(proof)"}"#.utf8)
        }
    }

    private func ocrData() -> Data {
        Data(#"{"lines":[{"text":"订单已确认","box":[0.1,0.2,0.3,0.1]}]}"#.utf8)
    }

    func testHealthProofMatchesHMACSHA256OfNonce() {
        XCTAssertEqual(LocalPaddleOCR.expectedHealthProof(token: token, nonce: nonce),
                       proof(for: token, nonce: nonce))
        XCTAssertTrue(LocalPaddleOCR.isValidHealthProof(proof(for: token, nonce: nonce), token: token, nonce: nonce))
        XCTAssertFalse(LocalPaddleOCR.isValidHealthProof(proof(for: token, nonce: nonce).uppercased(), token: token, nonce: nonce))
        XCTAssertFalse(LocalPaddleOCR.isValidHealthProof("00", token: token, nonce: nonce))
        // A proof captured for one nonce must not validate for another.
        let otherNonce = "ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100"
        XCTAssertFalse(LocalPaddleOCR.isValidHealthProof(proof(for: token, nonce: nonce), token: token, nonce: otherNonce))
        XCTAssertFalse(LocalPaddleOCR.isValidHealthProof(proof(for: token, nonce: nonce), token: token, nonce: "not-hex"))
    }

    func testHealthNonceIsFreshAndWellFormed() {
        let first = LocalPaddleOCR.makeHealthNonce()
        let second = LocalPaddleOCR.makeHealthNonce()
        XCTAssertTrue(LocalPaddleOCR.isValidHealthNonce(first))
        XCTAssertEqual(first.count, 64)
        XCTAssertNotEqual(first, second)
    }

    func testDecodeHealthRequiresReadyAndMatchingProof() throws {
        let health = try LocalPaddleOCR.decodeHealth(healthData(), token: token, nonce: nonce)
        XCTAssertTrue(health.ready)
        XCTAssertEqual(health.proof, proof(for: token, nonce: nonce))
        XCTAssertThrowsError(try LocalPaddleOCR.decodeHealth(healthData(ready: false), token: token, nonce: nonce))
        XCTAssertThrowsError(try LocalPaddleOCR.decodeHealth(healthData(proof: proof(for: "other-token", nonce: nonce)), token: token, nonce: nonce))
    }

    func testHealthRequestDoesNotCarryAuthorization() {
        let request = LocalPaddleOCR.makeHealthRequest(nonce: nonce)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:18761/health")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: LocalPaddleOCR.healthNonceHeader), nonce)
    }

    func testOCRRequestUsesFixedLoopbackAndBearerToken() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let request = try LocalPaddleOCR.makeOCRRequest(pngData: png, token: token)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:18761/ocr")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(request.httpBody, png)
        XCTAssertEqual(request.timeoutInterval, LocalPaddleOCR.requestTimeout)
    }

    func testOCRRequestRejectsMissingTokenAndOversizedImage() {
        XCTAssertThrowsError(try LocalPaddleOCR.makeOCRRequest(pngData: Data([1]), token: "  "))
        XCTAssertThrowsError(try LocalPaddleOCR.makeOCRRequest(pngData: Data(), token: token))
        let oversized = Data(repeating: 0x41, count: LocalPaddleOCR.maxPNGBytes + 1)
        XCTAssertThrowsError(try LocalPaddleOCR.makeOCRRequest(pngData: oversized, token: token))
    }

    func testDecodeLinesConvertsTopLeftBoxToVisionBottomLeft() throws {
        let lines = try LocalPaddleOCR.decodeLines(ocrData())
        XCTAssertEqual(lines.map(\.text), ["订单已确认"])
        let box = lines[0].boundingBox
        XCTAssertEqual(box.origin.x, 0.1, accuracy: 0.0001)
        XCTAssertEqual(box.origin.y, 0.7, accuracy: 0.0001) // 1 - 0.2 - 0.1
        XCTAssertEqual(box.width, 0.3, accuracy: 0.0001)
        XCTAssertEqual(box.height, 0.1, accuracy: 0.0001)
        // Local lines carry no character boxes, so redaction geometry stays nil.
        XCTAssertNil(lines[0].boundingBox(for: lines[0].text.startIndex..<lines[0].text.endIndex))
    }

    func testDecodeLinesRejectsMalformedBoxAndOversizedResponse() {
        let malformed = Data(#"{"lines":[{"text":"订单已确认","box":[0.1,0.2,0.3]}]}"#.utf8)
        XCTAssertThrowsError(try LocalPaddleOCR.decodeLines(malformed))
        let oversized = Data(repeating: 0x20, count: LocalPaddleOCR.maxResponseBytes + 1)
        XCTAssertThrowsError(try LocalPaddleOCR.decodeLines(oversized))
    }

    func testDecodeLinesClampsOutOfRangeBox() throws {
        let data = Data(#"{"lines":[{"text":"超出边界","box":[0.9,0.95,0.5,0.5]}]}"#.utf8)
        let box = try LocalPaddleOCR.decodeLines(data)[0].boundingBox
        XCTAssertEqual(box.width, 0.1, accuracy: 0.0001)
        XCTAssertEqual(box.height, 0.05, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(Double(box.origin.y), 0)
    }

    func testRoutingOnlyWhenEnabledOptedInAndNoCharacterBoxes() {
        XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(enabled: false, allowLocalOCR: true, includeCharacterBoxes: false))
        XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(enabled: true, allowLocalOCR: false, includeCharacterBoxes: false))
        XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(enabled: true, allowLocalOCR: true, includeCharacterBoxes: true))
        XCTAssertTrue(LocalPaddleOCR.shouldUseLocal(enabled: true, allowLocalOCR: true, includeCharacterBoxes: false))
    }

    @MainActor func testBundledDefaultsAndExplicitOptOut() {
        withDefaults(["useLocalPaddleOCR": nil]) {
            XCTAssertTrue(LocalPaddleOCR.isEnabled(bundled: true))
            XCTAssertFalse(LocalPaddleOCR.isEnabled(bundled: false))
        }
        withDefaults(["useLocalPaddleOCR": false]) {
            XCTAssertFalse(LocalPaddleOCR.isEnabled(bundled: true))
        }
    }

    @MainActor func testRoutingReadsUserDefaultsSwitch() {
        withDefaults(["useLocalPaddleOCR": true]) {
            XCTAssertTrue(LocalPaddleOCR.shouldUseLocal(allowLocalOCR: true, includeCharacterBoxes: false))
            XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(allowLocalOCR: false, includeCharacterBoxes: false))
            XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(allowLocalOCR: true, includeCharacterBoxes: true))
        }
        withDefaults(["useLocalPaddleOCR": false]) {
            XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(allowLocalOCR: true, includeCharacterBoxes: false))
        }
        withDefaults(["useLocalPaddleOCR": nil]) {
            XCTAssertFalse(LocalPaddleOCR.shouldUseLocal(allowLocalOCR: true, includeCharacterBoxes: false))
        }
    }

    func testImageGeometryLimits() {
        XCTAssertTrue(LocalPaddleOCRClient.hasValidImageGeometry(makeImage(width: 800, height: 600)))
        XCTAssertFalse(LocalPaddleOCRClient.hasValidImageGeometry(makeImage(width: 9000, height: 10)))
        XCTAssertFalse(LocalPaddleOCRClient.hasValidImageGeometry(makeImage(width: 5000, height: 5000)))
    }

    func testClientVerifiesHealthWithoutTokenThenPostsWithToken() async throws {
        let transport = StubTransport(responses: [
            healthStep(),
            StubTransport.Step(data: ocrData(), url: LocalPaddleOCR.ocrURLString, status: 200)
        ])
        let client = LocalPaddleOCRClient(transport: transport, cooldown: LocalPaddleOCRCooldown(),
                                          pngEncoder: { _ in Data([0x89, 0x50, 0x4E, 0x47]) },
                                          tokenProvider: { self.token })
        let lines = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
        XCTAssertEqual(lines.map(\.text), ["订单已确认"])
        let requests = transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].url?.absoluteString, LocalPaddleOCR.healthURLString)
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests[1].url?.absoluteString, LocalPaddleOCR.ocrURLString)
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
    }

    func testClientRejectsMismatchedProofBeforePosting() async {
        let transport = StubTransport(responses: [
            healthStep(proofToken: "not-the-token")
        ])
        let client = LocalPaddleOCRClient(transport: transport, cooldown: LocalPaddleOCRCooldown(),
                                          pngEncoder: { _ in Data([1, 2, 3]) },
                                          tokenProvider: { self.token })
        do {
            _ = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
            XCTFail("expected untrustedService")
        } catch let error as LocalPaddleOCRError {
            XCTAssertEqual(error, .untrustedService)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(transport.requests.count, 1, "screenshot must not be posted after a bad proof")
    }

    func testClientRejectsRedirect() async {
        let transport = StubTransport(responses: [
            StubTransport.Step(data: Data(), url: "http://127.0.0.1:18761/elsewhere", status: 302)
        ])
        let client = LocalPaddleOCRClient(transport: transport, cooldown: LocalPaddleOCRCooldown(),
                                          pngEncoder: { _ in Data([1, 2, 3]) },
                                          tokenProvider: { self.token })
        do {
            _ = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
            XCTFail("expected redirected")
        } catch let error as LocalPaddleOCRError {
            XCTAssertEqual(error, .redirected)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testClientRejectsMissingTokenBeforeHealth() async {
        let transport = StubTransport(responses: [])
        let client = LocalPaddleOCRClient(transport: transport, cooldown: LocalPaddleOCRCooldown(),
                                          pngEncoder: { _ in Data([1, 2, 3]) },
                                          tokenProvider: { nil })
        do {
            _ = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
            XCTFail("expected missingToken")
        } catch let error as LocalPaddleOCRError {
            XCTAssertEqual(error, .missingToken)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testClientTreatsEmptyResultAsFallbackSignal() async {
        let transport = StubTransport(responses: [
            healthStep(),
            StubTransport.Step(data: Data(#"{"lines":[]}"#.utf8), url: LocalPaddleOCR.ocrURLString, status: 200)
        ])
        let client = LocalPaddleOCRClient(transport: transport, cooldown: LocalPaddleOCRCooldown(),
                                          pngEncoder: { _ in Data([1, 2, 3]) },
                                          tokenProvider: { self.token })
        do {
            _ = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
            XCTFail("expected emptyResult so the caller falls back to Vision")
        } catch let error as LocalPaddleOCRError {
            XCTAssertEqual(error, .emptyResult)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testClientRejectsFinalURLMismatchEvenOn200() async {
        let transport = StubTransport(responses: [
            healthStep(url: "http://127.0.0.1:18761/health"),
            StubTransport.Step(data: ocrData(), url: "http://evil.example/ocr", status: 200)
        ])
        let client = LocalPaddleOCRClient(transport: transport, cooldown: LocalPaddleOCRCooldown(),
                                          pngEncoder: { _ in Data([1, 2, 3]) },
                                          tokenProvider: { self.token })
        do {
            _ = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
            XCTFail("expected redirected for a mismatched final URL")
        } catch let error as LocalPaddleOCRError {
            XCTAssertEqual(error, .redirected)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testProductionTransportDisablesProxiesCookiesAndCache() {
        let transport = LocalPaddleOCRURLSessionTransport()
        let configuration = transport.sessionConfigurationForTesting
        XCTAssertTrue(configuration.connectionProxyDictionary?.isEmpty ?? false)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCache)
    }

    func testCooldownTripsUntilIntervalElapses() async {
        let cooldown = LocalPaddleOCRCooldown()
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let initiallyCooling = await cooldown.isCoolingDown(now: start)
        XCTAssertFalse(initiallyCooling)
        await cooldown.trip(now: start, interval: 5)
        let during = await cooldown.isCoolingDown(now: start.addingTimeInterval(4))
        XCTAssertTrue(during)
        let after = await cooldown.isCoolingDown(now: start.addingTimeInterval(6))
        XCTAssertFalse(after)
        await cooldown.clear()
        let cleared = await cooldown.isCoolingDown(now: start)
        XCTAssertFalse(cleared)
    }

    func testClientSkipsServiceWhileCoolingDown() async {
        let transport = StubTransport(responses: [])
        let cooldown = LocalPaddleOCRCooldown()
        await cooldown.trip()
        let client = LocalPaddleOCRClient(transport: transport, cooldown: cooldown,
                                          pngEncoder: { _ in Data([1, 2, 3]) },
                                          tokenProvider: { self.token })
        do {
            _ = try await client.recognize(cgImage: makeImage(width: 800, height: 600))
            XCTFail("expected coolingDown")
        } catch let error as LocalPaddleOCRError {
            XCTAssertEqual(error, .coolingDown)
        } catch {
            XCTFail("unexpected error \\(error)")
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testConnectionFailureclassification() {
        let refused = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        XCTAssertTrue(LocalPaddleOCRClient.isConnectionFailure(refused))
        XCTAssertFalse(LocalPaddleOCRClient.isConnectionFailure(LocalPaddleOCRError.untrustedService))
        XCTAssertFalse(LocalPaddleOCRClient.isConnectionFailure(LocalPaddleOCRError.httpStatus(401)))
        XCTAssertFalse(LocalPaddleOCRClient.isConnectionFailure(LocalPaddleOCRError.emptyResult))
    }

    func testSemaphoreAllowsOnlyOneFlight() async {
        let semaphore = LocalPaddleOCRSemaphore()
        let firstAcquire = await semaphore.acquire()
        XCTAssertTrue(firstAcquire)
        let secondAcquire = await semaphore.acquire()
        XCTAssertFalse(secondAcquire)
        await semaphore.release()
        let thirdAcquire = await semaphore.acquire()
        XCTAssertTrue(thirdAcquire)
        await semaphore.release()
    }

    // MARK: - Helpers

    private func makeImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private nonisolated final class StubTransport: LocalPaddleOCRTransport, @unchecked Sendable {
        struct Step {
            let data: Data
            let url: String
            let status: Int
            var makeData: ((URLRequest) -> Data)?

            init(data: Data, url: String, status: Int, makeData: ((URLRequest) -> Data)? = nil) {
                self.data = data
                self.url = url
                self.status = status
                self.makeData = makeData
            }

            func response() -> URLResponse {
                HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            }

            func body(for request: URLRequest) -> Data {
                makeData?(request) ?? data
            }
        }

        private let lock = NSLock()
        private var steps: [Step]
        private(set) var requests: [URLRequest] = []

        init(responses: [Step]) { steps = responses }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let step = lock.withLock { () -> Step? in
                requests.append(request)
                return steps.isEmpty ? nil : steps.removeFirst()
            }
            guard let step else { throw LocalPaddleOCRError.untrustedService }
            return (step.body(for: request), step.response())
        }
    }
}
