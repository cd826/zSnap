import AppKit

/// 剪贴板服务：复制渲染后的最终图片（需求 5.1）与纯文本（V1.1 OCR）。
enum ClipboardService {
    /// 复制图片（PNG 数据 + NSImage 双类型，兼容不同接收方）。
    @discardableResult
    static func copyImage(_ image: CGImage) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard let png = ImageExportService.pngData(image) else { return false }
        guard pasteboard.setData(png, forType: .png) else { return false }
        let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        pasteboard.writeObjects([nsImage])
        return true
    }

    /// 复制纯文本（OCR 识别结果）。
    @discardableResult
    static func copyText(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
