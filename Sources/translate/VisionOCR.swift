import Foundation
import Vision

/// On-device text recognition, used as a fast raw-text preview while the model translates the image itself.
enum VisionOCR {
    /// Lines Vision read, top to bottom; empty when nothing was found. Runs off the main thread.
    static func recognize(_ data: Data, completion: @escaping @Sendable (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = ["en-US", "vi-VN"]
            request.usesLanguageCorrection = true
            try? VNImageRequestHandler(data: data).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            completion(text)
        }
    }
}
