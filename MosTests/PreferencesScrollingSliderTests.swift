import XCTest
@testable import Mos_Debug

final class PreferencesScrollingSliderTests: XCTestCase {

    func testSlidersAreContinuousAndSyncValuesLive() {
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesScrollingViewController.self))
        guard let vc = storyboard.instantiateController(withIdentifier: "scrolling") as? PreferencesScrollingViewController else {
            return XCTFail("Unable to instantiate PreferencesScrollingViewController")
        }

        // Isolate changes in a dedicated per-app scroll container so host Options.shared is untouched.
        let app = Application(path: "/Applications/Test.app", scrollMode: .custom)
        app.scroll = OPTIONS_SCROLL_DEFAULT()
        vc.currentTargetApplication = app

        _ = vc.view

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
}
