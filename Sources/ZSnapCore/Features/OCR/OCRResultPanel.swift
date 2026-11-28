import AppKit
import SwiftUI

/// OCR 结果轻量浮层：非激活 NSPanel，不抢当前应用焦点（规格书 3.5）。
/// 关闭面板（标题栏 × 或 hide）不影响编辑状态与后台任务。
@MainActor
final class OCRResultPanelController: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let model: OCRSessionModel

    init(model: OCRSessionModel) {
        self.model = model
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "文字识别"
        panel.isFloatingPanel = true
        // 覆盖层窗口在 .screenSaver 层级（全屏遮罩），面板需高于它才可见；
        // 同层级窗口的层内次序可能被系统重排（点击画布后面板被盖住），故 +1。
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.contentView = NSHostingView(rootView: OCRResultContentView(model: model))
        panel.delegate = self
    }

    /// anchorRect：浮层优先放锚点（工具栏/编辑器窗口）下方，放不下移到上方，全程钳制在屏幕可见范围。
    func show(anchorRect: CGRect?, on screen: NSScreen?) {
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = panel.frame.size

        var x: CGFloat
        var y: CGFloat
        if let anchorRect {
            x = anchorRect.midX - size.width / 2
            y = anchorRect.minY - size.height - 8
            if y < visible.minY + 4 {
                y = anchorRect.maxY + 8
            }
        } else {
            x = visible.midX - size.width / 2
            y = visible.midY - size.height / 2
        }
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))
        y = max(visible.minY + 4, min(y, visible.maxY - size.height - 4))
        panel.setFrameOrigin(CGPoint(x: x, y: y))
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.closePanel()
    }
}

/// 面板内容：标题 + 可滚动可选中文本区 + Copy All（规格书 3.5 布局）。
struct OCRResultContentView: View {
    @ObservedObject var model: OCRSessionModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("文字识别")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()

            Group {
                switch model.state {
                case .idle:
                    placeholder("点击「识别文字」开始")
                case .recognizing:
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("识别中…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .completed:
                    ScrollView {
                        Text(model.resultText.isEmpty ? "未识别到文字" : model.resultText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                case .failed:
                    placeholder("识别失败，请重试")
                }
            }

            Divider()
            HStack {
                Spacer()
                Button("复制全部") {
                    model.copyAll()
                }
                .disabled(!model.canCopyAll)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
