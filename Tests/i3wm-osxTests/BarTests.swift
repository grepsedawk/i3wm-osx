import AppKit
import ApplicationServices
import XCTest
@testable import i3wm_osx

final class BarTests: XCTestCase {
    private let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private let statusColor = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)

    func testFullscreenWindowOnlyCoversItsOwnDisplay() {
        let primary = CGRect(x: 0, y: 0, width: 1696, height: 1060)
        let secondary = CGRect(x: -1440, y: -120, width: 1440, height: 900)
        func window(_ frame: CGRect, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
            [kCGWindowBounds as String: frame.dictionaryRepresentation,
             kCGWindowLayer as String: layer,
             kCGWindowAlpha as String: alpha]
        }
        let otherWindows = [window(primary, layer: 25), window(primary, alpha: 0),
                            window(primary.insetBy(dx: 0, dy: 14))]
        let fullscreenFrames = onscreenAppWindowFrames([window(secondary)] + otherWindows)
        XCTAssertEqual([primary, secondary].filter { fullscreenFrames.contains($0) }, [secondary])

        let restoredFrames = onscreenAppWindowFrames(otherWindows)
        XCTAssertFalse([primary, secondary].contains { restoredFrames.contains($0) })
    }

    func testPlainBlockPreservesDefaultsAndBlockColor() throws {
        let block = try XCTUnwrap(parseStatusBlocks("""
        [{"full_text":"plain &amp; text","color":"#112233"}]
        """)?.first)

        XCTAssertEqual(block.text, "plain &amp; text")
        XCTAssertNil(block.markup)
        XCTAssertTrue(block.separator)
        XCTAssertNil(block.separatorBlockWidth)
        XCTAssertEqual(block.boundaryWidth(separatorGlyphWidth: 7), 23)

        let attributed = block.attributedText(font: font, defaultColor: statusColor)
        XCTAssertEqual(attributed.string, "plain &amp; text")
        assertColor(attributed, at: 0, hex: 0x112233)
    }

    func testNoneMarkupRemainsPlainText() throws {
        let block = try XCTUnwrap(parseStatusBlocks("""
        [{"full_text":"<span color='#ff0000'>literal</span>","markup":"none"}]
        """)?.first)

        let attributed = block.attributedText(font: font, defaultColor: statusColor)
        XCTAssertEqual(attributed.string, "<span color='#ff0000'>literal</span>")
        assertColor(attributed, at: 0, color: statusColor)
    }

    func testAdjacentAndNestedColorSpans() throws {
        let block = try XCTUnwrap(parseStatusBlocks("""
        [{
          "full_text":"base <span color='#50fa7b'>green <span foreground='#ff555580'>red</span> green</span> base",
          "markup":"pango",
          "color":"#6272a4"
        }]
        """)?.first)
        let attributed = block.attributedText(font: font, defaultColor: statusColor)

        XCTAssertEqual(attributed.string, "base green red green base")
        assertColor(attributed, in: "base", occurrence: 1, hex: 0x6272a4)
        assertColor(attributed, in: "green", occurrence: 1, hex: 0x50fa7b)
        assertColor(attributed, in: "red", occurrence: 1, hex: 0xff5555, alpha: 0x80)
        assertColor(attributed, in: "green", occurrence: 2, hex: 0x50fa7b)
        assertColor(attributed, in: "base", occurrence: 2, hex: 0x6272a4)
    }

    func testSingleAndDoubleQuotedAttributes() throws {
        let block = try XCTUnwrap(parseStatusBlocks("""
        [{
          "full_text":"<span color='#50fa7b'>single</span><span foreground=\\\"#ff5555\\\">double</span>",
          "markup":"pango"
        }]
        """)?.first)
        let attributed = block.attributedText(font: font, defaultColor: statusColor)

        XCTAssertEqual(attributed.string, "singledouble")
        assertColor(attributed, in: "single", occurrence: 1, hex: 0x50fa7b)
        assertColor(attributed, in: "double", occurrence: 1, hex: 0xff5555)
    }

    func testPangoMarkupDecodesEntities() throws {
        let block = try XCTUnwrap(parseStatusBlocks("""
        [{
          "full_text":"Tom &amp; Jerry &lt;3 &quot;yes&quot; &apos;ok&apos; &#33;",
          "markup":"pango"
        }]
        """)?.first)

        XCTAssertEqual(
            block.attributedText(font: font, defaultColor: statusColor).string,
            "Tom & Jerry <3 \"yes\" 'ok' !"
        )
    }

    func testMalformedMarkupFallsBackToLiteralText() throws {
        let source = "<span color='#50fa7b'>broken"
        let block = try XCTUnwrap(parseStatusBlocks("""
        [{"full_text":"\(source)","markup":"pango","color":"#ff5555"}]
        """)?.first)
        let attributed = block.attributedText(font: font, defaultColor: statusColor)

        XCTAssertEqual(attributed.string, source)
        assertColor(attributed, at: 0, hex: 0xff5555)
    }

    func testDisabledSeparatorWithZeroWidthHasNoBoundaryGap() throws {
        let blocks = try XCTUnwrap(parseStatusBlocks("""
        [
          {
            "full_text": "✨7d 52%/",
            "color": "#50fa7b",
            "separator": false,
            "separator_block_width": 0
          },
          {
            "full_text": "+9%",
            "color": "#ff5555"
          }
        ]
        """))

        XCTAssertFalse(blocks[0].separator)
        XCTAssertEqual(blocks[0].boundaryWidth(separatorGlyphWidth: 7), 0)

        let widths = blocks.map {
            $0.attributedText(font: font, defaultColor: statusColor).size().width
        }
        let layout = statusLayout(
            blocks: blocks,
            textWidths: widths,
            separatorGlyphWidth: 7,
            rightEdge: 100
        )
        let right = try XCTUnwrap(layout.first { $0.blockIndex == 1 })
        let left = try XCTUnwrap(layout.first { $0.blockIndex == 0 })
        XCTAssertEqual(left.textX + widths[0], right.textX, accuracy: 0.0001)
        XCTAssertNil(right.separatorX)
    }

    func testDefaultSeparatorPreservesLegacyWidth() throws {
        let blocks = try XCTUnwrap(parseStatusBlocks("""
        [{"full_text":"left"},{"full_text":"right"}]
        """))

        XCTAssertTrue(blocks[0].separator)
        XCTAssertEqual(blocks[0].boundaryWidth(separatorGlyphWidth: 7), 23)

        let layout = statusLayout(
            blocks: blocks,
            textWidths: [10, 20],
            separatorGlyphWidth: 7,
            rightEdge: 100
        )
        let right = try XCTUnwrap(layout.first { $0.blockIndex == 1 })
        let left = try XCTUnwrap(layout.first { $0.blockIndex == 0 })
        let separatorX = try XCTUnwrap(right.separatorX)
        XCTAssertEqual(left.textX, 47)
        XCTAssertEqual(separatorX - (left.textX + 10), 8)
        XCTAssertEqual(right.textX - (separatorX + 7), 8)
    }

    func testSeparatorOwnershipWhileRenderingRightToLeft() throws {
        let blocks = try XCTUnwrap(parseStatusBlocks("""
        [
          {"full_text":"A","separator":false,"separator_block_width":3},
          {"full_text":"B","separator":true,"separator_block_width":11},
          {"full_text":"C","separator":false,"separator_block_width":19}
        ]
        """))
        let layout = statusLayout(
            blocks: blocks,
            textWidths: [10, 20, 30],
            separatorGlyphWidth: 7,
            rightEdge: 100
        )

        XCTAssertEqual(layout.map(\.blockIndex), [2, 1, 0])
        XCTAssertEqual(layout.map(\.textX), [70, 39, 26])
        XCTAssertEqual(layout.map(\.separatorX), [61, nil, nil])
    }

    func testSingleBlockHasNoBoundaryGapOrSeparator() {
        let layout = statusLayout(
            blocks: [StatusBlock(text: "only", color: nil, separatorBlockWidth: 19)],
            textWidths: [30],
            separatorGlyphWidth: 7,
            rightEdge: 100
        )

        XCTAssertEqual(layout.map(\.blockIndex), [0])
        XCTAssertEqual(layout.map(\.textX), [70])
        XCTAssertEqual(layout.map(\.separatorX), [nil])
    }

    func testEmptyStatusHasNoLayout() {
        XCTAssertTrue(statusLayout(
            blocks: [],
            textWidths: [],
            separatorGlyphWidth: 7,
            rightEdge: 100
        ).isEmpty)
    }

    func testMismatchedTextWidthsHaveNoLayout() {
        XCTAssertTrue(statusLayout(
            blocks: [StatusBlock(text: "only", color: nil)],
            textWidths: [],
            separatorGlyphWidth: 7,
            rightEdge: 100
        ).isEmpty)
    }

    func testBooleanSeparatorWidthIsIgnored() throws {
        let blocks = try XCTUnwrap(parseStatusBlocks("""
        [
          {"full_text":"false","separator_block_width":false},
          {"full_text":"true","separator_block_width":true}
        ]
        """))

        XCTAssertNil(blocks[0].separatorBlockWidth)
        XCTAssertNil(blocks[1].separatorBlockWidth)
    }

    func testBothAcceptancePayloadsProduceSameAttributedStatus() throws {
        let twoBlocks = try XCTUnwrap(parseStatusBlocks("""
        [
          {
            "full_text": "✨7d 52%/",
            "color": "#50fa7b",
            "separator": false,
            "separator_block_width": 0
          },
          {
            "full_text": "+9%",
            "color": "#ff5555"
          }
        ]
        """))
        let oneBlock = try XCTUnwrap(parseStatusBlocks("""
        [{
          "full_text": "<span color='#50fa7b'>✨7d 52%/</span><span color='#ff5555'>+9%</span>",
          "markup": "pango"
        }]
        """)?.first)

        let combined = NSMutableAttributedString(string: "")
        for block in twoBlocks {
            combined.append(block.attributedText(font: font, defaultColor: statusColor))
        }
        let pango = oneBlock.attributedText(font: font, defaultColor: statusColor)

        XCTAssertEqual(combined.string, "✨7d 52%/+9%")
        XCTAssertEqual(pango.string, combined.string)
        assertColor(combined, in: "7d", occurrence: 1, hex: 0x50fa7b)
        assertColor(combined, in: "+9%", occurrence: 1, hex: 0xff5555)
        assertColor(pango, in: "7d", occurrence: 1, hex: 0x50fa7b)
        assertColor(pango, in: "+9%", occurrence: 1, hex: 0xff5555)
        XCTAssertEqual(twoBlocks[0].boundaryWidth(separatorGlyphWidth: 7), 0)
    }

    func testIconFieldParsingAndWhitespaceTrimming() throws {
        let blocks = try XCTUnwrap(parseStatusBlocks("""
        [
          {"full_text":"","icon":" ~/.config/i3wm-osx/icons/claude.png ","separator":false,"separator_block_width":6},
          {"full_text":"42%","icon":"   "},
          {"full_text":"ok"}
        ]
        """))

        XCTAssertEqual(blocks[0].icon, "~/.config/i3wm-osx/icons/claude.png")
        XCTAssertNil(blocks[1].icon)
        XCTAssertNil(blocks[2].icon)
    }

    func testRenderStatusBlocksHandlesIconOnlyIconWithTextAndMissingIcon() throws {
        let squareIcon = NSImage(size: NSSize(width: 64, height: 64))
        let wideIcon = NSImage(size: NSSize(width: 64, height: 32))
        let blocks = try XCTUnwrap(parseStatusBlocks("""
        [
          {"full_text":"","icon":"claude.png","separator":false,"separator_block_width":6},
          {"full_text":"42%","icon":"wide.png"},
          {"full_text":"","icon":"missing.png"},
          {"full_text":"fallback","icon":"missing.png"}
        ]
        """))

        let rendered = renderStatusBlocks(
            blocks,
            font: font,
            defaultColor: statusColor,
            barHeight: 28,
            iconLoader: { path in
                switch path {
                case "claude.png": return squareIcon
                case "wide.png": return wideIcon
                default: return nil
                }
            }
        )

        XCTAssertEqual(rendered.count, 3)

        let expectedHeight = statusIconDrawSize(imageSize: squareIcon.size, font: font, barHeight: 28).height
        XCTAssertEqual(rendered[0].iconSize, NSSize(width: expectedHeight, height: expectedHeight))
        XCTAssertNil(rendered[0].attributedText)
        XCTAssertEqual(rendered[0].totalWidth, expectedHeight, accuracy: 0.0001)

        XCTAssertEqual(rendered[1].iconSize, NSSize(width: expectedHeight * 2, height: expectedHeight))
        XCTAssertEqual(rendered[1].attributedText?.string, "42%")
        XCTAssertEqual(
            rendered[1].totalWidth,
            expectedHeight * 2 + StatusBlock.iconTextSpacing + rendered[1].textSize.width,
            accuracy: 0.0001
        )

        XCTAssertNil(rendered[2].image)
        XCTAssertEqual(rendered[2].attributedText?.string, "fallback")
        XCTAssertEqual(rendered[2].totalWidth, rendered[2].textSize.width, accuracy: 0.0001)
    }

    func testStatusIconCacheLoadsPngAsFullColorAndHandlesMissingPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let iconURL = dir.appendingPathComponent("sampleTemplate.png")
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 16,
            pixelsHigh: 16,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: iconURL)

        let cache = StatusIconCache()
        let image = try XCTUnwrap(cache.image(for: iconURL.path))
        XCTAssertFalse(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
        XCTAssertNil(cache.image(for: dir.appendingPathComponent("does-not-exist.png").path))
    }

    func testStatusIconOriginYCentersIconOnFontCapHeight() {
        let barHeight: CGFloat = 28
        let iconHeight = statusIconDrawSize(imageSize: NSSize(width: 64, height: 64), font: font, barHeight: barHeight).height
        let textHeight = ("0" as NSString).size(withAttributes: [.font: font]).height

        let iconY = statusIconOriginY(
            iconHeight: iconHeight,
            textHeight: textHeight,
            font: font,
            barHeight: barHeight
        )
        let textY = (barHeight - textHeight) / 2 - 1
        let expectedCapCenterY = textY + textHeight - font.ascender + font.capHeight / 2

        XCTAssertEqual(iconY + iconHeight / 2, expectedCapCenterY, accuracy: 0.25)
    }

    func testStackIndicatorReturnsNilOutsideStackAndOnNonStackedSibling() {
        let ws = Workspace(name: "1", number: 1)
        ws.tree.layout = .splitH
        let browser = makeBarWindowContainer(id: 4001, appName: "Zen", title: "Docs")
        let stack = Container(kind: .split)
        stack.layout = .stacking
        let video = makeBarWindowContainer(id: 4002, appName: "IINA", title: "Clip")
        let term = makeBarWindowContainer(id: 4003, appName: "Ghostty", title: "Shell")
        ws.tree.add(browser)
        ws.tree.add(stack)
        stack.add(video)
        stack.add(term)

        XCTAssertNil(stackIndicator(for: ws, focused: browser))
        XCTAssertNotNil(stackIndicator(for: ws, focused: video))
    }

    func testStackIndicatorReturnsOrderedSlotsAndTracksActiveFocus() {
        let ws = Workspace(name: "1", number: 1)
        ws.tree.layout = .stacking
        let video = makeBarWindowContainer(id: 4011, appName: "IINA", title: "Movie")
        let browser = makeBarWindowContainer(id: 4012, appName: "Zen", title: "Live")
        let term = makeBarWindowContainer(id: 4013, appName: "Ghostty", title: "nvim")
        ws.tree.add(video)
        ws.tree.add(browser)
        ws.tree.add(term)

        let firstState = stackIndicator(for: ws, focused: video)
        XCTAssertEqual(firstState, StackIndicatorState(activeIndex: 0, items: [
            StackIndicatorItem(containerID: video.id, label: "IINA", isFocused: true),
            StackIndicatorItem(containerID: browser.id, label: "Zen", isFocused: false),
            StackIndicatorItem(containerID: term.id, label: "Ghostty", isFocused: false),
        ]))

        ws.tree.bumpFocus(term)
        let thirdState = stackIndicator(for: ws, focused: term)
        XCTAssertEqual(thirdState?.activeIndex, 2)
        XCTAssertEqual(thirdState?.items.map(\.isFocused), [false, false, true])
    }

    func testStackIndicatorDisambiguatesDuplicateAppNamesAndTruncatesLabels() {
        let ws = Workspace(name: "1", number: 1)
        ws.tree.layout = .stacking
        let g1 = makeBarWindowContainer(id: 4021, appName: "Ghostty", title: "~/Code/i3wm-osx/Sources")
        let g2 = makeBarWindowContainer(id: 4022, appName: "Ghostty", title: "logs")
        let other = makeBarWindowContainer(id: 4023, appName: "IINA", title: "Video")
        ws.tree.add(g1)
        ws.tree.add(g2)
        ws.tree.add(other)

        let state = stackIndicator(for: ws, focused: g1)
        XCTAssertEqual(state?.items.map(\.label), [
            "Ghostty: ~/Code/i…",
            "Ghostty: logs",
            "IINA",
        ])
    }

    func testStackIndicatorSummarizesNestedSplitSlots() {
        let ws = Workspace(name: "1", number: 1)
        ws.tree.layout = .stacking
        let split = Container(kind: .split)
        split.layout = .splitH
        let video = makeBarWindowContainer(id: 4031, appName: "IINA", title: "A")
        let browser = makeBarWindowContainer(id: 4032, appName: "Zen", title: "B")
        let term = makeBarWindowContainer(id: 4033, appName: "Ghostty", title: "C")
        ws.tree.add(split)
        ws.tree.add(term)
        split.add(video)
        split.add(browser)

        let state = stackIndicator(for: ws, focused: video)
        XCTAssertEqual(state, StackIndicatorState(activeIndex: 0, items: [
            StackIndicatorItem(containerID: split.id, label: "IINA+Zen", isFocused: true),
            StackIndicatorItem(containerID: term.id, label: "Ghostty", isFocused: false),
        ]))
    }

    func testStackIndicatorSkipsFloatingWindows() {
        let ws = Workspace(name: "1", number: 1)
        ws.tree.layout = .stacking
        let video = makeBarWindowContainer(id: 4041, appName: "IINA", title: "A")
        let floating = makeBarWindowContainer(id: 4042, appName: "Finder", title: "Float", floating: true)
        let term = makeBarWindowContainer(id: 4043, appName: "Ghostty", title: "B")
        ws.tree.add(video)
        ws.tree.add(floating)
        ws.tree.add(term)
        ws.tree.bumpFocus(video)
        ws.tree.bumpFocus(floating)

        let state = stackIndicator(for: ws, focused: floating)
        XCTAssertEqual(state, StackIndicatorState(activeIndex: 0, items: [
            StackIndicatorItem(containerID: video.id, label: "IINA", isFocused: true),
            StackIndicatorItem(containerID: term.id, label: "Ghostty", isFocused: false),
        ]))
    }

    private func makeBarWindowContainer(
        id: CGWindowID,
        appName: String,
        title: String,
        floating: Bool = false
    ) -> Container {
        let window = ManagedWindow(
            element: AXUIElementCreateApplication(getpid()),
            pid: getpid(),
            id: id,
            appName: appName,
            title: title,
            bundleID: nil
        )
        window.isFloating = floating
        return Container(kind: .window(window))
    }

    private func assertColor(
        _ attributed: NSAttributedString,
        in substring: String,
        occurrence: Int,
        hex: UInt32,
        alpha: UInt32 = 0xff,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let source = attributed.string as NSString
        var searchRange = NSRange(location: 0, length: source.length)
        var found = NSRange(location: NSNotFound, length: 0)
        for _ in 0..<occurrence {
            found = source.range(of: substring, options: [], range: searchRange)
            guard found.location != NSNotFound else {
                XCTFail("Missing substring \(substring)", file: file, line: line)
                return
            }
            let next = found.location + found.length
            searchRange = NSRange(location: next, length: source.length - next)
        }
        assertColor(attributed, at: found.location, hex: hex, alpha: alpha, file: file, line: line)
    }

    private func assertColor(
        _ attributed: NSAttributedString,
        at index: Int,
        hex: UInt32,
        alpha: UInt32 = 0xff,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let expected = NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: CGFloat(alpha) / 255
        )
        assertColor(attributed, at: index, color: expected, file: file, line: line)
    }

    private func assertColor(
        _ attributed: NSAttributedString,
        at index: Int,
        color expected: NSColor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let actual = attributed.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor,
              let actualRGB = actual.usingColorSpace(.sRGB),
              let expectedRGB = expected.usingColorSpace(.sRGB) else {
            XCTFail("Missing sRGB foreground color", file: file, line: line)
            return
        }

        XCTAssertEqual(actualRGB.redComponent, expectedRGB.redComponent, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(actualRGB.greenComponent, expectedRGB.greenComponent, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(actualRGB.blueComponent, expectedRGB.blueComponent, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(actualRGB.alphaComponent, expectedRGB.alphaComponent, accuracy: 0.0001, file: file, line: line)
    }
}
