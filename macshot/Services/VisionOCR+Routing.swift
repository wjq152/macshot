import CoreGraphics

// App-only entry points. VisionOCR.swift is also compiled into the OCR service,
// which must not know about the client that talks to it.
extension VisionOCR {

    /// All consumers share the same recovery path, including geometry-based tools.
    /// Pass `includeCharacterBoxes` when the caller needs `boundingBox(for:)`
    /// on substrings (PII redaction); it costs one Vision lookup per character.
    ///
    /// `allowLocalPaddleOCR` is opt-in per call. It defaults to false, so
    /// ordinary OCR (pins, marker tools, redaction) keeps the Vision path.
    /// Only the QR/OCR window entry point and translation explicitly allow it,
    /// and even then character-box callers never reach the local service.
    nonisolated static func performTextRecognition(
        cgImage: CGImage,
        includeCharacterBoxes: Bool = false,
        allowLocalPaddleOCR: Bool = false,
        completionHandler: @escaping ([OCRTextObservation], Error?) -> Void
    ) {
        if LocalPaddleOCR.shouldUseLocal(allowLocalOCR: allowLocalPaddleOCR,
                                         includeCharacterBoxes: includeCharacterBoxes) {
            Task.detached(priority: .userInitiated) {
                do {
                    let lines = try await LocalPaddleOCRClient.shared.recognize(cgImage: cgImage)
                    completionHandler(lines, nil)
                } catch {
                    // Any local failure (busy, bad proof, oversized image,
                    // service down, decode error) falls back to the original
                    // Vision service path instead of surfacing an error.
                    OCRServiceClient.shared.recognize(cgImage: cgImage, includeCharacterBoxes: includeCharacterBoxes) { lines, error, _ in
                        completionHandler(lines, error)
                    }
                }
            }
            return
        }
        OCRServiceClient.shared.recognize(cgImage: cgImage, includeCharacterBoxes: includeCharacterBoxes) { lines, error, _ in
            completionHandler(lines, error)
        }
    }

    nonisolated static func performTextAndQRCodeRecognition(
        cgImage: CGImage,
        completionHandler: @escaping (OCRScanResult) -> Void
    ) {
        performTextRecognition(cgImage: cgImage, allowLocalPaddleOCR: true) { observations, _ in
            let text = observations.map(\.text).joined(separator: "\n")
            let qrCodes = detectQRCodes(cgImage: cgImage)
            completionHandler(OCRScanResult(text: text, qrCodes: qrCodes))
        }
    }
}
