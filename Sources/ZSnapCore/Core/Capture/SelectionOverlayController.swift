import AppKit
import Combine
import SwiftUI

/// 原位输出动作（V1.1）：调整阶段工具栏 / 快捷键触发的出口。
/// 控制器不自行 teardown，由协调器决定覆盖层关闭时机（保存取消可继续调整）。
enum RegionOutputAction {
    case copy
    case save
    case pin
    case edit
}

/// 一次选区会话：在每个显示器上放置覆盖窗口，聚合鼠标/键盘事件，
/// 以全局逻辑坐标维护选区，支持智能点击与（V1.1）原位预览调整。
///
/// 阶段流转：
/// - picking：拖拽后松开 → 有效选区时进入 adjusting（entersAdjusting = true）
///   或走 onFinish（长截图选区）；点击命中窗口 → onWindowCapture；点击空白 → onFinish（该屏全屏）；
/// - adjusting：移动/缩放选区、原位标注、工具栏输出（复制/保存/贴图/编辑）；
/// - 结束：Esc → onCancel（取消）；输出动作 → 协调器调用 dismiss()。
@MainActor
final class SelectionOverlayController: NSObject, NSTextFieldDelegate {
    /// 长截图选区完成 / 轻点全屏：选区（全局逻辑坐标）+ 该显示器快照。
    let onFinish: (CGRect, ScreenCaptureService.DisplaySnapshot) -> Void
    /// 点击命中窗口：交给协调器走 SCK 独立窗口截图。
    let onWindowCapture: (WindowInfo) -> Void
    let onCancel: () -> Void
    /// 区域选区完成 → 进入原位调整（覆盖层保持存活，选区可继续修正）。
    let onAdjustingBegin: (CGRect, ScreenCaptureService.DisplaySnapshot) -> Void
    /// 原位输出动作（复制/保存/贴图/编辑）+ 当前标注快照。
    let onRegionOutput: (RegionOutputAction, CGRect, ScreenCaptureService.DisplaySnapshot, [Annotation]) -> Void

    /// 是否在选区完成后进入原位调整（长截图选区直接进拼接会话，不进入）。
    private let entersAdjusting: Bool

    private let snapshots: [ScreenCaptureService.DisplaySnapshot]
    /// 会话开始时的窗口快照（z 序：从最前到最后）。
    private let windowList: [WindowInfo]
    private var windows: [OverlayWindow] = []
    private var views: [SelectionOverlayView] = []
    private var dragStartGlobal: CGPoint?
    private var hoveredWindow: WindowInfo?
    private var mouseMovedMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []

    // MARK: 阶段

    private enum Gesture {
        case resize(zone: RegionAdjustZone, originalRect: CGRect)
        case move(originalRect: CGRect, startGlobal: CGPoint)
        /// 携带手势起点时的原始标注副本：位移为"相对起点的总量"，
        /// 每帧必须对原始副本施加总位移（对引擎当前值累加会逐帧放大 → 标注飞出选区）。
        case annotationMove(original: Annotation, originImagePoint: CGPoint)
        case draw(startNormalized: CGPoint)
    }

    private struct AdjustingSession {
        let snapshot: ScreenCaptureService.DisplaySnapshot
        let originView: SelectionOverlayView
        let originWindow: OverlayWindow
        var selection: CGRect
        var gesture: Gesture?
    }

    private enum Phase {
        case picking
        case adjusting(AdjustingSession)
        case ended
    }

    private var phase: Phase = .picking

    // MARK: 原位编辑

    private var editState: OverlayEditState?
    private var toolbarHost: NSHostingView<EditorToolbarView<OverlayEditState>>?
    /// 工具栏固有尺寸变化观察（首帧布局后尺寸会增长，需跟随重排，否则文字被截断）。
    private var toolbarSizeObserver: NSKeyValueObservation?
    /// 进行中绘制（归一化坐标）。
    private var draftPoints: (start: CGPoint, end: CGPoint)?

    // MARK: OCR（V1.1）

    private let ocrSession = OCRSessionModel()
    private lazy var ocrPanel = OCRResultPanelController(model: ocrSession)

    /// 颜色/粗细弹层（进入 adjusting 时随编辑状态创建）。
    private var sizePopover: SizeColorPopoverController<OverlayEditState>?

    // 文字输入。
    private var activeTextField: NSTextField?
    private var pendingTextOriginNorm: CGPoint?
    private var discardPendingText = false
    /// 再编辑中的文字标注（nil = 新建输入）。
    private var editingAnnotationID: UUID?

    init(
        snapshots: [ScreenCaptureService.DisplaySnapshot],
        windows: [WindowInfo],
        entersAdjusting: Bool,
        onFinish: @escaping (CGRect, ScreenCaptureService.DisplaySnapshot) -> Void,
        onWindowCapture: @escaping (WindowInfo) -> Void,
        onAdjustingBegin: @escaping (CGRect, ScreenCaptureService.DisplaySnapshot) -> Void,
        onRegionOutput: @escaping (RegionOutputAction, CGRect, ScreenCaptureService.DisplaySnapshot, [Annotation]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.snapshots = snapshots
        self.windowList = windows
        self.entersAdjusting = entersAdjusting
        self.onFinish = onFinish
        self.onWindowCapture = onWindowCapture
        self.onAdjustingBegin = onAdjustingBegin
        self.onRegionOutput = onRegionOutput
        self.onCancel = onCancel
        super.init()
    }

    func begin() {
        for snapshot in snapshots {
            let window = OverlayWindow(
                contentRect: snapshot.geometry.logicalFrame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.hidesOnDeactivate = false
            window.acceptsMouseMovedEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.isReleasedWhenClosed = false

            let view = SelectionOverlayView(snapshot: snapshot.image, geometry: snapshot.geometry)
            view.frame = NSRect(origin: .zero, size: snapshot.geometry.logicalFrame.size)
            view.onMouseDown = { [weak self, weak view] point, clickCount in
                guard let view else { return }
                self?.handleMouseDown(point, clickCount: clickCount, in: view)
            }
            view.onMouseDragged = { [weak self] in self?.handleMouseDragged($0) }
            view.onMouseUp = { [weak self, weak view] point in
                guard let view else { return }
                self?.handleMouseUp(point, in: view)
            }
            view.onKeyDown = { [weak self] in self?.handleKeyDown($0) }
            window.contentView = view
            window.initialFirstResponder = view

            windows.append(window)
            views.append(view)
        }

        windows.forEach { $0.orderFrontRegardless() }
        windows.first?.makeKeyAndOrderFront(nil)
        if let firstWindow = windows.first, let firstView = views.first {
            firstWindow.makeFirstResponder(firstView)
        }
        NSApp.activate()
        NSCursor.crosshair.push()
        installHoverMonitor()
        Log.selection.info("选区会话开始，覆盖 \(self.windows.count) 个显示器，常规窗口 \(self.windowList.count) 个")
    }

    /// 用户取消（Esc / 取消按钮）：结束会话并通知协调器回 idle。
    func cancel() {
        guard !isEnded else { return }
        Log.selection.info("选区会话取消")
        endPhase()
        onCancel()
    }

    /// 协调器完成输出动作后关闭覆盖层（不触发 onCancel）。
    func dismiss() {
        guard !isEnded else { return }
        endPhase()
    }

    private var isEnded: Bool {
        if case .ended = phase { return true }
        return false
    }

    private func endPhase() {
        phase = .ended
        teardown()
    }

    // MARK: - 悬停高亮（智能点击，仅 picking 阶段）

    /// 鼠标移动事件经本应用分发；转换为全局逻辑坐标后做窗口命中测试。
    /// 仅 key window 能收到 mouseMoved，但坐标是全局的，跨屏命中不受影响。
    private func installHoverMonitor() {
        mouseMovedMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.handleHover(with: event)
            return event
        }
    }

    private func handleHover(with event: NSEvent) {
        guard case .picking = phase, dragStartGlobal == nil, let window = event.window else { return }
        let globalPoint = window.convertToScreen(CGRect(origin: event.locationInWindow, size: .zero)).origin

        let hit = WindowListService.topWindow(at: globalPoint, in: windowList)
        guard hit?.windowID != hoveredWindow?.windowID else { return }
        hoveredWindow = hit
        views.forEach { $0.setHovered(hit) }
    }

    // MARK: - 事件聚合

    private func indexOf(view: SelectionOverlayView?) -> Int? {
        guard let view else { return nil }
        return views.firstIndex { $0 === view }
    }

    private func handleMouseDown(_ point: CGPoint, clickCount: Int, in view: SelectionOverlayView) {
        switch phase {
        case .picking:
            dragStartGlobal = point
            // 立即命中测试：光标未移动（无 mouseMoved）直接点击时也能命中窗口。
            let hit = WindowListService.topWindow(at: point, in: windowList)
            if hit?.windowID != hoveredWindow?.windowID {
                hoveredWindow = hit
                views.forEach { $0.setHovered(hit) }
            }
            updateSelection(RectMath.normalizedRect(from: point, to: point))

        case .adjusting(var session):
            // 文字输入中：先结束输入，本次点击不再派发其他手势。
            if activeTextField != nil {
                commitTextInput()
                phase = .adjusting(session)
                return
            }
            let zone = RegionAdjuster.hitZone(at: point, in: session.selection, hotzone: SelectionOverlayView.adjustHotzone)
            switch zone {
            case .some(.interior):
                handleInteriorMouseDown(point, clickCount: clickCount, in: view, session: &session)
            case .some(let adjustZone):
                session.gesture = .resize(zone: adjustZone, originalRect: session.selection)
            case .none:
                break // 选区外：无操作
            }
            phase = .adjusting(session)

        case .ended:
            break
        }
    }

    /// adjusting 阶段选区内部的按下：任意工具下命中已有标注 → 选中并进入移动；
    /// 未命中才按工具分流（选择=移动选区 / 文字=输入 / 绘图工具=绘制新标注）。
    private func handleInteriorMouseDown(
        _ point: CGPoint,
        clickCount: Int,
        in view: SelectionOverlayView,
        session: inout AdjustingSession
    ) {
        let state = editState
        let tool = state?.tool ?? .select
        let imagePoint = imagePoint(fromGlobal: point, in: session)

        // 命中已有标注：无论当前何种工具，优先选中并可直接拖动；
        // 文字标注双击 = 进入再编辑。
        if let hit = hitTestAnnotation(at: imagePoint, in: session) {
            state?.selectedAnnotationID = hit.id
            if hit.type == .text, clickCount >= 2 {
                beginTextInput(in: view, session: session, editing: hit)
                return
            }
            state?.engine.beginBatch()
            session.gesture = .annotationMove(original: hit, originImagePoint: imagePoint)
            return
        }

        // 双击选区内部空白 = 复制并结束（决策 1，仅选择工具）。
        if tool == .select, clickCount >= 2 {
            Log.selection.info("双击选区 → 复制并结束")
            requestOutput(.copy)
            return
        }

        state?.selectedAnnotationID = nil // 开始新交互：取消旧选中态与蓝框
        switch tool {
        case .select:
            session.gesture = .move(originalRect: session.selection, startGlobal: point)

        case .text:
            beginTextInput(at: point, in: view, session: session)

        case .arrow, .rectangle, .ellipse, .mosaic:
            let normalized = normalizedPoint(from: point, in: session)
            draftPoints = (start: normalized, end: normalized)
            session.gesture = .draw(startNormalized: normalized)
            refreshDraft(in: session)
        }
    }

    private func handleMouseDragged(_ point: CGPoint) {
        switch phase {
        case .picking:
            guard let start = dragStartGlobal else { return }
            updateSelection(RectMath.normalizedRect(from: start, to: point))

        case .adjusting(var session):
            guard let gesture = session.gesture else { return }
            switch gesture {
            case .resize(let zone, let originalRect):
                let newRect = RegionAdjuster.resized(
                    from: originalRect,
                    zone: zone,
                    to: point,
                    bounds: session.snapshot.geometry.logicalFrame
                )
                if let newRect {
                    editState?.suspendMosaicRefresh = true // 拖动期间马赛克用旧缓存，松手后重算
                    applySelection(newRect, to: &session)
                }
            case .move(let originalRect, let startGlobal):
                let delta = CGPoint(x: point.x - startGlobal.x, y: point.y - startGlobal.y)
                let newRect = RegionAdjuster.moved(
                    from: originalRect,
                    by: delta,
                    within: session.snapshot.geometry.logicalFrame
                )
                editState?.suspendMosaicRefresh = true
                applySelection(newRect, to: &session)
            case .annotationMove(let original, let origin):
                moveAnnotation(original: original, origin: origin, to: point, in: session)
            case .draw:
                draftPoints?.end = normalizedPoint(from: point, in: session)
                refreshDraft(in: session)
            }
            phase = .adjusting(session)

        case .ended:
            break
        }
    }

    private func handleMouseUp(_ point: CGPoint, in view: SelectionOverlayView) {
        switch phase {
        case .picking:
            guard let start = dragStartGlobal else { return }
            dragStartGlobal = nil
            guard let index = indexOf(view: view) else { return }
            let geometry = snapshots[index].geometry

            let rect = RectMath.normalizedRect(from: start, to: point)
            guard !RectMath.isTapTooSmall(rect, threshold: 6) else {
                // 智能点击：命中窗口 → 窗口截图；空白处 → 该屏全屏。
                // 注意：必须在 teardown() 之前取值，teardown 会清空悬停状态。
                let tappedWindow = hoveredWindow
                phase = .ended
                teardown()
                if let hovered = tappedWindow {
                    Log.selection.info("点击命中窗口：\(hovered.displayName, privacy: .public)")
                    onWindowCapture(hovered)
                } else {
                    let snapshot = snapshots[index]
                    Log.selection.info("点击空白处 → 截取显示器 \(geometry.displayID) 全屏")
                    onFinish(geometry.logicalFrame, snapshot)
                }
                return
            }

            let snapshot = snapshots[index]
            // 选区限制在起始显示器内（跨屏选区先钳制，跨屏拼接属后续阶段）。
            let clamped = rect.intersection(geometry.logicalFrame)
            Log.selection.info(
                "选区完成：\(Int(clamped.minX)),\(Int(clamped.minY)) \(Int(clamped.width))×\(Int(clamped.height)) pt @ 显示器 \(geometry.displayID)"
            )

            if entersAdjusting {
                guard let originWindow = view.window as? OverlayWindow else { return }
                enterAdjusting(selection: clamped, snapshot: snapshot, originView: view, originWindow: originWindow)
            } else {
                phase = .ended
                teardown()
                onFinish(clamped, snapshot)
            }

        case .adjusting(var session):
            guard let gesture = session.gesture else { return }
            session.gesture = nil
            switch gesture {
            case .annotationMove:
                break // 撤销栈已在 beginBatch 压栈
            case .draw:
                finishDraft(in: session)
            case .resize, .move:
                editState?.suspendMosaicRefresh = false
                // 松手补一次最终定位：拖拽最后一帧工具栏可能停留在滞后位置。
                layoutToolbar(selection: session.selection)
            }
            phase = .adjusting(session)

        case .ended:
            break
        }
    }

    private func updateSelection(_ rect: CGRect?) {
        views.forEach { $0.setSelection(rect) }
    }

    // MARK: - adjusting：选区应用

    private func applySelection(_ rect: CGRect, to session: inout AdjustingSession) {
        session.selection = rect
        let pixelRect = ImageCoordinateConverter.pixelRect(fromGlobalRect: rect, in: session.snapshot.geometry)
        editState?.updateRegion(pixelRect: pixelRect, logicalSize: rect.size)
        for view in views {
            view.setSelection(rect)
            view.setRegionPixelSize(pixelRect.size)
        }
        // 显式传入当前选区定位工具栏：phase 尚未写回，回读会拿到上一步的选区（工具栏滞后/漂移的根因）。
        layoutToolbar(selection: rect)
        invalidateCursorRects()
    }

    private func invalidateCursorRects() {
        for (index, view) in views.enumerated() {
            _ = index
            view.window?.invalidateCursorRects(for:view)
        }
    }

    // MARK: - adjusting：进入原位调整

    private func enterAdjusting(
        selection: CGRect,
        snapshot: ScreenCaptureService.DisplaySnapshot,
        originView: SelectionOverlayView,
        originWindow: OverlayWindow
    ) {
        Log.selection.info("进入原位调整阶段")
        let state = OverlayEditState()
        state.regionCropProvider = { [weak self] in self?.currentCrop() }
        editState = state

        phase = .adjusting(AdjustingSession(
            snapshot: snapshot,
            originView: originView,
            originWindow: originWindow,
            selection: selection,
            gesture: nil
        ))

        let pixelRect = ImageCoordinateConverter.pixelRect(fromGlobalRect: selection, in: snapshot.geometry)
        for view in views {
            view.editState = state
            view.setPhase(.adjusting)
            view.setSelection(selection)
            view.setRegionPixelSize(pixelRect.size)
        }
        state.updateRegion(pixelRect: pixelRect, logicalSize: selection.size)

        // 状态变化 → 重绘 + 光标刷新。必须异步执行：objectWillChange 是 willSet 通知，
        // 同步读取发布属性会拿到旧值（编辑器画布同款处理）。
        state.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in self?.refreshFromState() }
            }
            .store(in: &cancellables)
        state.engine.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in self?.refreshFromState() }
            }
            .store(in: &cancellables)

        installToolbar(state: state, originWindow: originWindow)
        invalidateCursorRects()
        onAdjustingBegin(selection, snapshot)
    }

    private func refreshFromState() {
        for view in views {
            view.needsDisplay = true
            view.window?.invalidateCursorRects(for:view)
        }
    }

    // MARK: - adjusting：工具栏

    private func installToolbar(state: OverlayEditState, originWindow: OverlayWindow) {
        let popover = SizeColorPopoverController(model: state)
        sizePopover = popover
        let toolbar = EditorToolbarView(
            model: state,
            ocrModel: ocrSession,
            showsZoom: false,
            onCopy: { [weak self] in self?.requestOutput(.copy) },
            onSave: { [weak self] in self?.requestOutput(.save) },
            onPin: { [weak self] in self?.requestOutput(.pin) },
            onEdit: { [weak self] in self?.requestOutput(.edit) },
            onOCRTap: { [weak self] in self?.requestOCR() },
            onCancel: { [weak self] in self?.cancel() },
            onToolColorAnchor: { [weak popover, weak originWindow] anchorInWindow in
                guard let popover, let originWindow else { return }
                guard let anchorInWindow else {
                    popover.hide() // 选择/马赛克工具：收起弹层
                    return
                }
                popover.show(
                    anchor: SwiftUICoordinate.screenRect(fromGlobal: anchorInWindow, in: originWindow),
                    on: originWindow.screen
                )
            }
        )
        let host = NSHostingView(rootView: toolbar)
        host.sizingOptions = .intrinsicContentSize
        originWindow.contentView?.addSubview(host)
        toolbarHost = host
        // SwiftUI 首次布局后固有尺寸会增长（否则按钮文字被截断），跟随重排。
        toolbarSizeObserver = host.observe(\.intrinsicContentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.layoutToolbar()
            }
        }
        // SwiftUI 首次布局后尺寸才可用，下一轮再定位一次。
        DispatchQueue.main.async { [weak self] in self?.layoutToolbar() }
        layoutToolbar()
    }

    /// 工具栏位于选区正下方 8pt；贴底时移到上方；水平/垂直钳制在所在显示器内。
    /// selection 缺省时从 phase 回读（仅限 phase 已写回的场景，如安装后的兜底重排）。
    private func layoutToolbar(selection overrideSelection: CGRect? = nil) {
        guard case .adjusting(let session) = phase, let host = toolbarHost else { return }
        let size = host.fittingSize
        guard size.width > 1, size.height > 1 else { return }
        let frame = session.snapshot.geometry.logicalFrame
        let selection = overrideSelection ?? session.selection

        var x = selection.midX - size.width / 2
        x = max(frame.minX + 8, min(x, frame.maxX - size.width - 8))
        var y = selection.minY - size.height - 8
        if y < frame.minY + 4 {
            y = selection.maxY + 8
        }
        y = max(frame.minY + 4, min(y, frame.maxY - size.height - 4))

        let local = session.originWindow.convertFromScreen(CGRect(origin: CGPoint(x: x, y: y), size: size))
        host.frame = local
    }

    // MARK: - adjusting：坐标换算

    private func normalizedPoint(from globalPoint: CGPoint, in session: AdjustingSession) -> CGPoint {
        let selection = session.selection
        guard selection.width > 0, selection.height > 0 else { return .zero }
        return CGPoint(
            x: (globalPoint.x - selection.minX) / selection.width,
            y: (selection.maxY - globalPoint.y) / selection.height
        )
    }

    /// 全局逻辑点 → 选区图片像素点（y 向下）。
    private func imagePoint(fromGlobal globalPoint: CGPoint, in session: AdjustingSession) -> CGPoint {
        let normalized = normalizedPoint(from: globalPoint, in: session)
        let size = regionPixelSize(in: session)
        return CGPoint(x: normalized.x * size.width, y: normalized.y * size.height)
    }

    private func regionPixelSize(in session: AdjustingSession) -> CGSize {
        ImageCoordinateConverter.pixelRect(fromGlobalRect: session.selection, in: session.snapshot.geometry).size
    }

    /// 当前选区对冻结快照的裁剪（马赛克数据源 / 输出用）。
    private func currentCrop() -> CGImage? {
        guard case .adjusting(let session) = phase else { return nil }
        let pixelRect = ImageCoordinateConverter.pixelRect(fromGlobalRect: session.selection, in: session.snapshot.geometry)
        guard pixelRect.width > 0, pixelRect.height > 0 else { return nil }
        return session.snapshot.image.cropping(to: pixelRect)
    }

    // MARK: - adjusting：标注交互

    private func hitTestAnnotation(at imagePoint: CGPoint, in session: AdjustingSession) -> Annotation? {
        guard let state = editState else { return nil }
        let imageSize = regionPixelSize(in: session)
        for annotation in state.engine.annotations.reversed() {
            if AnnotationRenderer.isHit(annotation, at: imagePoint, imageSize: imageSize) {
                return annotation
            }
        }
        return nil
    }

    /// 标注拖动：对原始副本施加"相对手势起点的总位移"，与编辑器画布同一模式。
    private func moveAnnotation(
        original: Annotation,
        origin: CGPoint,
        to globalPoint: CGPoint,
        in session: AdjustingSession
    ) {
        guard let state = editState else { return }
        let size = regionPixelSize(in: session)
        let current = imagePoint(fromGlobal: globalPoint, in: session)
        let dx = (current.x - origin.x) / max(size.width, 1)
        let dy = (current.y - origin.y) / max(size.height, 1)
        var updated = original
        updated.normalizedPoints = original.normalizedPoints.map {
            CGPoint(x: $0.x + dx, y: $0.y + dy)
        }
        state.engine.updateWithoutHistory(updated)
    }

    private func makeDraftAnnotation(in session: AdjustingSession) -> Annotation? {
        guard let state = editState, let points = draftPoints else { return nil }
        let type: AnnotationType
        switch state.tool {
        case .arrow: type = .arrow
        case .rectangle: type = .rectangle
        case .ellipse: type = .ellipse
        case .mosaic: type = .mosaic
        default: return nil
        }
        return Annotation(
            type: type,
            color: state.color,
            lineWidth: state.currentLineWidthPx,
            normalizedPoints: [points.start, points.end],
            text: nil,
            fontSize: nil
        )
    }

    private func refreshDraft(in session: AdjustingSession) {
        let draft = makeDraftAnnotation(in: session)
        session.originView.draftAnnotation = draft
        session.originView.needsDisplay = true
    }

    private func finishDraft(in session: AdjustingSession) {
        defer {
            draftPoints = nil
            session.originView.draftAnnotation = nil
            session.originView.needsDisplay = true
        }
        guard let state = editState, let points = draftPoints else { return }
        let size = regionPixelSize(in: session)
        let distance = hypot(
            (points.end.x - points.start.x) * size.width,
            (points.end.y - points.start.y) * size.height
        )
        guard distance >= 3, let draft = makeDraftAnnotation(in: session) else { return }
        state.engine.add(draft)
    }

    // MARK: - adjusting：输出

    private func requestOutput(_ action: RegionOutputAction) {
        guard case .adjusting(let session) = phase else { return }
        commitTextInput()
        // 进行中的草稿不进入输出。
        draftPoints = nil
        session.originView.draftAnnotation = nil
        let annotations = editState?.engine.annotations ?? []
        Log.selection.info("原位输出：\(String(describing: action), privacy: .public)")
        onRegionOutput(action, session.selection, session.snapshot, annotations)
        // 输出后若覆盖层仍存活（如保存被取消），键盘焦点归还覆盖层。
        if case .adjusting = phase {
            session.originWindow.makeFirstResponder(session.originView)
        }
    }

    // MARK: - adjusting：OCR（V1.1）

    /// 本地 OCR：识别当前选区对冻结快照的裁剪（原图，不含标注图层）。
    /// 结果面板优先放工具栏下方，钳制在选区所在屏可见范围内。
    private func requestOCR() {
        guard case .adjusting(let session) = phase, let crop = currentCrop() else { return }
        ocrSession.start(image: crop)
        let anchor = toolbarScreenRect() ?? session.selection
        let screen = ScreenCaptureService.nsscreen(forDisplayID: session.snapshot.geometry.displayID)
        ocrPanel.show(anchorRect: anchor, on: screen)
    }

    private func toolbarScreenRect() -> CGRect? {
        guard let host = toolbarHost, let window = host.window else { return nil }
        return window.convertToScreen(host.frame)
    }

    // MARK: - adjusting：键盘

    private func handleKeyDown(_ event: NSEvent) {
        switch phase {
        case .picking:
            // Esc 取消；其余按键忽略。
            if event.keyCode == 53 {
                cancel()
            }
        case .adjusting:
            handleAdjustingKeyDown(event)
        case .ended:
            break
        }
    }

    private func handleAdjustingKeyDown(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        switch event.keyCode {
        case 53: // Esc
            if activeTextField != nil {
                discardTextInput()
            } else {
                cancel()
            }
        case 36: // Return：复制并结束（文字输入中由字段委托处理）
            if activeTextField == nil {
                requestOutput(.copy)
            }
        case 51, 117: // Delete / Forward Delete
            if activeTextField == nil {
                editState?.deleteSelected()
                refreshFromState()
            }
        case 123, 124, 125, 126: // 方向键微调（Shift = 10pt）
            if activeTextField == nil {
                let step: CGFloat = flags.contains(.shift) ? 10 : 1
                nudgeSelection(keyCode: event.keyCode, step: step)
            }
        default:
            guard flags.contains(.command), let key else {
                return // 未知按键忽略
            }
            switch key {
            case "z":
                if flags.contains(.shift) {
                    editState?.redo()
                } else {
                    editState?.undo()
                }
                refreshFromState()
            case "c":
                requestOutput(.copy)
            case "s":
                requestOutput(.save)
            default:
                break
            }
        }
    }

    private func nudgeSelection(keyCode: UInt16, step: CGFloat) {
        guard case .adjusting(var session) = phase else { return }
        let dx: CGFloat
        let dy: CGFloat
        switch keyCode {
        case 123: dx = -step; dy = 0
        case 124: dx = step; dy = 0
        case 125: dx = 0; dy = -step
        case 126: dx = 0; dy = step
        default: return
        }
        let newRect = RegionAdjuster.nudged(
            session.selection,
            dx: dx,
            dy: dy,
            within: session.snapshot.geometry.logicalFrame
        )
        applySelection(newRect, to: &session)
        phase = .adjusting(session)
    }

    // MARK: - adjusting：文字输入

    /// 文字输入：editing = nil 时新建（点击点为左上角）；否则再编辑（字段预填原文本、
    /// 位置与字号沿用该标注），提交时仅更新文本（清空回车 = 删除该标注）。
    private func beginTextInput(
        at globalPoint: CGPoint? = nil,
        in view: SelectionOverlayView,
        session: AdjustingSession,
        editing annotation: Annotation? = nil
    ) {
        guard activeTextField == nil, let state = editState else { return }
        let pixelWidth = max(regionPixelSize(in: session).width, 1)
        let selectionWidth = max(session.selection.width, 1)
        let displayScale = selectionWidth / pixelWidth // 图片像素 → 屏幕点
        let fieldFontSizePx = annotation?.fontSize ?? state.currentFontSizePx
        let fieldFontSize = max(10, fieldFontSizePx * displayScale)
        let fieldWidth: CGFloat = 260
        // 高度收紧贴字：避免 NSTextField 垂直居中导致输入所见与最终渲染错位。
        let fieldHeight = ceil(fieldFontSize * 1.4) + 2

        // 再编辑：字段左上角对齐标注插入点；新建：对齐点击点。
        let originGlobal: CGPoint
        if let annotation, let normalized = annotation.normalizedPoints.first {
            originGlobal = CGPoint(
                x: session.selection.minX + normalized.x * session.selection.width,
                y: session.selection.maxY - normalized.y * session.selection.height
            )
        } else {
            guard let globalPoint else { return }
            originGlobal = globalPoint
        }

        let window = view.window ?? session.originWindow
        let local = window.convertFromScreen(CGRect(origin: originGlobal, size: .zero)).origin
        // 点击点 = 文字块左上角（与渲染规则一致）；非翻转视图 → 字段顶边在点击处。
        var x = local.x
        var y = local.y - fieldHeight
        x = max(2, min(x, view.bounds.maxX - fieldWidth - 2))
        y = max(2, min(y, view.bounds.maxY - fieldHeight - 2))

        let field = NSTextField(frame: CGRect(x: x, y: y, width: fieldWidth, height: fieldHeight))
        field.isBordered = true
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: fieldFontSize, weight: .medium)
        field.placeholderString = annotation == nil ? "输入文字，回车确认" : ""
        if let text = annotation?.text {
            field.stringValue = text
        }
        field.delegate = self
        view.addSubview(field)
        window.makeFirstResponder(field)

        activeTextField = field
        pendingTextOriginNorm = normalizedPoint(from: originGlobal, in: session)
        editingAnnotationID = annotation?.id
        discardPendingText = false
    }

    private func commitTextInput() {
        guard let field = activeTextField else { return }
        let text = field.stringValue
        let originNorm = pendingTextOriginNorm
        let editingID = editingAnnotationID
        activeTextField = nil
        pendingTextOriginNorm = nil
        editingAnnotationID = nil
        field.removeFromSuperview()

        guard !discardPendingText, let state = editState else {
            restoreFirstResponder()
            return
        }

        // 再编辑：清空回车 = 删除该标注；否则仅更新文本（保留位置与字号）。
        if let editingID {
            guard let annotation = state.engine.annotations.first(where: { $0.id == editingID }) else {
                restoreFirstResponder()
                return
            }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.engine.remove(id: editingID)
            } else {
                var updated = annotation
                updated.text = text
                state.engine.update(updated)
            }
            restoreFirstResponder()
            refreshFromState()
            return
        }

        // 新建。
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let originNorm else {
            restoreFirstResponder()
            return
        }
        state.engine.add(Annotation(
            type: .text,
            color: state.color,
            lineWidth: 0,
            normalizedPoints: [originNorm],
            text: text,
            fontSize: state.currentFontSizePx
        ))
        restoreFirstResponder()
        refreshFromState()
    }

    private func discardTextInput() {
        discardPendingText = true
        activeTextField?.removeFromSuperview()
        activeTextField = nil
        pendingTextOriginNorm = nil
        editingAnnotationID = nil
        restoreFirstResponder()
    }

    private func restoreFirstResponder() {
        guard case .adjusting(let session) = phase else { return }
        session.originWindow.makeFirstResponder(session.originView)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if discardPendingText {
            discardTextInput()
        } else {
            commitTextInput()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            discardPendingText = true
            return false // 让字段正常结束编辑，随后走 discard 路径
        }
        return false
    }

    // MARK: - 清理

    private func teardown() {
        if let monitor = mouseMovedMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMovedMonitor = nil
        }
        ocrSession.cancel()
        ocrPanel.hide()
        sizePopover?.hide()
        sizePopover = nil
        cancellables.removeAll()
        toolbarSizeObserver?.invalidate()
        toolbarSizeObserver = nil
        toolbarHost?.removeFromSuperview()
        toolbarHost = nil
        activeTextField?.removeFromSuperview()
        activeTextField = nil
        pendingTextOriginNorm = nil
        editingAnnotationID = nil
        draftPoints = nil
        editState = nil
        hoveredWindow = nil
        views.removeAll()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        NSCursor.pop()
    }

    /// 无边框窗口默认不能成为 key window，必须重写才能接收 Esc 等键盘事件。
    private final class OverlayWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }
}
