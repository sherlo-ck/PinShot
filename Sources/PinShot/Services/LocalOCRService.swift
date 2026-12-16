import AppKit
import Foundation
import Vision

enum LocalOCRError: LocalizedError {
    case invalidImage
    case noTextDetected

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            return "无法读取截图图像数据。"
        case .noTextDetected:
            return "未在截图中识别到文字。"
        }
    }
}

final class LocalOCRService {
    static let shared = LocalOCRService()
    private init() {}

    func recognizeText(from image: NSImage) async throws -> String {
        guard let cgImage = ImageExportHelper.cgImage(from: image) else {
            throw LocalOCRError.invalidImage
        }

        return try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            let observations = request.results ?? []
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if joined.isEmpty {
                throw LocalOCRError.noTextDetected
            }
            return joined
        }.value
    }
}
