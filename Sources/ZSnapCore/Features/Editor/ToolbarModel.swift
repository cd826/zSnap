import Combine
import Foundation

/// 工具栏抽象：编辑器窗口（EditorState）与覆盖层原位编辑（OverlayEditState）
/// 共用同一套 EditorToolbarView。只收敛工具栏所需的最小接口。
@MainActor
protocol ToolbarModel: ObservableObject {
    var tool: EditorTool { get set }
    var color: RGBAColor { get set }

    /// 拖拽圆钮位置（0~1）。对数映射到线宽 1~50pt，线性映射字号占比。
    var sizeT: CGFloat { get set }
    /// 当前线宽（逻辑 pt，1~50 连续）。
    /// 当前字号（绝对逻辑 pt）。
    var fontSizePt: CGFloat { get }
    var lineWidthPt: CGFloat { get }
    /// 线宽换算到图片像素（导出与渲染量纲）。
    var currentLineWidthPx: CGFloat { get }
    /// 字号换算到图片像素。
    var currentFontSizePx: CGFloat { get }

    var selectedAnnotationID: UUID? { get }
    var selectedAnnotation: Annotation? { get }

    /// 标注引擎（撤销/重做按钮可用性来自 canUndo/canRedo）。
    var engine: AnnotationEngine { get }

    func applyColorToSelected()
    func deleteSelected()
    func undo()
    func redo()
}
