import CoreGraphics
import Foundation

/// OCR 结果排版整理（纯函数，规格书 3.7）：
/// 按 y 区间重叠聚行 → 行内按 x 排序 → 行间距 > 1.5×平均行高插入段落空行。
/// 输入 boundingBox 为 Vision 归一化坐标（原点左下，y 向上）。
enum OCRLayoutAssembler {
    static func assembleText(from results: [OCRTextResult]) -> String {
        guard !results.isEmpty else { return "" }
        let lines = clusterLines(from: results)
        let averageHeight = results.map { $0.boundingBox.height }.reduce(0, +) / CGFloat(results.count)
        let paragraphGap = averageHeight * 1.5

        var output: [String] = []
        var previousLineBottom: CGFloat?
        for line in lines {
            if let previousBottom = previousLineBottom {
                let top = line.map { $0.boundingBox.maxY }.max() ?? 0
                if previousBottom - top > paragraphGap {
                    output.append("") // 段落空行
                }
            }
            output.append(joinedLine(line))
            previousLineBottom = line.map { $0.boundingBox.minY }.min()
        }
        return output.joined(separator: "\n")
    }

    // MARK: - 聚行

    /// 按 y 区间重叠聚成行（保证不同行内容不串行），行内按 x 从左到右。
    static func clusterLines(from results: [OCRTextResult]) -> [[OCRTextResult]] {
        let sorted = results.sorted { $0.boundingBox.maxY > $1.boundingBox.maxY } // 顶部在先
        var lines: [[OCRTextResult]] = []
        var current: [OCRTextResult] = []
        var currentSpan: (minY: CGFloat, maxY: CGFloat)?

        func flush() {
            guard !current.isEmpty else { return }
            lines.append(current.sorted { $0.boundingBox.minX < $1.boundingBox.minX })
            current = []
            currentSpan = nil
        }

        for item in sorted {
            let box = item.boundingBox
            if let span = currentSpan {
                let overlap = min(box.maxY, span.maxY) - max(box.minY, span.minY)
                let ratio = box.height > 0 ? overlap / box.height : 0
                if ratio >= 0.5 {
                    current.append(item)
                    currentSpan = (min(span.minY, box.minY), max(span.maxY, box.maxY))
                    continue
                }
                flush()
            }
            current = [item]
            currentSpan = (box.minY, box.maxY)
        }
        flush()
        return lines
    }

    // MARK: - 行内拼接

    private static func joinedLine(_ line: [OCRTextResult]) -> String {
        guard let first = line.first else { return "" }
        var text = first.text
        for item in line.dropFirst() {
            text += joinSeparator(before: text, after: item.text) + item.text
        }
        return text
    }

    /// CJK 相邻不加分隔，拉丁词间加空格（简单启发式，不做复杂版面分析）。
    static func joinSeparator(before: String, after: String) -> String {
        let lastIsCJK = before.last.map { isCJK(String($0)) } ?? false
        let firstIsCJK = after.first.map { isCJK(String($0)) } ?? false
        return (lastIsCJK || firstIsCJK) ? "" : " "
    }

    /// 是否 CJK 字符（含 CJK 标点、全角符号、谚文）。
    static func isCJK(_ text: String) -> Bool {
        guard let scalar = text.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x2E80...0x2EFF, // 部首
             0x3000...0x303F, // CJK 标点
             0x3130...0x318F, // 谚文兼容字母
             0x3400...0x4DBF, // 扩展 A
             0x4E00...0x9FFF, // CJK 统一表意
             0xAC00...0xD7AF, // 谚文音节
             0xF900...0xFAFF, // 兼容表意文字
             0xFF00...0xFFEF: // 全角形式
            return true
        default:
            return false
        }
    }
}
