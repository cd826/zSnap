import CoreGraphics
import Foundation
import Vision

/// 单条 OCR 识别结果（规格书 3.6：保留结构化信息，为未来扩展留口）。
struct OCRTextResult: Equatable {
    let text: String
    let confidence: Float
    /// Vision 归一化坐标（0~1，原点在图片左下角，y 向上）。
    /// 注意：与标注归一化坐标（y 向下）方向相反，未来做点击定位/高亮时必须翻转 y。
    let boundingBox: CGRect
}

enum OCRError: LocalizedError {
    case emptyImage
    case recognitionFailed

    var errorDescription: String? {
        switch self {
        case .emptyImage: return "图片为空，无法识别。"
        case .recognitionFailed: return "文字识别失败。"
        }
    }
}

/// 本地 OCR 服务：Apple Vision，完全离线，不上传任何数据（规格书 3.1 / 3.2）。
enum OCRService {
    /// 识别图片中的文字。在后台队列执行，不阻塞主线程。
    static func recognize(image: CGImage) async throws -> [OCRTextResult] {
        guard image.width > 0, image.height > 0 else { throw OCRError.emptyImage }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                let languages = supportedLanguages(intersecting: ["zh-Hans", "en-US"])
                if !languages.isEmpty {
                    request.recognitionLanguages = languages
                }
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(throwing: OCRError.recognitionFailed)
                    return
                }
                let results = (request.results ?? []).compactMap { observation -> OCRTextResult? in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    return OCRTextResult(
                        text: candidate.string,
                        confidence: candidate.confidence,
                        boundingBox: observation.boundingBox
                    )
                }
                continuation.resume(returning: results)
            }
        }
    }

    /// 请求语言与系统实际支持语言求交集；交集为空返回空数组（交给系统默认，不让识别失败）。
    static func supportedLanguages(intersecting preferred: [String]) -> [String] {
        let supported = (try? VNRecognizeTextRequest().supportedRecognitionLanguages()) ?? []
        return preferred.filter { supported.contains($0) }
    }
}
