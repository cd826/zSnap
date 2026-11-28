import XCTest
@testable import ZSnapCore

/// OCR 排版整理测试（规格书 3.7）：阅读顺序、行内排序、段落换行、多列不串行、CJK 拼接。
/// boundingBox 均为 Vision 归一化坐标（原点左下，y 向上）。
final class OCRLayoutAssemblerTests: XCTestCase {
    private func item(
        _ text: String,
        x: CGFloat, y: CGFloat, w: CGFloat = 0.2, h: CGFloat = 0.1
    ) -> OCRTextResult {
        // y 参数为底部（minY），高度 h。
        OCRTextResult(
            text: text,
            confidence: 0.9,
            boundingBox: CGRect(x: x, y: y, width: w, height: h)
        )
    }

    func testLinesSortedTopToBottom() {
        // 相邻行（间隙 0）→ 普通换行，顺序自上而下。
        let results = [
            item("第三行", x: 0.0, y: 0.6),
            item("第一行", x: 0.0, y: 0.8),
            item("第二行", x: 0.0, y: 0.7)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: results), "第一行\n第二行\n第三行")
    }

    func testSameLineSortedLeftToRight() {
        let results = [
            item("World", x: 0.7, y: 0.4),
            item("Hello", x: 0.1, y: 0.42)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: results), "Hello World")
    }

    func testParagraphGapInsertsBlankLine() {
        // 行高 0.1，行间空隙 0.2 > 1.5×0.1 → 段落空行。
        let results = [
            item("段落二", x: 0.0, y: 0.0),
            item("段落一", x: 0.0, y: 0.3)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: results), "段落一\n\n段落二")
    }

    func testAdjacentLinesNoBlankLine() {
        // 行间空隙 0 = 紧邻 → 普通换行。
        let results = [
            item("下句", x: 0.0, y: 0.0),
            item("上句", x: 0.0, y: 0.1)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: results), "上句\n下句")
    }

    func testMultiColumnRowsDoNotInterleave() {
        // 左右两列、三行（行距均匀）：按行归位（L1 与 R1 同行），不得出现 L1 L2 L3 R1 R2 R3 串行。
        let results = [
            item("L1", x: 0.05, y: 0.8), item("R1", x: 0.55, y: 0.8),
            item("L2", x: 0.05, y: 0.7), item("R2", x: 0.55, y: 0.7),
            item("L3", x: 0.05, y: 0.6), item("R3", x: 0.55, y: 0.6)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: results), "L1 R1\nL2 R2\nL3 R3")
    }

    func testCJKJoinedWithoutSpaceLatinWithSpace() {
        let cjk = [
            item("你好", x: 0.1, y: 0.4),
            item("世界", x: 0.6, y: 0.4)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: cjk), "你好世界")

        let latin = [
            item("Hello", x: 0.1, y: 0.4),
            item("World", x: 0.6, y: 0.4)
        ]
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: latin), "Hello World")
    }

    func testEmptyResultsProduceEmptyString() {
        XCTAssertEqual(OCRLayoutAssembler.assembleText(from: []), "")
    }

    func testSupportedLanguagesIntersection() {
        // 系统支持语言必然包含 zh-Hans 与 en-US（macOS 12+ Vision），交集应保留两者。
        let languages = OCRService.supportedLanguages(intersecting: ["zh-Hans", "en-US"])
        XCTAssertEqual(languages, ["zh-Hans", "en-US"])
    }
}
