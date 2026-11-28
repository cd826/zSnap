import CoreGraphics

/// 选区调整的热区部位（V1.1 原位调整）。
enum RegionAdjustZone: Equatable {
    case topLeft
    case topEdge
    case topRight
    case rightEdge
    case bottomRight
    case bottomEdge
    case bottomLeft
    case leftEdge
    case interior
}

/// 选区调整的纯几何运算：命中热区、角/边缩放、整体移动、键盘微调。
/// 输入输出均为全局逻辑坐标（AppKit，左下原点，y 向上）。
/// 不依赖 AppKit，保证可单元测试。
enum RegionAdjuster {
    /// 调整时选区的最小宽/高（逻辑 pt）。
    static let minSelectionSize: CGFloat = 10

    /// 命中测试：返回调整热区。角点命中半径 = hotzone；边缘命中带宽 = hotzone。
    /// 角点优先于边缘；仅当选区包含该点时才可能返回 interior；选区外返回 nil。
    static func hitZone(at point: CGPoint, in selection: CGRect, hotzone: CGFloat = 6) -> RegionAdjustZone? {
        guard selection.width > 0, selection.height > 0 else { return nil }

        // 角点优先（圆角半径判定，与贴图窗口四角一致）。
        let corners: [(RegionAdjustZone, CGPoint)] = [
            (.topLeft, CGPoint(x: selection.minX, y: selection.maxY)),
            (.topRight, CGPoint(x: selection.maxX, y: selection.maxY)),
            (.bottomLeft, CGPoint(x: selection.minX, y: selection.minY)),
            (.bottomRight, CGPoint(x: selection.maxX, y: selection.minY))
        ]
        for (zone, corner) in corners where hypot(point.x - corner.x, point.y - corner.y) <= hotzone {
            return zone
        }

        let inVerticalSpan = point.y >= selection.minY && point.y <= selection.maxY
        let inHorizontalSpan = point.x >= selection.minX && point.x <= selection.maxX
        if abs(point.x - selection.minX) <= hotzone, inVerticalSpan { return .leftEdge }
        if abs(point.x - selection.maxX) <= hotzone, inVerticalSpan { return .rightEdge }
        if abs(point.y - selection.maxY) <= hotzone, inHorizontalSpan { return .topEdge }
        if abs(point.y - selection.minY) <= hotzone, inHorizontalSpan { return .bottomEdge }

        return selection.contains(point) ? .interior : nil
    }

    /// 角/边缩放：对角/对边固定，拖动方向边界跟随 point，钳制在 bounds 内且不小于 minSize。
    /// 返回 nil 表示该热区无需缩放（interior）。
    static func resized(
        from original: CGRect,
        zone: RegionAdjustZone,
        to point: CGPoint,
        bounds: CGRect,
        minSize: CGFloat = RegionAdjuster.minSelectionSize
    ) -> CGRect? {
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch zone {
        case .leftEdge, .topLeft, .bottomLeft:
            minX = min(max(point.x, bounds.minX), maxX - minSize)
        case .rightEdge, .topRight, .bottomRight:
            maxX = max(min(point.x, bounds.maxX), minX + minSize)
        case .interior:
            return nil
        case .topEdge, .bottomEdge:
            break
        }

        switch zone {
        case .bottomEdge, .bottomLeft, .bottomRight:
            minY = min(max(point.y, bounds.minY), maxY - minSize)
        case .topEdge, .topLeft, .topRight:
            maxY = max(min(point.y, bounds.maxY), minY + minSize)
        case .interior:
            return nil
        case .leftEdge, .rightEdge:
            break
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 整体移动：选区尺寸不变，钳制在 bounds 内（选区始终不超出所在显示器）。
    static func moved(from original: CGRect, by delta: CGPoint, within bounds: CGRect) -> CGRect {
        var dx = delta.x
        var dy = delta.y
        dx = max(dx, bounds.minX - original.minX)
        dx = min(dx, bounds.maxX - original.maxX)
        dy = max(dy, bounds.minY - original.minY)
        dy = min(dy, bounds.maxY - original.maxY)
        return original.offsetBy(dx: dx, dy: dy)
    }

    /// 键盘微调：移动 1 步并钳制。
    static func nudged(_ rect: CGRect, dx: CGFloat, dy: CGFloat, within bounds: CGRect) -> CGRect {
        moved(from: rect, by: CGPoint(x: dx, y: dy), within: bounds)
    }
}
