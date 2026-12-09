import Cocoa
import XCTest
@testable import Mos_Debug

final class ToastRegressionTests: XCTestCase {
    private var savedWrapWidth: Any?
    private var toastDefaults: UserDefaults?

    override func setUp() {
        super.setUp()
        let suiteName = "\(Bundle.main.bundleIdentifier ?? "app").toast"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        toastDefaults = defaults
        savedWrapWidth = defaults.object(forKey: "defaultWrapWidth")
    }

    override func tearDown() {
        if let defaults = toastDefaults {
            if let savedWrapWidth {
                defaults.set(savedWrapWidth, forKey: "defaultWrapWidth")
            } else {
                defaults.removeObject(forKey: "defaultWrapWidth")
            }
        }
        toastDefaults = nil
        savedWrapWidth = nil
        super.tearDown()
    }

    private func findMessageLabel(in view: NSView) -> NSTextField? {
        if let textField = view as? NSTextField {
            return textField
        }
        for subview in view.subviews {
            if let label = findMessageLabel(in: subview) {
                return label
            }
        }
        return nil
    }

    func testDefaultAnchorPoint() {
        let visibleFrame = NSRect(x: 100, y: 50, width: 1200, height: 800)
        let point = ToastLayout.defaultAnchorPoint(in: visibleFrame)

        XCTAssertEqual(point.x, 700, accuracy: 0.001, "默认锚点应水平居中")
        XCTAssertEqual(point.y, 690, accuracy: 0.001, "默认锚点应位于可见区域顶部下方 1/5")
    }

    func testStackDirection() {
        let visibleFrame = NSRect(x: 0, y: 0, width: 1000, height: 800)

        XCTAssertEqual(
            ToastLayout.stackDirection(for: NSPoint(x: 500, y: 700), in: visibleFrame),
            .up,
            "上半屏锚点应向上堆叠"
        )
        XCTAssertEqual(
            ToastLayout.stackDirection(for: NSPoint(x: 500, y: 120), in: visibleFrame),
            .down,
            "下半屏锚点应向下堆叠"
        )
    }

    func testOriginAndAnchorAreInverse() {
        let anchor = NSPoint(x: 600, y: 500)
        let size = NSSize(width: 320, height: 48)
        let offset: CGFloat = 96

        let downOrigin = ToastLayout.origin(
            toastSize: size,
            anchorPoint: anchor,
            direction: .down,
            offsetFromAnchor: offset
        )
        let restoredDownAnchor = ToastLayout.anchorPoint(
            for: downOrigin,
            toastSize: size,
            direction: .down,
            offsetFromAnchor: offset
        )
        XCTAssertEqual(restoredDownAnchor.x, anchor.x, accuracy: 0.001, "向下堆叠时 anchor x 应可逆")
        XCTAssertEqual(restoredDownAnchor.y, anchor.y, accuracy: 0.001, "向下堆叠时 anchor y 应可逆")

        let upOrigin = ToastLayout.origin(
            toastSize: size,
            anchorPoint: anchor,
            direction: .up,
            offsetFromAnchor: offset
        )
        let restoredUpAnchor = ToastLayout.anchorPoint(
            for: upOrigin,
            toastSize: size,
            direction: .up,
            offsetFromAnchor: offset
        )
        XCTAssertEqual(restoredUpAnchor.x, anchor.x, accuracy: 0.001, "向上堆叠时 anchor x 应可逆")
        XCTAssertEqual(restoredUpAnchor.y, anchor.y, accuracy: 0.001, "向上堆叠时 anchor y 应可逆")
    }

    func testToastVisibilityState() {
        let entries = [
            ToastVisibilityEntry(id: 0, message: "oldest", isDismissing: true),
            ToastVisibilityEntry(id: 1, message: "active", isDismissing: false),
            ToastVisibilityEntry(id: 2, message: "newest", isDismissing: false),
        ]

        XCTAssertTrue(
            ToastVisibilityRules.containsVisibleMessage("oldest", in: entries),
            "淡出中的 toast 仍然可见，应继续参与去重"
        )
        XCTAssertEqual(
            ToastVisibilityRules.activeCount(in: entries),
            2,
            "activeCount 应忽略淡出中的 toast"
        )
        XCTAssertEqual(
            ToastVisibilityRules.oldestActiveIndex(in: entries),
            1,
            "淘汰最旧 active toast 时应跳过已在淡出的条目"
        )
    }

    func testStackOriginsAvoidExistingToasts() {
        let anchor = NSPoint(x: 600, y: 500)
        let toastSizes = [
            NSSize(width: 320, height: 44),
            NSSize(width: 320, height: 48),
            NSSize(width: 320, height: 52),
        ]

        let origins = ToastLayout.stackOrigins(
            toastSizes: toastSizes,
            anchorPoint: anchor,
            direction: .down,
            spacing: 8
        )

        XCTAssertEqual(origins.count, toastSizes.count, "stackOrigins 应返回与输入数量一致的位置")
        XCTAssertEqual(origins[2].y, 448, accuracy: 0.001, "最新 toast 应贴近锚点")
        XCTAssertEqual(origins[1].y, 428.4, accuracy: 0.001, "第二条 toast 应按 0.3 比例形成更紧的层叠")
        XCTAssertEqual(origins[0].y, 410.0, accuracy: 0.001, "第三条 toast 应继续按 0.3 比例后退")
    }

    func testStackOffsetsMatchLayeredSpacing() {
        let toastSizes = [
            NSSize(width: 320, height: 44),
            NSSize(width: 320, height: 48),
            NSSize(width: 320, height: 52),
        ]

        let offsets = ToastLayout.stackOffsets(toastSizes: toastSizes, spacing: 8)

        XCTAssertEqual(offsets.count, toastSizes.count, "stackOffsets 应返回与输入数量一致的偏移")
        XCTAssertEqual(offsets[0], 46.0, accuracy: 0.001, "最底层 toast 的 offset 应累计所有更靠近锚点的层叠步进")
        XCTAssertEqual(offsets[1], 23.6, accuracy: 0.001, "中间层 toast 的 offset 应只累计紧邻前层的层叠步进")
        XCTAssertEqual(offsets[2], 0.0, accuracy: 0.001, "最顶层 toast 应始终紧贴锚点")
    }

    func testStackOpacitiesFadeByLayer() {
        let opacities = ToastLayout.stackOpacities(count: 4, maxVisibleCount: 4)

        XCTAssertEqual(opacities.count, 4, "stackOpacities 应返回与输入数量一致的透明度")
        XCTAssertEqual(opacities[0], 0.4, accuracy: 0.001, "最底层 toast 应最淡")
        XCTAssertEqual(opacities[1], 0.6, accuracy: 0.001, "次底层 toast 应逐级变实")
        XCTAssertEqual(opacities[2], 0.8, accuracy: 0.001, "次顶层 toast 应接近不透明")
        XCTAssertEqual(opacities[3], 1.0, accuracy: 0.001, "最顶层 toast 应保持完全不透明")
    }

    func testInfoStyleProvidesAccentColor() {
        XCTAssertNotNil(
            ToastContentView.accentColor(for: .info),
            "Info 类型应提供强调色，以支持 ribbon 显示"
        )
    }

    func testToastContentViewNilWrapWidthUsesSingleLineTruncation() throws {
        let contentView = ToastContentView(
            message: "Long toast message that should wrap to multiple lines when expanded.",
            icon: nil,
            accentColor: nil,
            showsAccentIndicator: true,
            wrapWidth: nil
        )

        let messageLabel = try XCTUnwrap(findMessageLabel(in: contentView), "未找到 toast 消息文本控件")
        XCTAssertEqual(messageLabel.maximumNumberOfLines, 1, "未提供 wrapWidth 时应默认为单行")
        XCTAssertEqual(messageLabel.lineBreakMode, .byTruncatingTail, "未提供 wrapWidth 时应默认为尾部截断")
    }

    func testDefaultWrapWidthStorageDefaultsToFourHundred() {
        toastDefaults?.removeObject(forKey: "defaultWrapWidth")
        let storage = ToastStorage()
        XCTAssertEqual(storage.defaultWrapWidth, 400, accuracy: 0.001, "defaultWrapWidth 默认值应为 400")
    }

    func testDefaultWrapWidthStorageClampsNegativeValues() {
        toastDefaults?.removeObject(forKey: "defaultWrapWidth")
        let storage = ToastStorage()
        storage.defaultWrapWidth = -120
        XCTAssertEqual(storage.defaultWrapWidth, 0, accuracy: 0.001, "defaultWrapWidth 不应接受负值")
    }

    func testDefaultWrapWidthStoragePreservesPositiveValues() {
        toastDefaults?.removeObject(forKey: "defaultWrapWidth")
        let storage = ToastStorage()
        storage.defaultWrapWidth = 420
        XCTAssertEqual(storage.defaultWrapWidth, 420, accuracy: 0.001, "defaultWrapWidth 应保留正值")
    }

    func testZeroWrapWidthUsesSingleLineTruncation() throws {
        let contentView = ToastContentView(
            message: "Long toast message that should stay on a single line when wrap width is zero.",
            icon: nil,
            accentColor: nil,
            showsAccentIndicator: true,
            wrapWidth: 0
        )

        let messageLabel = try XCTUnwrap(findMessageLabel(in: contentView), "未找到 toast 消息文本控件")
        XCTAssertEqual(messageLabel.maximumNumberOfLines, 1, "wrapWidth = 0 时应强制单行")
        XCTAssertEqual(messageLabel.lineBreakMode, .byTruncatingTail, "wrapWidth = 0 时应保持尾部截断")
    }

    func testZeroWrapWidthCanUseWiderSingleLineLimit() {
        let contentView = ToastContentView(
            message: "Hello, this is a toast message 213123123123123123231 and it should stay on one line without the old 350pt cap.",
            icon: ToastContentView.defaultIcon(for: .info),
            accentColor: ToastContentView.accentColor(for: .info),
            showsAccentIndicator: true,
            wrapWidth: 0,
            singleLineMaxWidth: 800
        )

        contentView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(contentView.fittingSize.width, 500, "单行模式应允许使用更宽的单行上限，而不是固定截断在 350pt")
    }

    func testPositiveWrapWidthUsesUnlimitedLines() throws {
        let contentView = ToastContentView(
            message: "Long toast message that should wrap to multiple lines when wrap width is positive.",
            icon: nil,
            accentColor: nil,
            showsAccentIndicator: true,
            wrapWidth: 350
        )

        let messageLabel = try XCTUnwrap(findMessageLabel(in: contentView), "未找到 toast 消息文本控件")
        XCTAssertEqual(messageLabel.maximumNumberOfLines, 0, "正 wrapWidth 时应取消行数限制")
        XCTAssertEqual(messageLabel.lineBreakMode, .byWordWrapping, "正 wrapWidth 时应启用自动换行")
        XCTAssertEqual(messageLabel.preferredMaxLayoutWidth, 350, accuracy: 0.001, "正 wrapWidth 时应传递到 preferredMaxLayoutWidth")
    }

    func testPositiveWrapWidthKeepsReadableWidth() {
        let contentView = ToastContentView(
            message: "This is a long toast message that should wrap across multiple lines when full text is enabled.",
            icon: ToastContentView.defaultIcon(for: .warning),
            accentColor: ToastContentView.accentColor(for: .warning),
            showsAccentIndicator: true,
            wrapWidth: 350
        )

        contentView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(contentView.fittingSize.width, 250, "正 wrapWidth 时 toast 宽度不应塌缩到只剩图标")
    }

    func testNegativeWrapWidthFallsBackToSingleLine() throws {
        let contentView = ToastContentView(
            message: "Long toast message that should still stay single-line when wrap width is negative.",
            icon: nil,
            accentColor: nil,
            showsAccentIndicator: true,
            wrapWidth: -1
        )

        let messageLabel = try XCTUnwrap(findMessageLabel(in: contentView), "未找到 toast 消息文本控件")
        XCTAssertEqual(messageLabel.maximumNumberOfLines, 1, "负 wrapWidth 应回退到单行")
        XCTAssertEqual(messageLabel.lineBreakMode, .byTruncatingTail, "负 wrapWidth 应保持尾部截断")
    }

    func testSnappedAnchorPointSnapsXAxisToScreenMidline() {
        let visibleFrame = NSRect(x: 80, y: 40, width: 1200, height: 800)
        let proposedAnchor = NSPoint(x: visibleFrame.midX - 19, y: 420)

        let snappedAnchor = ToastLayout.snappedAnchorPoint(proposedAnchor, in: visibleFrame)

        XCTAssertEqual(snappedAnchor.x, visibleFrame.midX, accuracy: 0.001, "x 轴在中线 20px 范围内时应吸附到中线")
        XCTAssertEqual(snappedAnchor.y, proposedAnchor.y, accuracy: 0.001, "仅 x 轴命中吸附时不应改动 y")
    }

    func testSnappedAnchorPointLeavesXAxisAloneOutsideTolerance() {
        let visibleFrame = NSRect(x: 80, y: 40, width: 1200, height: 800)
        let proposedAnchor = NSPoint(x: visibleFrame.midX + 21, y: 420)

        let snappedAnchor = ToastLayout.snappedAnchorPoint(proposedAnchor, in: visibleFrame)

        XCTAssertEqual(snappedAnchor.x, proposedAnchor.x, accuracy: 0.001, "x 轴超过 20px 容差时不应吸附")
        XCTAssertEqual(snappedAnchor.y, proposedAnchor.y, accuracy: 0.001, "未命中任何吸附点时不应改动 y")
    }

    func testSnappedAnchorPointSnapsYAxisToScreenFifths() {
        let visibleFrame = NSRect(x: 80, y: 40, width: 1200, height: 800)
        let lowerProposedAnchor = NSPoint(x: 500, y: visibleFrame.minY + visibleFrame.height / 5.0 + 19)
        let upperProposedAnchor = NSPoint(x: 500, y: visibleFrame.minY + visibleFrame.height * 4.0 / 5.0 - 18)

        let lowerSnappedAnchor = ToastLayout.snappedAnchorPoint(lowerProposedAnchor, in: visibleFrame)
        let upperSnappedAnchor = ToastLayout.snappedAnchorPoint(upperProposedAnchor, in: visibleFrame)

        XCTAssertEqual(lowerSnappedAnchor.y, visibleFrame.minY + visibleFrame.height / 5.0, accuracy: 0.001, "y 轴应支持吸附到 1/5 位置")
        XCTAssertEqual(upperSnappedAnchor.y, visibleFrame.minY + visibleFrame.height * 4.0 / 5.0, accuracy: 0.001, "y 轴应支持吸附到 4/5 位置")
        XCTAssertEqual(lowerSnappedAnchor.x, lowerProposedAnchor.x, accuracy: 0.001, "仅 y 轴命中吸附时不应改动 x")
        XCTAssertEqual(upperSnappedAnchor.x, upperProposedAnchor.x, accuracy: 0.001, "仅 y 轴命中吸附时不应改动 x")
    }
}
