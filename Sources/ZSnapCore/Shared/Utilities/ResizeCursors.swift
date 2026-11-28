import AppKit

/// 自绘对角缩放光标（系统无内置对角光标，用 SF Symbol 图生成）。
/// 黑色符号 + 白色柔边，深浅背景均可见。贴图窗口与选区原位调整共用。
enum ResizeCursors {
    /// ↖↘ 方向（左上-右下）。
    static let nwse = makeDiagonalCursor(symbol: "arrow.up.left.and.arrow.down.right")
    /// ↗↙ 方向（右上-左下）。
    static let nesw = makeDiagonalCursor(symbol: "arrow.up.right.and.arrow.down.left")

    private static func makeDiagonalCursor(symbol name: String) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)) else {
                return false
            }
            NSGraphicsContext.current?.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.white
            shadow.shadowOffset = .zero
            shadow.shadowBlurRadius = 2
            shadow.set()
            NSColor.black.set()
            symbol.draw(in: NSRect(x: 2, y: 2, width: 14, height: 14))
            NSGraphicsContext.current?.restoreGraphicsState()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 9, y: 9))
    }
}
