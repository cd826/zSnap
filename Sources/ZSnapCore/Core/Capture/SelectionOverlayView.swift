import AppKit

/// 单个显示器上的选区覆盖视图：
/// - picking 阶段：冻结快照打底、拖拽选区、悬停窗口高亮（智能点击）；
/// - adjusting 阶段（V1.1）：原位预览（选区内即真实截图像素）+ 四角控制点 + 原位标注渲染。
/// 非翻转视图（y 向上）；标注绘制经 AnnotationRenderer 的 displayRect 变换完成 y 翻转。
@MainActor
final class SelectionOverlayView: NSView {
    enum Phase {
        case picking
        case adjusting
    }

    var onMouseDown: ((CGPoint, Int) -> Void)?
    var onMouseDragged: ((CGPoint) -> Void)?
    var onMouseUp: ((CGPoint) -> Void)?
    /// 全部键盘事件上抛（控制器按阶段处理：Esc / 方向键 / Return / ⌘ 系）。
    var onKeyDown: ((NSEvent) -> Void)?

    /// 选区外压暗强度（0~1）。太透会导致选区与周围内容难以区分；可在设置中调整。
    private let dimmingAlpha: CGFloat = CGFloat(SettingsManager.dimmingAlpha)

    private let snapshot: CGImage
    private let geometry: DisplayGeometry
    /// 控制器统一维护的全局逻辑选区。
    private var globalSelection: CGRect?
    /// 当前悬停的窗口（智能点击）。
    private var hoveredWindow: WindowInfo?

    private(set) var phase: Phase = .picking
    /// adjusting 阶段注入的原位编辑状态（工具参数与全部标注）。
    var editState: OverlayEditState?
    /// 当前选区的像素尺寸（标注渲染的 image 空间）。
    var regionPixelSize: CGSize = .zero
    /// 控制器维护的进行中绘制标注。
    var draftAnnotation: Annotation?

    /// 调整热区命中半径（pt）：控制点视觉 10pt，命中略大好按。
    static let adjustHotzone: CGFloat = 8

    init(snapshot: CGImage, geometry: DisplayGeometry) {
        self.snapshot = snapshot
        self.geometry = geometry
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("未支持 IB 初始化")
    }

    // MARK: - 状态注入

    func setPhase(_ phase: Phase) {
        self.phase = phase
        needsDisplay = true
        invalidateCursorRects()
    }

    /// 由控制器统一更新选区（全局逻辑坐标）。
    func setSelection(_ globalRect: CGRect?) {
        globalSelection = globalRect
        needsDisplay = true
    }

    /// 由控制器随选区更新像素尺寸（标注量纲基准）。
    func setRegionPixelSize(_ size: CGSize) {
        guard size != regionPixelSize else { return }
        regionPixelSize = size
        needsDisplay = true
    }

    /// 由控制器统一更新悬停窗口。
    func setHovered(_ window: WindowInfo?) {
        hoveredWindow = window
        needsDisplay = true
    }

    private func invalidateCursorRects() {
        window?.invalidateCursorRects(for:self)
    }

    override var isFlipped: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - 光标

    override func resetCursorRects() {
        switch phase {
        case .picking:
            addCursorRect(bounds, cursor: .crosshair)
        case .adjusting:
            addCursorRect(bounds, cursor: .arrow)
            guard let local = selectionInLocalCoords(), local.width > 1, local.height > 1 else { return }
            let hz = Self.adjustHotzone
            let tool = editState?.tool ?? .select
            // 叠加顺序即优先级：后加的矩形优先（内部 → 边 → 角）。
            addCursorRect(local, cursor: tool == .select ? .arrow : .crosshair)

            addCursorRect(
                CGRect(x: local.minX - hz, y: local.minY + hz, width: hz * 2, height: local.height - hz * 2),
                cursor: .resizeLeftRight
            )
            addCursorRect(
                CGRect(x: local.maxX - hz, y: local.minY + hz, width: hz * 2, height: local.height - hz * 2),
                cursor: .resizeLeftRight
            )
            addCursorRect(
                CGRect(x: local.minX + hz, y: local.maxY - hz, width: local.width - hz * 2, height: hz * 2),
                cursor: .resizeUpDown
            )
            addCursorRect(
                CGRect(x: local.minX + hz, y: local.minY - hz, width: local.width - hz * 2, height: hz * 2),
                cursor: .resizeUpDown
            )

            addCursorRect(
                CGRect(x: local.minX - hz, y: local.maxY - hz, width: hz * 2, height: hz * 2),
                cursor: ResizeCursors.nwse
            )
            addCursorRect(
                CGRect(x: local.maxX - hz, y: local.minY - hz, width: hz * 2, height: hz * 2),
                cursor: ResizeCursors.nwse
            )
            addCursorRect(
                CGRect(x: local.maxX - hz, y: local.maxY - hz, width: hz * 2, height: hz * 2),
                cursor: ResizeCursors.nesw
            )
            addCursorRect(
                CGRect(x: local.minX - hz, y: local.minY - hz, width: hz * 2, height: hz * 2),
                cursor: ResizeCursors.nesw
            )
        }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 1. 冻结快照打底：选区内显示的就是真实截图像素（原位预览零成本的关键）。
        context.interpolationQuality = .high
        context.draw(snapshot, in: bounds)

        // 2. 活动区域：选区（拖拽中或调整中）优先，其次悬停窗口。
        let selection = selectionInLocalCoords()
        var activeRect: CGRect?
        var labelText: String?
        if let selection {
            activeRect = selection
            labelText = sizeLabel(for: selection)
        } else if let hoveredWindow {
            let hoverRect = localRect(fromAppKitFrame: hoveredWindow.appKitFrame).intersection(bounds)
            if !hoverRect.isNull, hoverRect.width > 1, hoverRect.height > 1 {
                activeRect = hoverRect
                labelText = hoveredWindow.displayName
            }
        }

        // 3. 活动区域外压暗。
        NSColor.black.withAlphaComponent(dimmingAlpha).setFill()
        for rect in RectMath.dimmingRects(inside: bounds, excluding: activeRect ?? .null) {
            rect.fill()
        }

        // 4. adjusting：原位标注渲染（位于快照之上、边框之下）。
        if phase == .adjusting, let selection, let editState, regionPixelSize.width > 1, regionPixelSize.height > 1 {
            let mosaic = editState.mosaicImage()
            AnnotationRenderer.draw(
                editState.engine.annotations,
                in: context,
                imageSize: regionPixelSize,
                mosaicImage: mosaic,
                displayRect: selection
            )
            if let draft = draftAnnotation {
                AnnotationRenderer.draw(
                    [draft],
                    in: context,
                    imageSize: regionPixelSize,
                    mosaicImage: mosaic,
                    displayRect: selection
                )
            }
            if let selected = editState.selectedAnnotation,
               let boundsInImage = AnnotationRenderer.annotationBounds(selected, imageSize: regionPixelSize) {
                drawAnnotationSelectionFrame(boundsInImage, selection: selection)
            }
        }

        // 5. 活动区域边框 + 尺寸标签。
        if let activeRect, activeRect.width > 0, activeRect.height > 0 {
            let path = NSBezierPath(rect: activeRect)
            path.lineWidth = 2
            NSColor.controlAccentColor.setStroke()
            path.stroke()
            if let labelText {
                drawLabel(text: labelText, for: activeRect)
            }
        }

        // 6. adjusting：四角控制点。
        if phase == .adjusting, let selection {
            drawCornerHandles(selection)
        }
    }

    /// 调整控制点：四角 10pt 方块（白底描边，深浅背景可见）。
    private func drawCornerHandles(_ local: CGRect) {
        let size: CGFloat = 10
        for corner in [CGPoint(x: local.minX, y: local.maxY),
                       CGPoint(x: local.maxX, y: local.maxY),
                       CGPoint(x: local.minX, y: local.minY),
                       CGPoint(x: local.maxX, y: local.minY)] {
            let rect = CGRect(x: corner.x - size / 2, y: corner.y - size / 2, width: size, height: size)
            let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            NSColor.white.setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    /// 选中标注的高亮框（图片像素空间 → 视图坐标）。
    private func drawAnnotationSelectionFrame(_ boundsInImage: CGRect, selection: CGRect) {
        guard regionPixelSize.width > 0 else { return }
        let scale = selection.width / regionPixelSize.width
        let viewRect = CGRect(
            x: selection.minX + boundsInImage.minX * scale,
            y: selection.maxY - boundsInImage.maxY * scale,
            width: boundsInImage.width * scale,
            height: boundsInImage.height * scale
        )
        let path = NSBezierPath(rect: viewRect)
        path.lineWidth = 1.5
        NSColor.controlAccentColor.setStroke()
        path.stroke()
    }

    /// 选区标签显示最终图片的像素尺寸，便于与导出结果核对。
    private func sizeLabel(for selection: CGRect) -> String {
        let pixelWidth = Int((selection.width * geometry.scaleX).rounded())
        let pixelHeight = Int((selection.height * geometry.scaleY).rounded())
        return "\(pixelWidth) × \(pixelHeight)"
    }

    /// 全局逻辑选区 → 本视图局部坐标。内容视图铺满窗口，窗口坐标即视图坐标。
    private func selectionInLocalCoords() -> CGRect? {
        guard let globalSelection, let window else { return nil }
        return window.convertFromScreen(globalSelection)
    }

    private func localRect(fromAppKitFrame frame: CGRect) -> CGRect {
        guard let window else { return .null }
        return window.convertFromScreen(frame)
    }

    private func drawLabel(text: String, for rect: CGRect) {
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white
            ]
        )
        let padding: CGFloat = 6
        let boxSize = CGSize(
            width: attributed.size().width + padding * 2,
            height: attributed.size().height + padding * 2
        )
        let boxX = min(max(rect.minX, bounds.minX + 2), bounds.maxX - boxSize.width - 2)
        var boxY = rect.maxY + 8
        if boxY + boxSize.height > bounds.maxY {
            boxY = rect.minY - boxSize.height - 8
        }
        let boxRect = CGRect(origin: CGPoint(x: boxX, y: boxY), size: boxSize)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: boxRect, xRadius: 4, yRadius: 4).fill()
        attributed.draw(at: CGPoint(x: boxRect.minX + padding, y: boxRect.minY + padding))
    }

    // MARK: - 事件

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(globalPoint(for: event), event.clickCount)
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(globalPoint(for: event))
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(globalPoint(for: event))
    }

    override func keyDown(with event: NSEvent) {
        onKeyDown?(event)
    }

    /// 统一走 convertToScreen（AppKit 左下原点约定）。
    /// 注意：不要用 NSEvent.mouseLocation，其全局坐标为左上原点，约定不同。
    private func globalPoint(for event: NSEvent) -> CGPoint {
        guard let window else { return .zero }
        let windowPoint = convert(event.locationInWindow, from: nil)
        // NSWindow.convertToScreen 仅接受矩形；点包装为 zero-size rect 取 origin。
        return window.convertToScreen(CGRect(origin: windowPoint, size: .zero)).origin
    }
}
