import AppKit
import XCTest

/// Opt-in integration test. Run only against a local server with a disposable key.
final class LocalOCRIntegrationTests: XCTestCase {
    @MainActor
    func testChineseCapture() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MACSHOT_OCR_PROBE_DIR"] else {
            throw XCTSkip("Run scripts/local-ocr/probe.sh with a built test bundle")
        }
        let file = URL(fileURLWithPath: directory).appendingPathComponent("pairing.key")
        let key = try String(contentsOf: file, encoding: .ascii)
        let client = LocalPaddleOCRClient(tokenProvider: { key })
        for size in [10, 15, 20] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 60, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 600, height: 60).fill()
            ("订单已确认 Order confirmed 2026" as NSString).draw(at: NSPoint(x: 8, y: 12),
                withAttributes: [.font: NSFont.systemFont(ofSize: CGFloat(size)), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
            let image = try XCTUnwrap(bitmap.cgImage)
            let lines = try await client.recognize(cgImage: image)
            let text = lines.map(\.text).joined()
            XCTAssertTrue(text.contains("订单已确认"), "Chinese OCR at \(size) px: \(text)")
            XCTAssertTrue(text.replacingOccurrences(of: " ", with: "").contains("Orderconfirmed2026"), text)
            if size == 20 { XCTAssertTrue(text.contains("Order confirmed")) }
        }
    }
}
