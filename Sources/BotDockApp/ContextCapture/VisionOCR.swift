import Foundation
import Vision

/// 基于 Apple Vision 框架的本地离线截图 OCR（支持中英文）
enum VisionOCR {
    /// 识别语言优先级（简体中文 + 英文）
    private static let recognitionLanguages = ["zh-Hans", "en-US"]

    static func recognizeText(fromImageAt path: String) async -> String? {
        let imageURL = URL(fileURLWithPath: path)
        return await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = recognitionLanguages
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(url: imageURL, options: [:])
            do {
                try handler.perform([request])
                let lines = (request.results ?? []).compactMap { observation in
                    observation.topCandidates(1).first?.string
                }
                let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return joined.isEmpty ? nil : joined
            } catch {
                return nil
            }
        }.value
    }
}
