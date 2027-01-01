import XCTest
@testable import Mos_Debug

final class PreferencesScrollingSliderTests: XCTestCase {

    private func makeController(for app: Application? = nil) throws -> PreferencesScrollingViewController {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingViewController.self))
        guard let vc = storyboard.instantiateController(withIdentifier: "scrolling") as? PreferencesScrollingViewController else {
            XCTFail("Unable to instantiate PreferencesScrollingViewController")
            throw NSError(domain: "PreferencesScrollingSliderTests", code: 1)
        }
        vc.currentTargetApplication = app
        _ = vc.view
        return vc
    }

    func testSlidersAreContinuousAndSyncValuesLive() throws {
        // Isolate changes in a dedicated per-app scroll container so host Options.shared is untouched.
        let app = Application(path: "/Applications/Test.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        let vc = try makeController(for: app)

        XCTAssertTrue(vc.scrollStepSlider.isContinuous)
        XCTAssertTrue(vc.scrollSpeedSlider.isContinuous)
        XCTAssertTrue(vc.scrollDurationSlider.isContinuous)

        vc.scrollStepSlider.doubleValue = 42.347
        vc.scrollStepSliderChange(vc.scrollStepSlider)
        XCTAssertEqual(app.scroll.step, 42.35)
        XCTAssertEqual(vc.scrollStepInput.stringValue, "42.35")
        XCTAssertEqual(vc.scrollStepStepper.doubleValue, 42.35)

        vc.scrollSpeedSlider.doubleValue = 6.784
        vc.scrollSpeedSliderChange(vc.scrollSpeedSlider)
        XCTAssertEqual(app.scroll.speed, 6.78)
        XCTAssertEqual(vc.scrollSpeedInput.stringValue, "6.78")
        XCTAssertEqual(vc.scrollSpeedStepper.doubleValue, 6.78)

        vc.scrollDurationSlider.doubleValue = 2.126
        vc.scrollDurationSliderChange(vc.scrollDurationSlider)
        XCTAssertEqual(app.scroll.duration, 2.13)
        XCTAssertEqual(vc.scrollDurationInput.stringValue, "2.13")
        XCTAssertEqual(vc.scrollDurationStepper.doubleValue, 2.13)

        app.inherit = true
        vc.syncViewWithOptions()
        XCTAssertFalse(vc.scrollStepSlider.isEnabled)
        XCTAssertFalse(vc.scrollSpeedSlider.isEnabled)
        XCTAssertFalse(vc.scrollDurationSlider.isEnabled)
    }

    func testContinuousDragCoalescesPersistenceWhileUpdatingUILive() throws {
        let app = Application(path: "/Applications/TestDrag.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        let vc = try makeController(for: app)
        vc.sliderCommitThrottleIntervalForTests = 0.08

        var flushCount = 0
        let savedHook = Options.shared.onFlushForTests
        Options.shared.onFlushForTests = { _ in flushCount += 1 }
        defer { Options.shared.onFlushForTests = savedHook }

        // Drain any prior pending flush before starting the drag burst.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        flushCount = 0

        // Simulate 40 rapid continuous drag ticks (~120Hz): UI must update every tick,
        // while Options/UserDefaults persistence must NOT flush synchronously on each tick.
        var dragging = true
        vc.isSliderDraggingProviderForTests = { dragging }
        let originalStep = app.scroll.step
        for i in 1...40 {
            let v = 10.0 + Double(i) * 1.25
            vc.scrollStepSlider.doubleValue = v
            vc.scrollStepSliderChange(vc.scrollStepSlider)
            XCTAssertEqual(vc.scrollStepInput.stringValue, String(format: "%.2f", v))
            XCTAssertEqual(vc.scrollStepStepper.doubleValue, v, accuracy: 0.001)
        }
        XCTAssertEqual(app.scroll.step, originalStep, "Active drag must defer Options mutation until throttle window or mouse-up")
        XCTAssertTrue(vc.resetToDefaultsButton.isEnabled, "Reset button must reflect live preview value immediately during drag")

        // Mouse-up commits immediately and produces a single coalesced flush.
        dragging = false
        vc.scrollStepSlider.doubleValue = 60.0
        vc.scrollStepSliderChange(vc.scrollStepSlider)
        XCTAssertEqual(app.scroll.step, 60.0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        XCTAssertEqual(flushCount, 1, "40 drag ticks + mouse-up must coalesce into a single Options flush")

        // Sustained drag without mouse-up still commits once the throttle interval elapses.
        flushCount = 0
        dragging = true
        vc.scrollSpeedSlider.doubleValue = 7.5
        vc.scrollSpeedSliderChange(vc.scrollSpeedSlider)
        XCTAssertEqual(vc.scrollSpeedInput.stringValue, "7.50")
        XCTAssertEqual(flushCount, 0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.14))
        XCTAssertEqual(app.scroll.speed, 7.5)
        XCTAssertEqual(flushCount, 1, "Throttle timer must commit sustained drag changes without write storm")
    }

    func testDisabledAndInheritModesBlockEditsAndHideResetButton() throws {
        let app = Application(path: "/Applications/TestDisabled.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        app.scroll.step = 55.0
        let vc = try makeController(for: app)
        XCTAssertTrue(vc.resetToDefaultsButton.isEnabled)

        // Switching to .disabled makes all controls and reset button read-only and ignores writes.
        app.scrollMode = .disabled
        vc.syncViewWithOptions()
        XCTAssertFalse(vc.scrollStepSlider.isEnabled)
        XCTAssertFalse(vc.scrollSpeedSlider.isEnabled)
        XCTAssertFalse(vc.scrollDurationSlider.isEnabled)
        XCTAssertFalse(vc.resetToDefaultsButton.isEnabled)

        vc.scrollStepSlider.doubleValue = 80.0
        vc.scrollStepSliderChange(vc.scrollStepSlider)
        vc.scrollSpeedSlider.doubleValue = 9.0
        vc.scrollSpeedSliderChange(vc.scrollSpeedSlider)
        vc.scrollDurationSlider.doubleValue = 2.0
        vc.scrollDurationSliderChange(vc.scrollDurationSlider)
        XCTAssertEqual(app.scroll.step, 55.0, ".disabled mode must ignore slider edits")
        XCTAssertEqual(app.scroll.speed, OPTIONS_SCROLL_DEFAULT().speed)
        XCTAssertEqual(app.scroll.duration, OPTIONS_SCROLL_DEFAULT().duration)
    }

    func testLegacyOutOfRangeValuesPreservedOnLoadAndUnrelatedEdits() throws {
        // Legacy / CLI configs may carry out-of-slider-range positive finite values.
        let app = Application(path: "/Applications/TestLegacy.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        app.scroll.step = 150.0
        app.scroll.duration = 0.50

        let vc = try makeController(for: app)
        // Opening the view must display legacy values without mutating stored config.
        XCTAssertEqual(app.scroll.step, 150.0)
        XCTAssertEqual(app.scroll.duration, 0.50)
        XCTAssertEqual(vc.scrollStepInput.stringValue, "150.00")
        XCTAssertEqual(vc.scrollDurationInput.stringValue, "0.50")

        // Editing speed must leave untouched legacy step and duration intact.
        vc.scrollSpeedSlider.doubleValue = 5.25
        vc.scrollSpeedSliderChange(vc.scrollSpeedSlider)
        XCTAssertEqual(app.scroll.speed, 5.25)
        XCTAssertEqual(app.scroll.step, 150.0)
        XCTAssertEqual(app.scroll.duration, 0.50)

        // Non-finite input sanitizes safely to slider minValue.
        vc.setScrollSpeed(value: .nan)
        XCTAssertEqual(app.scroll.speed, vc.scrollSpeedSlider.minValue)
    }

    func testViewWillDisappearFlushesPendingDraggedValue() throws {
        let app = Application(path: "/Applications/TestFlush.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        let vc = try makeController(for: app)
        vc.isSliderDraggingProviderForTests = { true }
        vc.sliderCommitThrottleIntervalForTests = 10.0

        vc.scrollDurationSlider.doubleValue = 2.5
        vc.scrollDurationSliderChange(vc.scrollDurationSlider)
        XCTAssertNotEqual(app.scroll.duration, 2.5)

        vc.viewWillDisappear()
        XCTAssertEqual(app.scroll.duration, 2.5, "Closing or leaving Scrolling tab must flush pending slider drag")
    }
}
