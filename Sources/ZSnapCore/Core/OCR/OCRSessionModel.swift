import AppKit
import Combine

/// OCR 会话状态（独立于截图状态机，规格书第四章）。
/// 生命周期：识别中关闭面板 → 仅关 UI，任务安全完成、结果丢弃；
/// 会话结束（截图关闭/覆盖层销毁）→ cancel() 取消任务。
@MainActor
final class OCRSessionModel: ObservableObject {
    enum OCRState: Equatable {
        case idle
        case recognizing
        case completed
        case failed
    }

    @Published private(set) var state: OCRState = .idle
    @Published private(set) var resultText: String = ""
    @Published var isPanelVisible = false

    private var recognizeTask: Task<Void, Never>?

    var isRecognizing: Bool { state == .recognizing }
    var canCopyAll: Bool { state == .completed && !resultText.isEmpty }

    /// 发起识别。识别中不允许重复触发（按钮置灰 + 此守卫双重保险）。
    func start(image: CGImage) {
        guard state != .recognizing else { return }
        guard image.width > 0, image.height > 0 else {
            state = .failed
            resultText = ""
            isPanelVisible = true
            return
        }
        recognizeTask?.cancel()
        state = .recognizing
        resultText = ""
        isPanelVisible = true
        Log.app.info("OCR 识别开始：\(image.width)×\(image.height) px")
        recognizeTask = Task { [weak self] in
            do {
                let results = try await OCRService.recognize(image: image)
                let text = OCRLayoutAssembler.assembleText(from: results)
                guard !Task.isCancelled else { return }
                self?.finish(text: text)
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail()
            }
        }
    }

    /// 仅关闭面板：后台任务自然安全完成，结果丢弃（面板不可见时不重开）。
    func closePanel() {
        isPanelVisible = false
    }

    /// 会话结束：取消识别任务并复位状态。
    func cancel() {
        recognizeTask?.cancel()
        recognizeTask = nil
        state = .idle
        resultText = ""
        isPanelVisible = false
    }

    /// Copy All：完整识别文本写入系统剪贴板。
    @discardableResult
    func copyAll() -> Bool {
        guard canCopyAll else { return false }
        let success = ClipboardService.copyText(resultText)
        Log.app.info("OCR 复制全部：\(success ? "成功" : "失败", privacy: .public)")
        return success
    }

    // MARK: - Private

    private func finish(text: String) {
        guard state == .recognizing else { return } // 会话已取消/复位则丢弃
        state = .completed
        resultText = text
        Log.app.info("OCR 完成：\(text.count) 字符")
    }

    private func fail() {
        guard state == .recognizing else { return }
        state = .failed
        resultText = ""
        Log.app.info("OCR 失败")
    }
}
