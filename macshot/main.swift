import Cocoa

#if DEBUG || NICSHOT
// Exercise the actual signed sandbox and bundled helper without opening the UI.
if CommandLine.arguments.contains("--probe-embedded-ocr") {
    Task { @MainActor in
        guard EmbeddedOCRWorker.isBundled else { exit(2) }
        let worker = EmbeddedOCRWorker.shared
        let started = ProcessInfo.processInfo.systemUptime
        worker.warmUp()
        for size in [10, 15, 20] {
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 60, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(3) }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 600, height: 60).fill()
            ("订单已确认 Order confirmed 2026" as NSString).draw(at: NSPoint(x: 8, y: 12),
                withAttributes: [.font: NSFont.systemFont(ofSize: CGFloat(size)), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
            do {
                guard let image = bitmap.cgImage else { exit(4) }
                let lines = try await LocalPaddleOCRClient.shared.recognize(cgImage: image)
                let text = lines.map { $0.text }.joined().replacingOccurrences(of: " ", with: "")
                guard text.contains("订单已确认"), text.contains("Orderconfirmed2026") else {
                    print("Unexpected recognition at \(size) px")
                    worker.stop()
                    exit(5)
                }
                print("Embedded OCR passed at \(size) px")
            } catch {
                print("Embedded OCR failed: \(error)")
                worker.stop()
                exit(6)
            }
        }
        print("Startup and three recognitions in seconds", ProcessInfo.processInfo.systemUptime - started)
        guard worker.stop(waitForExit: true) else { exit(8) }
        exit(0)
    }
    RunLoop.main.run()
    exit(7)
}
#endif

// Disable "AutomaticAppKit" layer content format introduced in Big Sur.
// With automatic format, the window server's compositor applies ordered
// dithering to draw()-based layer content during compositing, which alters
// pixel values in solid-color areas. Setting this to false forces RGBA8
// format, giving pixel-perfect color reproduction — critical for a
// screenshot tool where captured colors must be exact.
UserDefaults.standard.set(false, forKey: "NSViewUsesAutomaticLayerBackingStores")

let app = NSApplication.shared
// main.swift always runs on the main thread. We use assumeIsolated on
// macOS 14+ (Swift 5.9 runtime) and fall back to an unchecked cast on
// older systems where the runtime doesn't enforce actor isolation.
let delegate: AppDelegate
if #available(macOS 14.0, *) {
    delegate = MainActor.assumeIsolated { AppDelegate() }
} else {
    delegate = unsafeBitCast(
        AppDelegate.init as @convention(thin) @MainActor () -> AppDelegate,
        to: (@convention(thin) () -> AppDelegate).self
    )()
}
app.delegate = delegate
app.run()
