import AppKit
import SwiftUI

/// 统一编辑器窗口（需求 4.1）：图片展示 + 标注工具栏 + 输出操作。
/// 普通截图与长截图最终进入同一编辑器（需求 7.2）。
@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    /// 编辑器状态（协调器在 handoff 时注入覆盖层已画标注）。
    let state: EditorState
    /// OCR 会话（V1.1：识别原始截图，不含标注）。
    let ocrSession = OCRSessionModel()
    private lazy var ocrPanel = OCRResultPanelController(model: ocrSession)
    /// 颜色/粗细弹层（Xnip 风格，锚定色点按钮下方）。
    private lazy var sizePopover = SizeColorPopoverController(model: state)
    private let onClose: () -> Void
    /// 贴图：携带最终渲染图与逻辑尺寸交由协调器创建悬浮窗（需求 6.1）。
    private let onPin: (CGImage, CGSize) -> Void

    init(
        document: ScreenshotDocument,
        onClose: @escaping () -> Void,
        onPin: @escaping (CGImage, CGSize) -> Void
    ) {
        self.state = EditorState(document: document)
        self.onClose = onClose
        self.onPin = onPin

        let window = NSWindow(
            contentRect: Self.fittedContentRect(aspect: document.pixelSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "zSnap 编辑"
        window.minSize = NSSize(width: 880, height: 460)
        window.center()
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self

        let rootView = EditorRootView(
            state: state,
            ocrModel: ocrSession,
            onOCR: { [weak self] in self?.runOCR() },
            onClose: { [weak window] in
                window?.performClose(nil)
            },
            onPin: { [weak self] in
                self?.pinAndClose()
            },
            onToolColorAnchor: { [weak self] anchorInWindow in
                self?.handleToolColorAnchor(anchorInWindow)
            }
        )
        window.contentView = NSHostingView(rootView: rootView)
    }

    /// 工具弹层：锚点非 nil = 显示/移动到该按钮下方；nil = 收起（选择/马赛克工具）。
    private func handleToolColorAnchor(_ anchorInWindow: CGRect?) {
        guard let window else { return }
        guard let anchorInWindow else {
            sizePopover.hide()
            return
        }
        sizePopover.show(
            anchor: SwiftUICoordinate.screenRect(fromGlobal: anchorInWindow, in: window),
            on: window.screen
        )
    }

    /// 本地 OCR：识别原始截图（不含标注图层），结果面板浮于编辑器窗口附近。
    private func runOCR() {
        ocrSession.start(image: state.document.image)
        ocrPanel.show(anchorRect: window?.frame, on: window?.screen)
    }

    /// 渲染最终图 → 创建贴图 → 关闭编辑器（需求 6.1）。
    private func pinAndClose() {
        guard let image = state.renderFinalImage() else {
            state.flash("贴图失败：无法生成图片")
            return
        }
        onPin(image, state.document.logicalSize)
        window?.performClose(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("未支持 IB 初始化")
    }

    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// 进入编辑器时的一次性提示（如长截图缺口告警）。
    func showNotice(_ text: String) {
        state.flash(text)
    }

    func windowWillClose(_ notification: Notification) {
        // 编辑器关闭：取消进行中的识别任务并收起各浮层。
        ocrSession.cancel()
        ocrPanel.hide()
        sizePopover.hide()
        onClose()
    }

    /// 窗口初始尺寸：贴合图片比例，不超过可见区 85%。
    private static func fittedContentRect(aspect: CGSize) -> NSRect {
        guard aspect.width > 0, aspect.height > 0,
              let screen = NSScreen.main else {
            return NSRect(x: 0, y: 0, width: 960, height: 640)
        }
        let visible = screen.visibleFrame
        let maxWidth = visible.width * 0.85
        let maxHeight = (visible.height - 80) * 0.85
        let imageAspect = aspect.width / aspect.height
        var width = maxWidth
        var height = width / imageAspect
        if height > maxHeight {
            height = maxHeight
            width = height * imageAspect
        }
        return NSRect(x: 0, y: 0, width: max(880, width), height: max(460, height + 56))
    }
}

// MARK: - SwiftUI 根视图

struct EditorRootView: View {
    @ObservedObject var state: EditorState
    @ObservedObject var ocrModel: OCRSessionModel
    let onOCR: () -> Void
    let onClose: () -> Void
    let onPin: () -> Void
    let onToolColorAnchor: (CGRect?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            EditorCanvasRepresentable(state: state)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            EditorToolbarView(
                model: state,
                ocrModel: ocrModel,
                showsZoom: true,
                onCopy: { state.copyFinalImage() },
                onSave: { state.savePNG(parentWindow: nil) },
                onPin: onPin,
                onEdit: nil,
                onOCRTap: onOCR,
                onCancel: onClose,
                onToolColorAnchor: onToolColorAnchor
            )
        }
        .overlay(alignment: .top) {
            if let message = state.statusMessage {
                Text(message)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 3, y: 1)
                    .transition(.opacity)
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        state.clearStatus()
                    }
            }
        }
        .animation(.easeOut(duration: 0.15), value: state.statusMessage)
    }
}

struct EditorCanvasRepresentable: NSViewRepresentable {
    let state: EditorState

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.allowsMagnification = false

        let canvas = EditorCanvasView(state: state)
        scrollView.documentView = canvas
        DispatchQueue.main.async {
            canvas.window?.makeFirstResponder(canvas)
        }
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

// MARK: - 工具栏

/// 各工具按钮的锚点（窗口坐标、y 向下），供外部弹层锚定到"当前工具按钮正下方"。
struct ToolButtonAnchorKey: PreferenceKey {
    static var defaultValue: [EditorTool: CGRect] = [:]
    static func reduce(value: inout [EditorTool: CGRect], nextValue: () -> [EditorTool: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 编辑器窗口与覆盖层原位编辑共用（ToolbarModel 抽象）。
/// 覆盖层模式：隐藏缩放组（选区即 1:1），输出按钮增加「编辑」。
/// 颜色/粗细弹层由外部（NSPanel）承载：选中绘图工具时锚定其按钮正下方（Xnip 交互）。
struct EditorToolbarView<Model: ToolbarModel>: View {
    @ObservedObject var model: Model
    /// OCR 会话状态（识别中按钮转圈并禁用，V1.1 §5.5）。
    @ObservedObject var ocrModel: OCRSessionModel
    /// 编辑器模式显示缩放组；覆盖层选区即 1:1，无缩放概念。
    let showsZoom: Bool
    let onCopy: () -> Void
    let onSave: () -> Void
    let onPin: () -> Void
    /// 覆盖层模式专属：带当前标注进入编辑器窗口（nil = 不显示）。
    let onEdit: (() -> Void)?
    let onOCRTap: () -> Void
    let onCancel: () -> Void
    /// 工具按钮点击后的弹层锚点：绘图工具 = 该按钮矩形；select/马赛克 = nil（收起弹层）。
    let onToolColorAnchor: (CGRect?) -> Void

    @State private var toolAnchors: [EditorTool: CGRect] = [:]

    var body: some View {
        HStack(spacing: 12) {
            toolButtons
            if showsZoom {
                toolbarDivider
                zoomButtons
            }
            toolbarDivider
            historyButtons
            toolbarDivider
            outputButtons
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: 缩放

    private var zoomButtons: some View {
        HStack(spacing: 4) {
            Button {
                if let editorState = model as? EditorState {
                    editorState.zoomToFit()
                }
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .imageScale(.large)
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)
            .help("适应窗口")

            Button {
                if let editorState = model as? EditorState {
                    editorState.zoomToActual()
                }
            } label: {
                Text("1:1")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)
            .help("实际大小（1 图片像素 = 1 屏幕点；⌘+滚轮亦可缩放）")
        }
    }

    private var toolbarDivider: some View {
        Divider()
            .frame(height: 24)
    }

    // MARK: 工具

    private var toolButtons: some View {
        HStack(spacing: 5) {
            ForEach(EditorTool.allCases) { tool in
                Button {
                    handleToolTap(tool)
                } label: {
                    // 文字工具用纯字母 A（Xnip 风格），其余用符号图标。
                    Group {
                        if tool == .text {
                            Text("A")
                                .font(.system(size: 15, weight: .semibold))
                        } else {
                            Image(systemName: tool.symbolName)
                                .imageScale(.large)
                        }
                    }
                    .frame(width: 34, height: 30)
                }
                .buttonStyle(.plain)
                .help("\(tool.displayName)")
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(model.tool == tool ? Color.accentColor.opacity(0.28) : Color.clear)
                        // 上报各工具按钮的窗口坐标（弹层锚定用）。
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: ToolButtonAnchorKey.self,
                                value: [tool: geo.frame(in: .global)] // SwiftUI 全局 = 窗口坐标（y 向下）
                            )
                        }
                    }
                )
            }
        }
        .onPreferenceChange(ToolButtonAnchorKey.self) { anchors in
            let changed = anchors != toolAnchors
            toolAnchors = anchors
            // 绘图工具激活期间弹层常驻：按钮位置随选区/布局变化时弹层跟随。
            guard changed, isColorSizeTool(model.tool), let anchor = anchors[model.tool] else { return }
            onToolColorAnchor(anchor)
        }
    }

    /// 是否使用颜色/粗细弹层的工具。
    private func isColorSizeTool(_ tool: EditorTool) -> Bool {
        switch tool {
        case .arrow, .rectangle, .ellipse, .text: return true
        case .select, .mosaic: return false
        }
    }

    /// 工具点击：绘图工具（箭头/矩形/椭圆/文字）→ 弹层锚定该按钮下方；
    /// 选择/马赛克（无颜色粗细语义）→ 收起弹层。
    /// 注意：绘图工具锚点未就绪时跳过（绝不误发 nil 导致弹层被收起）。
    private func handleToolTap(_ tool: EditorTool) {
        model.tool = tool
        if isColorSizeTool(tool) {
            if let anchor = toolAnchors[tool] {
                onToolColorAnchor(anchor)
            } else {
                Log.app.notice("工具弹层锚点未就绪：\(tool.rawValue, privacy: .public)")
            }
        } else {
            onToolColorAnchor(nil)
        }
    }

    // MARK: 撤销 / 重做 / 删除

    private var historyButtons: some View {
        HStack(spacing: 5) {
            Button {
                model.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .imageScale(.large)
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(!model.engine.canUndo)
            .help("撤销 ⌘Z")

            Button {
                model.redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .imageScale(.large)
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(!model.engine.canRedo)
            .help("重做 ⇧⌘Z")

            Button {
                model.deleteSelected()
            } label: {
                Image(systemName: "trash")
                    .imageScale(.large)
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(model.selectedAnnotationID == nil)
            .help("删除选中标注 Delete")
        }
    }

    // MARK: 输出

    private var outputButtons: some View {
        HStack(spacing: 8) {
            ocrButton

            Button(action: onCopy) {
                Label("复制", systemImage: "doc.on.doc")
            }
            .help("复制最终图片到剪贴板 ⌘C")

            Button(action: onSave) {
                Label("保存", systemImage: "square.and.arrow.down")
            }
            .help("保存 PNG ⌘S")

            Button(action: onPin) {
                Label("贴图", systemImage: "pin")
            }
            .help("创建悬浮置顶贴图（含全部标注）")

            if let onEdit {
                Button(action: onEdit) {
                    Label("编辑", systemImage: "pencil.and.outline")
                }
                .help("在编辑器窗口中打开（含已画标注）")
            }

            Button("取消", action: onCancel)
                .help("关闭编辑器 Esc")
        }
    }

    // MARK: OCR 入口（V1.1：本地识别，识别中禁用防重复触发）

    private var ocrButton: some View {
        Button(action: onOCRTap) {
            Group {
                if ocrModel.isRecognizing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 24, height: 26)
                } else {
                    Image(systemName: "text.viewfinder")
                        .imageScale(.large)
                        .frame(width: 24, height: 26)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(ocrModel.isRecognizing)
        .help("识别文字（本地 OCR，完全离线）")
    }
}

// MARK: - 颜色分量辅助

extension Color {
    /// 取颜色的 sRGBA 分量（ColorPicker 绑定用）。
    var rgbaComponents: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)? {
        #if canImport(SwiftUI)
        let nsColor = NSColor(self).usingColorSpace(.sRGB)
        guard let nsColor else { return nil }
        return (nsColor.redComponent, nsColor.greenComponent, nsColor.blueComponent, nsColor.alphaComponent)
        #endif
    }
}
