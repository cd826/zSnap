import AppKit
import Combine

/// 编辑器工具。
enum EditorTool: String, CaseIterable, Identifiable {
    case select
    case arrow
    case rectangle
    case ellipse
    case text
    case mosaic

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .text: return "t.square"
        case .mosaic: return "square.grid.3x3.fill"
        }
    }

    var displayName: String {
        switch self {
        case .select: return "选择/移动"
        case .arrow: return "箭头"
        case .rectangle: return "矩形"
        case .ellipse: return "椭圆"
        case .text: return "文字"
        case .mosaic: return "马赛克"
        }
    }
}

/// 编辑器共享状态：SwiftUI 工具栏与 AppKit 画布之间的唯一数据源。
/// 标注数据与原始图片严格分离（需求 4.4 / 9.3）。
@MainActor
final class EditorState: ObservableObject, ToolbarModel {
    /// 尺寸调节范围：线宽对数映射 1→50 pt（V1.1 连续调节）。
    static let lineWidthRange: (min: CGFloat, max: CGFloat) = (1, 50)
    /// 字号范围（绝对逻辑 pt，与线宽同量纲：圆钮拖到顶 = 线宽与字号均为 50pt）。
    static let fontSizePtRange: (min: CGFloat, max: CGFloat) = (8, 50)

    let document: ScreenshotDocument
    let engine = AnnotationEngine()

    @Published var tool: EditorTool = .select
    @Published var color: RGBAColor = .red
    /// 拖拽圆钮位置（0~1）；默认对应 4pt 线宽。
    @Published var sizeT: CGFloat = log(4) / log(50)
    @Published var selectedAnnotationID: UUID?
    /// 绝对显示比例（1 图片像素 = displayScale 屏幕点）。
    @Published private(set) var displayScale: CGFloat = 1
    /// 当前可视区域下的适配比例。
    @Published private(set) var fitScale: CGFloat = 1
    /// 适应模式：窗口变化时自动跟随适配；手动缩放后退出该模式。
    @Published private(set) var isFitMode = true
    @Published var statusMessage: String?

    /// 马赛克像素化缓存（懒加载，与原图独立，不修改原图）。
    private var mosaicCache: CGImage?

    init(document: ScreenshotDocument) {
        self.document = document
    }

    /// 覆盖层「编辑」handoff：带入已画标注（归一化坐标与编辑器直接兼容）。
    func restoreAnnotations(_ annotations: [Annotation]) {
        engine.append(annotations)
    }

    // MARK: - 量纲

    /// 图片像素 / 逻辑点 比（线宽换算）。
    var pixelsPerPoint: CGFloat {
        document.logicalSize.width > 0 ? document.pixelSize.width / document.logicalSize.width : 2
    }

    /// 当前线宽（逻辑 pt）：sizeT 对数映射 1→50，低段细腻、高段快速。
    var lineWidthPt: CGFloat {
        let (minW, maxW) = Self.lineWidthRange
        let t = max(0, min(1, sizeT))
        return min(max(minW, pow(maxW, t)), maxW)
    }

    var currentLineWidthPx: CGFloat {
        max(1, lineWidthPt * pixelsPerPoint)
    }

    /// 当前字号（绝对 pt，与线宽同用 sizeT 驱动）。
    var fontSizePt: CGFloat {
        let (minF, maxF) = Self.fontSizePtRange
        let t = max(0, min(1, sizeT))
        return minF + t * (maxF - minF)
    }

    var currentFontSizePx: CGFloat {
        max(8, fontSizePt * pixelsPerPoint)
    }

    var selectedAnnotation: Annotation? {
        guard let id = selectedAnnotationID else { return nil }
        return engine.annotations.first { $0.id == id }
    }

    // MARK: - 画布布局

    /// 非发布后备值：Combine 的 willSet 通知期间同步重入时读到的仍是旧发布值，
    /// 守卫必须基于后备值（先更新后备值再发布）才能终止递归（两次爆栈的教训）。
    private var _fitScaleBacking: CGFloat = 1
    private var _displayScaleBacking: CGFloat = 1

    /// 画布上报可视区域的适配比例；适应模式下显示比例跟随其变化。
    func updateFitScale(_ scale: CGFloat) {
        guard abs(_fitScaleBacking - scale) > 0.0001 else { return }
        _fitScaleBacking = scale
        fitScale = scale
        if isFitMode {
            _displayScaleBacking = scale
            displayScale = scale
        }
    }

    func zoomToFit() {
        isFitMode = true
        _displayScaleBacking = _fitScaleBacking
        displayScale = _fitScaleBacking
    }

    /// 1:1 = 1 图片像素对应 1 屏幕点（此后窗口变化不改变图片大小）。
    func zoomToActual() {
        isFitMode = false
        _displayScaleBacking = 1
        displayScale = 1
    }

    func applyZoomDelta(_ delta: CGFloat) {
        isFitMode = false
        let newScale = min(8, max(0.05, _displayScaleBacking * delta))
        _displayScaleBacking = newScale
        displayScale = newScale
    }

    // MARK: - 标注操作

    func applyColorToSelected() {
        guard var selected = selectedAnnotation else { return }
        selected.color = color
        engine.update(selected)
    }

    func deleteSelected() {
        guard let id = selectedAnnotationID else { return }
        engine.remove(id: id)
        selectedAnnotationID = nil
    }

    func undo() {
        engine.undo()
        selectedAnnotationID = nil
    }

    func redo() {
        engine.redo()
        selectedAnnotationID = nil
    }

    /// 马赛克像素化数据源（懒加载；无马赛克标注时不生成）。
    func mosaicImage() -> CGImage? {
        guard engine.annotations.contains(where: { $0.type == .mosaic }) else { return nil }
        if mosaicCache == nil {
            mosaicCache = MosaicMaker.pixelatedImage(
                from: document.image,
                blockSize: MosaicMaker.defaultBlockSize(for: document.pixelSize)
            )
        }
        return mosaicCache
    }

    // MARK: - 输出

    /// 渲染最终图片（原图 + 全部标注），供贴图等下游使用。
    func renderFinalImage() -> CGImage? {
        ImageExportService.renderedImage(
            from: document,
            annotations: engine.annotations,
            mosaicImage: mosaicImage()
        )
    }

    /// 复制最终渲染图片到剪贴板（含全部标注，需求 5.1）。
    func copyFinalImage() {
        guard let image = ImageExportService.renderedImage(
            from: document,
            annotations: engine.annotations,
            mosaicImage: mosaicImage()
        ) else {
            flash("复制失败：无法生成图片")
            return
        }
        flash(ClipboardService.copyImage(image) ? "已复制到剪贴板" : "复制失败")
    }

    /// 保存 PNG（系统原生保存对话框，需求 5.2）。
    func savePNG(parentWindow: NSWindow?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = ImageExportService.defaultFileName()
        let parent = parentWindow ?? NSApp.keyWindow
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { return } // 用户取消不算失败
            guard let image = ImageExportService.renderedImage(
                from: self.document,
                annotations: self.engine.annotations,
                mosaicImage: self.mosaicImage()
            ), let data = ImageExportService.pngData(image) else {
                self.presentSaveError("无法生成图片数据。")
                return
            }
            do {
                try data.write(to: url)
                self.flash("已保存：\(url.lastPathComponent)")
            } catch {
                self.presentSaveError("写入文件失败：\(error.localizedDescription)")
            }
        }
        if let parent {
            panel.beginSheetModal(for: parent, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    private func presentSaveError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "保存失败"
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - 状态反馈

    func flash(_ message: String) {
        statusMessage = message
    }

    func clearStatus() {
        statusMessage = nil
    }
}
