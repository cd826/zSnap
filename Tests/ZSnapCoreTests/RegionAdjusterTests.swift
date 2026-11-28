import XCTest
@testable import ZSnapCore

/// 选区原位调整的纯几何运算（V1.1 需求 2.4：角/边缩放、移动、约束）。
/// 坐标系：AppKit 全局逻辑坐标（左下原点，y 向上），top = maxY。
final class RegionAdjusterTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let selection = CGRect(x: 100, y: 100, width: 200, height: 150) // maxX=300, maxY=250

    // MARK: 命中测试

    func testHitZoneCorners() {
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 102, y: 248), in: selection), .topLeft)
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 298, y: 248), in: selection), .topRight)
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 102, y: 102), in: selection), .bottomLeft)
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 298, y: 102), in: selection), .bottomRight)
    }

    func testHitZoneEdges() {
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 97, y: 175), in: selection), .leftEdge)
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 303, y: 175), in: selection), .rightEdge)
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 200, y: 253), in: selection), .topEdge)
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 200, y: 97), in: selection), .bottomEdge)
    }

    func testHitZoneInteriorAndOutside() {
        XCTAssertEqual(RegionAdjuster.hitZone(at: CGPoint(x: 200, y: 175), in: selection), .interior)
        XCTAssertNil(RegionAdjuster.hitZone(at: CGPoint(x: 400, y: 175), in: selection))
        XCTAssertNil(RegionAdjuster.hitZone(at: CGPoint(x: 50, y: 400), in: selection))
    }

    // MARK: 边缘缩放

    func testResizeLeftEdgeKeepsRightEdgeFixed() {
        let result = RegionAdjuster.resized(
            from: selection, zone: .leftEdge, to: CGPoint(x: 80, y: 175), bounds: bounds
        )
        XCTAssertEqual(result, CGRect(x: 80, y: 100, width: 220, height: 150))
    }

    func testResizeRightEdgeSingleAxis() {
        let result = RegionAdjuster.resized(
            from: selection, zone: .rightEdge, to: CGPoint(x: 500, y: 999), bounds: bounds
        )
        XCTAssertEqual(result, CGRect(x: 100, y: 100, width: 400, height: 150))
    }

    func testResizeTopEdgeClampsToScreen() {
        let result = RegionAdjuster.resized(
            from: selection, zone: .topEdge, to: CGPoint(x: 200, y: 900), bounds: bounds
        )
        XCTAssertEqual(result, CGRect(x: 100, y: 100, width: 200, height: 500))
    }

    // MARK: 角点缩放

    func testResizeTopRightCornerAdjustsBothAxes() {
        let result = RegionAdjuster.resized(
            from: selection, zone: .topRight, to: CGPoint(x: 400, y: 300), bounds: bounds
        )
        XCTAssertEqual(result, CGRect(x: 100, y: 100, width: 300, height: 200))
    }

    func testResizeBottomLeftCornerAnchorsOppositeCorner() {
        let result = RegionAdjuster.resized(
            from: selection, zone: .bottomLeft, to: CGPoint(x: 50, y: 60), bounds: bounds
        )
        XCTAssertEqual(result, CGRect(x: 50, y: 60, width: 250, height: 190))
    }

    // MARK: 约束

    func testResizeRespectsMinSizeAndNeverFlips() {
        // 左边缘拖过右边界 → 钳制在最小宽度，不翻转。
        let result = RegionAdjuster.resized(
            from: selection, zone: .leftEdge, to: CGPoint(x: 500, y: 175), bounds: bounds
        )
        XCTAssertEqual(result?.width ?? 0, RegionAdjuster.minSelectionSize, accuracy: 0.001)
        XCTAssertEqual(result?.minX ?? 0, selection.maxX - RegionAdjuster.minSelectionSize, accuracy: 0.001)
    }

    func testResizeInteriorReturnsNil() {
        XCTAssertNil(RegionAdjuster.resized(
            from: selection, zone: .interior, to: CGPoint(x: 150, y: 150), bounds: bounds
        ))
    }

    // MARK: 整体移动

    func testMoveFollowsDelta() {
        let result = RegionAdjuster.moved(
            from: selection, by: CGPoint(x: 500, y: 0), within: bounds
        )
        XCTAssertEqual(result, CGRect(x: 600, y: 100, width: 200, height: 150))
    }

    func testMoveClampsWithinBounds() {
        let overshoot = RegionAdjuster.moved(
            from: selection, by: CGPoint(x: 5000, y: 0), within: bounds
        )
        XCTAssertEqual(overshoot.maxX, bounds.maxX, accuracy: 0.001)

        let undershoot = RegionAdjuster.moved(
            from: selection, by: CGPoint(x: -5000, y: -5000), within: bounds
        )
        XCTAssertEqual(undershoot.minX, bounds.minX, accuracy: 0.001)
        XCTAssertEqual(undershoot.minY, bounds.minY, accuracy: 0.001)
    }

    // MARK: 键盘微调

    func testNudgeMovesByStep() {
        let result = RegionAdjuster.nudged(selection, dx: 1, dy: -1, within: bounds)
        XCTAssertEqual(result, CGRect(x: 101, y: 99, width: 200, height: 150))
    }
}
