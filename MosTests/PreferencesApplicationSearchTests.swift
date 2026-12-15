import Cocoa
import XCTest
@testable import Mos_Debug

final class PreferencesApplicationSearchTests: XCTestCase {
    private var originalApplications: EnhanceArray<Application>!
    private var controller: PreferencesApplicationViewController!

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalApplications = Options.shared.application.applications
        let apps = [Application(path: "/Applications/Notes.app"), Application(path: "/Applications/Safari.app")]
        apps[1].displayName = "Work Browser"
        Options.shared.application.applications = EnhanceArray(withArray: apps, matchKey: "path")
        let storyboard = NSStoryboard(name: "Main", bundle: Bundle(for: PreferencesApplicationViewController.self))
        controller = try XCTUnwrap(storyboard.instantiateController(withIdentifier: "application") as? PreferencesApplicationViewController)
        _ = controller.view
    }

    override func tearDown() {
        Options.shared.application.applications = originalApplications
        controller = nil
        super.tearDown()
    }

    private func search(_ query: String) {
        let field = controller.searchField!
        field.stringValue = query
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
    }

    func testSearchMatchesDisplayedNameAndClearingRestoresTheList() {
        XCTAssertEqual(controller.tableView.numberOfRows, 2)
        XCTAssertEqual(controller.searchField.placeholderString, "")
        XCTAssertTrue(controller.searchField.sendsSearchStringImmediately)
        XCTAssertFalse(controller.searchField.sendsWholeSearchString)

        search("  BROW  ")
        XCTAssertEqual(controller.tableView.numberOfRows, 1)

        search("Safari")
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        XCTAssertTrue(controller.tableEmpty.isHidden)
        XCTAssertTrue(controller.createButton.isHidden)
        XCTAssertFalse(controller.tableFoot.isHidden)

        search("")
        XCTAssertEqual(controller.tableView.numberOfRows, 2)
    }

    func testExternalChangesRefreshTheListWithoutClearingSearch() {
        search("browser")
        XCTAssertEqual(controller.tableView.numberOfRows, 1)

        let addedApp = Application(path: "/Applications/Firefox.app")
        addedApp.displayName = "Personal Browser"
        Options.shared.application.applications = EnhanceArray(withArray: [addedApp], matchKey: "path")
        NotificationCenter.default.post(name: .mosOptionsChangedExternally, object: nil)

        XCTAssertEqual(controller.searchField.stringValue, "browser")
        XCTAssertEqual(controller.tableView.numberOfRows, 1)
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.removeItemClick(controller.delButton)
        XCTAssertEqual(Options.shared.application.applications.count, 0)
    }

    func testRemovingAFilteredRowRemovesTheDisplayedApplication() throws {
        search("browser")
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.removeItemClick(controller.delButton)

        let applications = Options.shared.application.applications
        XCTAssertEqual(applications.count, 1)
        let remaining = try XCTUnwrap(applications.get(by: "/Applications/Notes.app"))
        XCTAssertEqual(remaining.path, "/Applications/Notes.app")
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        XCTAssertFalse(controller.delButton.isEnabled)
        search("")
        XCTAssertEqual(controller.tableView.numberOfRows, 1)
    }

    func testRemovingTheLastApplicationRestoresTheAddPrompt() {
        search("notes")
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.removeItemClick(controller.delButton)
        search("browser")
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.removeItemClick(controller.delButton)

        XCTAssertEqual(controller.searchField.stringValue, "")
        XCTAssertTrue(controller.tableHead.isHidden)
        XCTAssertFalse(controller.createButton.isHidden)
    }
}
