import CoreGraphics
import Foundation
import Vision

/// Zero-overhead offline OCR powered by macOS native Apple Vision (`VNRecognizeTextRequest`).
/// Runs asynchronously on Apple Silicon Neural Engine; allocates nothing until invoked.
enum ScreenshotOCRService {
    static func recognizeText(in cgImage: CGImage) async -> Result<String, Error> {
        let sendableImage = UncheckedSendableCGImage(image: cgImage)
        return await Task.detached(priority: .userInitiated) {
            do {
                let text = try performSyncRecognition(in: sendableImage.image)
                return .success(text)
            } catch {
                return .failure(error)
            }
        }.value
    }

    private static func performSyncRecognition(in cgImage: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        guard let observations = request.results, !observations.isEmpty else {
            return ""
        }

        // Vision bounding boxes are normalized (0..1) with bottom-left origin.
        // Group observations sitting on roughly the same horizontal baseline left-to-right,
        // ordered top-to-bottom for natural reading flow.
        struct Candidate {
            let text: String
            let box: CGRect
        }

        let candidates: [Candidate] = observations.compactMap { obs in
            guard let best = obs.topCandidates(1).first else { return nil }
            let trimmed = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return Candidate(text: trimmed, box: obs.boundingBox)
        }

        let sortedByTop = candidates.sorted { lhs, rhs in
            if abs(lhs.box.midY - rhs.box.midY) > min(lhs.box.height, rhs.box.height) * 0.55 {
                return lhs.box.midY > rhs.box.midY
            }
            return lhs.box.minX < rhs.box.minX
        }

        var lines: [[Candidate]] = []
        for item in sortedByTop {
            if let lastIndex = lines.indices.last,
               let ref = lines[lastIndex].first {
                let tolerance = max(ref.box.height, item.box.height) * 0.55
                if abs(ref.box.midY - item.box.midY) <= tolerance {
                    lines[lastIndex].append(item)
                    continue
                }
            }
            lines.append([item])
        }

        let renderedLines = lines.map { line -> String in
            line.sorted(by: { $0.box.minX < $1.box.minX })
                .map(\.text)
                .joined(separator: "  ")
        }

        return renderedLines.joined(separator: "\n")
    }
}

private struct UncheckedSendableCGImage: @unchecked Sendable {
    let image: CGImage
}
