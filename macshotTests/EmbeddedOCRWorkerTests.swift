import Foundation
import XCTest

nonisolated final class EmbeddedOCRWorkerTests: XCTestCase {

    // MARK: - Helpers

    private func makeWorker(timeout: TimeInterval = 2, cooldown: TimeInterval = 0.5) -> EmbeddedOCRWorker {
        EmbeddedOCRWorker(startupTimeout: timeout, recognitionTimeout: timeout, failureCooldown: cooldown)
    }

    private func fakePNG(width: Int = 320, height: Int = 48) -> Data {
        // Real PNG signature plus a small payload. The worker treats the input
        // as opaque bytes, so an actual image is unnecessary here.
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.append(Data(repeating: 0xAB, count: 256))
        _ = (width, height)
        return data
    }

    private func scriptURL(_ name: String, body: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmbeddedOCRWorkerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Bundled detection

    func testIsBundledReflectsExecutablePresence() {
        // In the test host bundle LocalOCR is not copied in, so the worker
        // must report not-bundled instead of crashing.
        XCTAssertEqual(EmbeddedOCRWorker.isBundled,
                       EmbeddedOCRWorker.executableURL.map { FileManager.default.isExecutableFile(atPath: $0.path) } ?? false)
    }

    // MARK: - Framing

    func testRequestFramingIsBigEndianLengthPlusPNG() async throws {
        let png = fakePNG()
        let echo = try scriptURL("echo-worker", body: """
        #!/usr/bin/env python3
        import sys
        sys.stdout.write("READY\\n"); sys.stdout.flush()
        head = sys.stdin.buffer.read(4)
        n = int.from_bytes(head, "big")
        body = sys.stdin.buffer.read(n)
        sys.stdout.write('{"lines":[{"text":"\\u8ba2\\u5355","bytes":%d}]}\\n' % n); sys.stdout.flush()
        """)
        let worker = EmbeddedOCRWorker(executableURL: echo, startupTimeout: 5, recognitionTimeout: 5, failureCooldown: 0.2)
        let data = try await worker.recognize(png: png)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("订单"), text)
        XCTAssertTrue(text.contains("\"bytes\":\(png.count)"), text)
        worker.stop()
    }

    // MARK: - Failure paths

    func testMissingExecutableReportsNotBundledAndCoolsDown() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-local-ocr-\(UUID().uuidString)")
        let worker = EmbeddedOCRWorker(executableURL: missing, startupTimeout: 1, recognitionTimeout: 1, failureCooldown: 2)
        do {
            _ = try await worker.recognize(png: fakePNG())
            XCTFail("expected failure for missing executable")
        } catch let error as EmbeddedOCRWorker.Error {
            XCTAssertEqual(error, .notBundled)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        // The second call inside the cooldown window must also fail fast.
        do {
            _ = try await worker.recognize(png: fakePNG())
            XCTFail("expected cooldown failure")
        } catch let error as EmbeddedOCRWorker.Error {
            XCTAssertEqual(error, .coolingDown)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        worker.stop()
    }

    func testOversizedPNGRejectedBeforeLaunch() async {
        let worker = EmbeddedOCRWorker(executableURL: URL(fileURLWithPath: "/bin/true"),
                                       startupTimeout: 1, recognitionTimeout: 1, failureCooldown: 0.2)
        let oversized = Data(repeating: 0xAB, count: EmbeddedOCRWorker.maxPNGBytes + 1)
        do {
            _ = try await worker.recognize(png: oversized)
            XCTFail("expected oversized rejection")
        } catch let error as EmbeddedOCRWorker.Error {
            XCTAssertEqual(error, .recognitionFailed("PNG is empty or larger than \(EmbeddedOCRWorker.maxPNGBytes) bytes"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        worker.stop()
    }

    func testGarbageResponseIsRejectedAndChildRecycled() async throws {
        let garbage = try scriptURL("garbage-worker", body: """
        #!/usr/bin/env python3
        import sys
        sys.stdout.write("READY\\n"); sys.stdout.flush()
        head = sys.stdin.buffer.read(4)
        sys.stdin.buffer.read(int.from_bytes(head, "big"))
        sys.stdout.write("not json at all\\n"); sys.stdout.flush()
        """)
        let worker = EmbeddedOCRWorker(executableURL: garbage, startupTimeout: 5, recognitionTimeout: 5, failureCooldown: 0.2)
        do {
            _ = try await worker.recognize(png: fakePNG())
            XCTFail("expected invalid response")
        } catch let error as EmbeddedOCRWorker.Error {
            XCTAssertEqual(error, .invalidResponse)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        worker.stop()
    }

    // MARK: - Warm-up / stop idempotence

    func testWarmUpAndStopAreIdempotentWithoutBundle() {
        let worker = makeWorker()
        worker.warmUp()
        worker.warmUp()
        worker.stop()
        worker.stop()
        worker.warmUp()
        worker.stop()
    }

    func testBlockedWriteTimesOutAfterWarmUp() async throws {
        let stalled = try scriptURL("stall", body: """
        #!/bin/sh
        echo READY
        exec /bin/sleep 10
        """)
        let worker = EmbeddedOCRWorker(executableURL: stalled, recognitionTimeout: 0.2)
        worker.warmUp()
        do {
            _ = try await worker.recognize(png: Data(repeating: 1, count: 2_000_000))
            XCTFail("Blocked write should time out")
        } catch EmbeddedOCRWorker.Error.timedOut {}
        worker.stop()
    }

    func testCancelDuringStartup() async throws {
        let stalled = try scriptURL("stall", body: "#!/bin/sh\nexec /bin/sleep 10\n")
        let worker = EmbeddedOCRWorker(executableURL: stalled)
        let task = Task { try await worker.recognize(png: self.fakePNG()) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled request succeeded")
        } catch is CancellationError {}
        worker.stop()
    }

    func testStopDuringRequestRejectsLateCaptureUntilEnabled() async throws {
        let url = try scriptURL("blocked-order", body: "#!/bin/sh\ntrap '' TERM\necho READY\nexec /bin/sleep 10\n")
        let worker = EmbeddedOCRWorker(executableURL: url)
        let request = Task { try await worker.recognize(png: self.fakePNG()) }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(worker.stop(waitForExit: true))
        do {
            _ = try await request.value
            XCTFail("Stopped request succeeded")
        } catch is CancellationError {}
        do {
            _ = try await worker.recognize(png: fakePNG())
            XCTFail("Late capture relaunched worker")
        } catch is CancellationError {}
    }
}
