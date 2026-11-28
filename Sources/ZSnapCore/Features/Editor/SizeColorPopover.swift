import AppKit
import SwiftUI

/// SwiftUI 与 AppKit 的坐标桥（非泛型，避免静态方法无法推断泛型参数）。
enum SwiftUICoordinate {
    /// SwiftUI GeometryReader `.global`（窗口坐标、y 自顶向下，UIKit 风格）
    /// → 屏幕坐标（AppKit，左下原点）。必须先做 y 翻转再 convertToScreen，
    /// 否则全屏窗口内上下镜像（弹层跑到屏幕对侧的实测根因）。
    static func screenRect(fromGlobal rect: CGRect, in window: NSWindow) -> CGRect {
        let contentHeight = window.contentView?.bounds.height ?? window.frame.height
        let appKitRect = CGRect(
            x: rect.minX,
            y: contentHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        return window.convertToScreen(appKitRect)
    }
}

/// 颜色 / 粗细弹层（Xnip 风格）：非激活 NSPanel，锚定在当前工具按钮正下方。
/// 不用 SwiftUI popover：无边框覆盖层窗口内 popover 锚定不可靠（V1.1 实测）。
/// 绘图工具激活期间常驻，由工具切换/会话结束控制显隐（不随点击画布收起）。
@MainActor
final class SizeColorPopoverController<Model: ToolbarModel>: NSObject {
    private let panel: NSPanel
    private var anchorScreenRect: CGRect = .zero

    private(set) var isVisible = false

    init(model: Model) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 230, height: 110),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // 高于覆盖层一级：同层级窗口的层内次序可能被系统重排（点击画布后弹层被遮罩盖住）。
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: SizeColorPopoverContent(model: model))
        // SwiftUI 首次布局后才有稳定尺寸。
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.panel.contentView else { return }
            self.panel.setContentSize(host.fittingSize)
        }
    }

    /// anchor：工具按钮的屏幕坐标矩形（AppKit，左下原点）。
    /// 绘图工具激活期间弹层常驻：重复调用 = 跟随按钮位置刷新。
    func show(anchor: CGRect, on screen: NSScreen?) {
        let wasVisible = isVisible
        anchorScreenRect = anchor
        Log.app.debug("弹层 show：visible=\(wasVisible) anchor=\(String(describing: anchor), privacy: .public)")
        if !wasVisible {
            panel.orderFrontRegardless()
            isVisible = true
            // 自定义取色的系统面板默认层级低于覆盖层，会被遮罩挡住。
            NSColorPanel.shared.level = .screenSaver
            positionPanel(on: screen)
            // SwiftUI 布局稳定后尺寸可能变化（首帧 fittingSize 偏小），校准一次。
            DispatchQueue.main.async { [weak self] in
                self?.positionPanel(on: screen)
            }
        } else {
            positionPanel(on: screen)
        }
    }

    private func positionPanel(on screen: NSScreen?) {
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = panel.frame.size
        let anchor = anchorScreenRect

        var x: CGFloat
        var y: CGFloat
        if anchor.width > 1 {
            // 按钮正下方，水平居中对齐按钮；贴底时翻到上方。
            x = anchor.midX - size.width / 2
            y = anchor.minY - size.height - 8
            if y < visible.minY + 4 {
                y = anchor.maxY + 8
            }
        } else {
            x = visible.midX - size.width / 2
            y = visible.midY - size.height / 2
        }
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))
        y = max(visible.minY + 4, min(y, visible.maxY - size.height - 4))

        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        Log.app.debug("弹层 hide（调用栈见附件日志）")
        panel.orderOut(nil)
    }
}

/// 弹层内容：拖拽圆钮（连续调节线宽 1~50pt 与字号）+ 4×2 色点阵（末格自定义）。
struct SizeColorPopoverContent<Model: ToolbarModel>: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                SizeKnobView(model: model)
                Divider()
                    .frame(height: 48)
                ColorGridView(model: model)
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                )
        )
    }

    private var caption: String {
        let width = model.lineWidthPt
        let widthDisplay = width < 10 ? String(format: "%.1f", width) : String(format: "%.0f", width)
        let fontDisplay = String(format: "%.0f", model.fontSizePt)
        return "线宽 \(widthDisplay) pt · 字号 \(fontDisplay) pt"
    }
}

/// 拖拽圆钮：按住上下拖动，连续调节线宽（1~50pt 对数映射）与字号占比。
struct SizeKnobView<Model: ToolbarModel>: View {
    @ObservedObject var model: Model

    @State private var dragBaseT: CGFloat?

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(Color.primary.opacity(0.25), lineWidth: 1.5)
                .frame(width: 40, height: 40)
            Circle()
                .fill(Color.primary)
                .frame(width: 4 + clampedT * 10, height: 4 + clampedT * 10)
        }
        .contentShape(Circle())
        .gesture(dragGesture)
        .help("按住上下拖动：调节线宽与字号（向上增大）")
    }

    private var clampedT: CGFloat {
        max(0, min(1, model.sizeT))
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                // 拖拽起点压栈一次撤销（有选中标注时整段拖拽一条记录）。
                if dragBaseT == nil {
                    dragBaseT = clampedT
                    if model.selectedAnnotation != nil {
                        model.engine.beginBatch()
                    }
                }
                let base = dragBaseT ?? clampedT
                model.sizeT = max(0, min(1, base - value.translation.height / 140))
                applyToSelected()
            }
            .onEnded { _ in
                dragBaseT = nil
            }
    }

    /// 实时应用到选中标注（不经撤销栈；整段拖拽共用 beginBatch 的一条记录）。
    private func applyToSelected() {
        guard var selected = model.selectedAnnotation else { return }
        switch selected.type {
        case .text:
            selected.fontSize = model.currentFontSizePx
            model.engine.updateWithoutHistory(selected)
        case .arrow, .rectangle, .ellipse:
            selected.lineWidth = model.currentLineWidthPx
            model.engine.updateWithoutHistory(selected)
        case .mosaic:
            break // 马赛克无粗细概念
        }
    }
}

/// 色点名称（泛型类型不能声明静态存储属性 → 收敛到文件级）。
private enum ColorGridLocale {
    static let colorNames = ["红色", "橙色", "黄色", "绿色", "蓝色", "白色", "黑色"]
}

/// 4×2 色点阵：7 标准色 + 第 8 格自定义取色器。
struct ColorGridView<Model: ToolbarModel>: View {
    @ObservedObject var model: Model

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(26)), count: 4), spacing: 8) {
            ForEach(Array(RGBAColor.palette.enumerated()), id: \.offset) { index, paletteColor in
                Button {
                    model.color = paletteColor
                    model.applyColorToSelected()
                } label: {
                    Circle()
                        .fill(Color(red: paletteColor.red, green: paletteColor.green, blue: paletteColor.blue))
                        .frame(width: 22, height: 22)
                        .overlay(
                            Circle().strokeBorder(
                                model.color == paletteColor ? Color.accentColor : Color.primary.opacity(0.15),
                                lineWidth: model.color == paletteColor ? 2 : 1
                            )
                        )
                }
                .buttonStyle(.plain)
                .help(ColorGridLocale.colorNames[index])
            }
            ColorPicker("", selection: Binding(
                get: {
                    Color(red: model.color.red, green: model.color.green, blue: model.color.blue)
                },
                set: { newValue in
                    if let components = newValue.rgbaComponents {
                        model.color = RGBAColor(
                            red: Double(components.r),
                            green: Double(components.g),
                            blue: Double(components.b)
                        )
                        model.applyColorToSelected()
                    }
                }
            ), supportsOpacity: false)
            .labelsHidden()
            .fixedSize()
            .help("自定义颜色")
        }
    }
}
