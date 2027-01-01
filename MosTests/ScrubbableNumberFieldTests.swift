import XCTest
@testable import Mos_Debug

final class ScrubbableNumberFieldTests: XCTestCase {

    // MARK: - Pure Value Helpers

    func testQuantizeClampsAndRounds() {
        XCTAssertEqual(ScrubbableNumberField.quantize(33.604, min: 0.01, max: 100, fractionDigits: 2), 33.60)
        XCTAssertEqual(ScrubbableNumberField.quantize(33.606, min: 0.01, max: 100, fractionDigits: 2), 33.61)
        XCTAssertEqual(ScrubbableNumberField.quantize(-5.0, min: 0.01, max: 100, fractionDigits: 2), 0.01)
        XCTAssertEqual(ScrubbableNumberField.quantize(999.0, min: 0.01, max: 100, fractionDigits: 2), 100.0)
        XCTAssertEqual(ScrubbableNumberField.quantize(.nan, min: 1.0, max: 5.0, fractionDigits: 2), 1.0)
        XCTAssertEqual(ScrubbableNumberField.quantize(.infinity, min: 1.0, max: 5.0, fractionDigits: 2), 1.0)

        let zero = ScrubbableNumberField.quantize(-0.001, min: -10, max: 10, fractionDigits: 2)
        XCTAssertEqual(zero, 0.0)
        XCTAssertEqual(zero.sign, .plus)

        XCTAssertEqual(ScrubbableNumberField.quantize(3.74, min: 0.01, max: 100, step: 0.1, fractionDigits: 2), 3.70)
        XCTAssertEqual(ScrubbableNumberField.quantize(3.76, min: 0.01, max: 100, step: 0.1, fractionDigits: 2), 3.80)
        XCTAssertEqual(ScrubbableNumberField.quantize(0.03, min: 0.01, max: 100, step: 0.1, fractionDigits: 2), 0.01)
    }

    func testParseAcceptsCommonNumericFormats() {
        XCTAssertEqual(ScrubbableNumberField.parse("35"), 35.0)
        XCTAssertEqual(ScrubbableNumberField.parse("  2.69  "), 2.69)
        XCTAssertEqual(ScrubbableNumberField.parse("+4.50"), 4.5)
        XCTAssertEqual(ScrubbableNumberField.parse("3,75"), 3.75)
        XCTAssertEqual(ScrubbableNumberField.parse("\u{2212}1.25"), -1.25)
        XCTAssertEqual(ScrubbableNumberField.parse("1,000.5"), 1000.5)
        XCTAssertNil(ScrubbableNumberField.parse(""))
        XCTAssertNil(ScrubbableNumberField.parse("   "))
        XCTAssertNil(ScrubbableNumberField.parse("abc"))
        XCTAssertNil(ScrubbableNumberField.parse("1+2"))
        XCTAssertNil(ScrubbableNumberField.parse("++5"))
        XCTAssertNil(ScrubbableNumberField.parse("NaN"))
        XCTAssertNil(ScrubbableNumberField.parse("inf"))
    }

    func testFormatUsesPOSIXDotDecimal() {
        XCTAssertEqual(ScrubbableNumberField.format(33.6, fractionDigits: 2), "33.60")
        XCTAssertEqual(ScrubbableNumberField.format(100, fractionDigits: 2), "100.00")
        XCTAssertEqual(ScrubbableNumberField.format(0.01, fractionDigits: 2), "0.01")
    }

    func testDeadZoneAdjustedDeltaPreventsInitialJump() {
        XCTAssertEqual(ScrubbableNumberField.deadZoneAdjustedDelta(0, tolerance: 3), 0)
        XCTAssertEqual(ScrubbableNumberField.deadZoneAdjustedDelta(2.9, tolerance: 3), 0)
        XCTAssertEqual(ScrubbableNumberField.deadZoneAdjustedDelta(3.0, tolerance: 3), 0)
        XCTAssertEqual(ScrubbableNumberField.deadZoneAdjustedDelta(5.0, tolerance: 3), 2.0)
        XCTAssertEqual(ScrubbableNumberField.deadZoneAdjustedDelta(-5.0, tolerance: 3), -2.0)
    }

    func testStepScrubValueClampsImmediatelyAndHandlesFineToggleWithoutJump() {
        let afterNormal = ScrubbableNumberField.stepScrubValue(
            current: 3.0, deltaX: 10, perPoint: 0.02, isFine: false, fineMultiplier: 0.2, min: 1, max: 10
        )
        XCTAssertEqual(afterNormal, 3.2, accuracy: 1e-9)

        let afterFine = ScrubbableNumberField.stepScrubValue(
            current: afterNormal, deltaX: 10, perPoint: 0.02, isFine: true, fineMultiplier: 0.2, min: 1, max: 10
        )
        XCTAssertEqual(afterFine, 3.24, accuracy: 1e-9)

        let atCeiling = ScrubbableNumberField.stepScrubValue(
            current: 9.9, deltaX: 500, perPoint: 0.02, isFine: false, fineMultiplier: 0.2, min: 1, max: 10
        )
        XCTAssertEqual(atCeiling, 10.0)
        let reversed = ScrubbableNumberField.stepScrubValue(
            current: atCeiling, deltaX: -1, perPoint: 0.02, isFine: false, fineMultiplier: 0.2, min: 1, max: 10
        )
        XCTAssertEqual(reversed, 9.98, accuracy: 1e-9)
    }

    // MARK: - AppKit Field & Scrolling Preferences Integration

    func testFieldDefaultsAndProgrammaticValuePreservesLegacyRange() {
        let field = ScrubbableNumberField(frame: NSRect(x: 0, y: 0, width: 62, height: 22))
        field.configure(min: 1.0, max: 5.0, scrubPerPoint: 0.01)

        XCTAssertEqual(field.alignment, .center)
        XCTAssertNil(field.formatter)
        XCTAssertNil(field.action)
        XCTAssertFalse(field.acceptsFirstResponder)

        var callbackCount = 0
        field.onValueChange = { _, _ in callbackCount += 1 }
        field.setNumericValue(3.456)
        XCTAssertEqual(field.numericValue, 3.46)
        XCTAssertEqual(field.stringValue, "3.46")
        XCTAssertEqual(callbackCount, 0)

        // Programmatic display preserves finite out-of-range legacy/CLI values.
        field.setNumericValue(150.0)
        XCTAssertEqual(field.numericValue, 150.0)
        XCTAssertEqual(field.stringValue, "150.00")

        // Non-finite programmatic values fall back safely to minimumValue.
        field.setNumericValue(.nan)
        XCTAssertEqual(field.numericValue, 1.0)
        XCTAssertEqual(field.stringValue, "1.00")
        XCTAssertEqual(callbackCount, 0)
    }

    func testTextEditingCommitClampRevertAndAbort() {
        let field = ScrubbableNumberField(frame: NSRect(x: 0, y: 0, width: 62, height: 22))
        field.configure(min: 1.0, max: 5.0, scrubPerPoint: 0.01)
        field.setNumericValue(2.50)

        var received: [(Double, Bool)] = []
        field.onValueChange = { value, isContinuous in
            received.append((value, isContinuous))
        }

        let editor = NSTextView(frame: field.bounds)
        let endNotification = Notification(name: NSText.didEndEditingNotification, object: editor)

        editor.string = "3,75"
        field.stringValue = "3,75"
        field.textDidEndEditing(endNotification)
        XCTAssertEqual(field.numericValue, 3.75)
        XCTAssertEqual(field.stringValue, "3.75")
        XCTAssertEqual(received.map(\.0), [3.75])
        XCTAssertEqual(received.map(\.1), [false])

        editor.string = "999"
        field.stringValue = "999"
        field.textDidEndEditing(endNotification)
        XCTAssertEqual(field.numericValue, 5.0)
        XCTAssertEqual(field.stringValue, "5.00")
        XCTAssertEqual(received.map(\.0), [3.75, 5.0])
        XCTAssertEqual(received.map(\.1), [false, false])

        editor.string = "abc"
        field.stringValue = "abc"
        field.textDidEndEditing(endNotification)
        XCTAssertEqual(field.numericValue, 5.0)
        XCTAssertEqual(field.stringValue, "5.00")
        XCTAssertEqual(received.count, 2)

        field.stringValue = "1.23"
        _ = field.abortEditing()
        XCTAssertEqual(field.numericValue, 5.0)
        XCTAssertEqual(field.stringValue, "5.00")
        XCTAssertFalse(field.acceptsFirstResponder)
        XCTAssertEqual(received.count, 2)
    }

    func testReturnAndEscapeCommandsEndEditingCleanlyInWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let field1 = ScrubbableNumberField(frame: NSRect(x: 10, y: 50, width: 62, height: 22))
        let field2 = ScrubbableNumberField(frame: NSRect(x: 10, y: 16, width: 62, height: 22))
        field1.configure(min: 0.01, max: 100, scrubPerPoint: 0.025)
        field2.configure(min: 1.0, max: 10.0, scrubPerPoint: 0.0125)
        field1.setNumericValue(33.60)
        field2.setNumericValue(2.70)
        window.contentView?.addSubview(field1)
        window.contentView?.addSubview(field2)
        defer { window.orderOut(nil) }

        var committed1: [(Double, Bool)] = []
        field1.onValueChange = { committed1.append(($0, $1)) }

        // Simulate clicking field1, typing "5.5", and pressing Return.
        let editor1 = window.fieldEditor(true, for: field1) as! NSTextView
        window.makeFirstResponder(nil)
        field1.selectText(nil)
        field1.currentEditor()?.string = "5.5"
        let handledReturn = field1.textView(editor1, doCommandBy: #selector(NSResponder.insertNewline(_:)))

        XCTAssertTrue(handledReturn)
        XCTAssertNil(field1.currentEditor())
        XCTAssertEqual(field1.numericValue, 5.5)
        XCTAssertEqual(field1.stringValue, "5.50")
        XCTAssertEqual(committed1.map(\.0), [5.5])
        XCTAssertEqual(committed1.map(\.1), [false])

        // Moving focus to field2 must leave field1's text intact.
        field2.selectText(nil)
        XCTAssertEqual(field1.stringValue, "5.50")
        XCTAssertNil(field1.currentEditor())

        // Escape in field2 restores its previous value and detaches its editor.
        field2.currentEditor()?.string = "9.9"
        let editor2 = window.fieldEditor(true, for: field2) as! NSTextView
        let handledEscape = field2.textView(editor2, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(handledEscape)
        XCTAssertNil(field2.currentEditor())
        XCTAssertEqual(field2.numericValue, 2.7)
        XCTAssertEqual(field2.stringValue, "2.70")
    }

    func testScrollingPreferencesScrubbableFieldsThrottleAndGuardReadOnlyModes() throws {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingViewController.self))
        let vc = try XCTUnwrap(
            storyboard.instantiateController(withIdentifier: "scrolling") as? PreferencesScrollingViewController
        )

        let app = Application(path: "/Applications/TestScrub.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        vc.currentTargetApplication = app
        _ = vc.view
        vc.sliderCommitThrottleIntervalForTests = 0.08

        for input in [vc.scrollStepInput, vc.scrollSpeedInput, vc.scrollDurationInput] {
            let field = try XCTUnwrap(input)
            XCTAssertNotNil(field.onValueChange)
            XCTAssertEqual(field.alignment, .center)
            XCTAssertNil(field.action)
            XCTAssertFalse(field.acceptsFirstResponder)
        }

        var flushCount = 0
        let savedHook = Options.shared.onFlushForTests
        Options.shared.onFlushForTests = { _ in flushCount += 1 }
        defer { Options.shared.onFlushForTests = savedHook }

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        flushCount = 0

        // Continuous scrub ticks update UI immediately while deferring Options persistence.
        let originalStep = app.scroll.step
        for i in 1...10 {
            let v = 20.0 + Double(i) * 1.5
            vc.scrollStepInput.onValueChange?(v, true)
            XCTAssertEqual(vc.scrollStepSlider.doubleValue, v, accuracy: 0.001)
            XCTAssertEqual(vc.scrollStepStepper.doubleValue, v, accuracy: 0.001)
            XCTAssertEqual(vc.scrollStepInput.stringValue, String(format: "%.2f", v))
        }
        XCTAssertEqual(app.scroll.step, originalStep)
        XCTAssertEqual(flushCount, 0)
        XCTAssertTrue(vc.resetToDefaultsButton.isEnabled)

        // Release flushes immediately in a single coalesced write.
        vc.scrollStepInput.onValueChange?(42.5, false)
        XCTAssertEqual(app.scroll.step, 42.5)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        XCTAssertEqual(flushCount, 1)

        // .disabled and .inherit modes disable all fields and block edits.
        app.scrollMode = .disabled
        vc.syncViewWithOptions()
        XCTAssertFalse(vc.scrollStepInput.isEnabled)
        XCTAssertFalse(vc.scrollSpeedInput.isEnabled)
        XCTAssertFalse(vc.scrollDurationInput.isEnabled)
        vc.scrollStepInput.onValueChange?(80.0, false)
        XCTAssertEqual(app.scroll.step, 42.5)

        app.scrollMode = .inherit
        vc.syncViewWithOptions()
        XCTAssertFalse(vc.scrollStepInput.isEnabled)
        XCTAssertFalse(vc.scrollSpeedInput.isEnabled)
        XCTAssertFalse(vc.scrollDurationInput.isEnabled)
    }
}
