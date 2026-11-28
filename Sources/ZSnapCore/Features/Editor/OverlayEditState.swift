import AppKit
import Combine

/// 覆盖层原位编辑状态（V1.1）：工具栏与覆盖层标注交互之间的数据源。
/// 标注坐标系 = 当前选区的归一化空间（0~1，y 向下），随选区调整天然等比跟随。
/// 量纲（线宽/字号）基于当前选区像素尺寸换算，与编辑器同一套换算规则。
@MainActor
final class OverlayEditState: ObservableObject, ToolbarModel {
    let engine = AnnotationEngine()

    @Published var tool: EditorTool = .select
    @Published var color: RGBAColor = .red
    /// 拖拽圆钮位置（0~1）；默认对应 4pt 线宽。
    @Published var sizeT: CGFloat = log(4) / log(50)
    @Published var selectedAnnotationID: UUID?

    /// 当前选区的像素矩形（快照内坐标，缓存键）与逻辑尺寸；由控制器随选区更新。
    private var regionPixelRect: CGRect?
    private var regionLogicalSize: CGSize = .zero

    /// 当前选区裁剪数据源（控制器提供；马赛克按需取用，不在拖动中主动调用）。
    var regionCropProvider: (() -> CGImage?)?

    init() {}

    // MARK: - 选区联动

    /// 选区变化时由控制器调用：更新量纲基准，并使马赛克缓存按选区失效。
    func updateRegion(pixelRect: CGRect, logicalSize: CGSize) {
        regionPixelRect = pixelRect
        regionLogicalSize = logicalSize
    }

    // MARK: - 量纲（与 EditorState 同规则：像素/逻辑比换算）

    var pixelsPerPoint: CGFloat {
        guard let pixelRect = regionPixelRect, pixelRect.width > 0, regionLogicalSize.width > 0 else { return 2 }
        return pixelRect.width / regionLogicalSize.width
    }

    /// 当前线宽（逻辑 pt）：sizeT 对数映射 1→50（与 EditorState 同规则）。
    var lineWidthPt: CGFloat {
        let (minW, maxW) = EditorState.lineWidthRange
        let t = max(0, min(1, sizeT))
        return min(max(minW, pow(maxW, t)), maxW)
    }

    var currentLineWidthPx: CGFloat {
        max(1, lineWidthPt * pixelsPerPoint)
    }

    var currentFontSizePx: CGFloat {
        max(8, fontSizePt * pixelsPerPoint)
    }

    /// 当前字号（绝对 pt，与线宽同用 sizeT 驱动；与 EditorState 同规则）。
    var fontSizePt: CGFloat {
        let (minF, maxF) = EditorState.fontSizePtRange
        let t = max(0, min(1, sizeT))
        return minF + t * (maxF - minF)
    }

    var selectedAnnotation: Annotation? {
        guard let id = selectedAnnotationID else { return nil }
        return engine.annotations.first { $0.id == id }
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

    // MARK: - 马赛克

    /// 马赛克像素化数据源：当前选区裁剪的像素化版本，按选区像素矩形缓存。
    /// 仅在有马赛克标注（或正在绘制马赛克）时生成；拖动选区时惰性重算。
    func mosaicImage() -> CGImage? {
        let hasMosaic = engine.annotations.contains(where: { $0.type == .mosaic }) || tool == .mosaic
        guard hasMosaic, let pixelRect = regionPixelRect, let provider = regionCropProvider else { return nil }
        // 选区拖动/缩放期间挂起重算：沿用旧缓存（块位置可能略偏），松手后刷新。
        if suspendMosaicRefresh, let cache = mosaicCache {
            return cache.image
        }
        if let cache = mosaicCache, cache.key.equalTo(pixelRect) {
            return cache.image
        }
        guard let crop = provider() else { return nil }
        guard let image = MosaicMaker.pixelatedImage(
            from: crop,
            blockSize: MosaicMaker.defaultBlockSize(for: CGSize(width: crop.width, height: crop.height))
        ) else { return nil }
        mosaicCache = (key: pixelRect, image: image)
        return image
    }

    /// 选区拖动/缩放期间挂起马赛克重算（由控制器维护）。
    var suspendMosaicRefresh = false

    private var mosaicCache: (key: CGRect, image: CGImage)?
}
