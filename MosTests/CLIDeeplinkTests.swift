import XCTest
@testable import Mos_Debug

final class CLIDeeplinkTests: XCTestCase {

    func testParseGlobalSetPreset() throws {
        let url = try XCTUnwrap(URL(string: "mos://set?label=Crisp&scroll.smooth=true&scroll.duration=1.8&scroll.speed=3.0&scroll.step=30"))
        switch CLIDeeplinkHandler.parse(url) {
        case let .success(.setGlobal(label, assignments)):
            XCTAssertEqual(label, "Crisp")
            XCTAssertEqual(assignments.count, 4)
            XCTAssertEqual(assignments.map { $0.item.keyPath }, ["scroll.smooth", "scroll.duration", "scroll.speed", "scroll.step"])
        default:
            XCTFail("Expected .setGlobal")
        }
    }

    func testParseAddAppPreset() throws {
        let url = try XCTUnwrap(URL(string: "mos://app/add?path=%2FApplications%2FFigma.app&label=Figma&scrollMode=custom&scroll.smooth=false&buttonMode=disabled"))
        switch CLIDeeplinkHandler.parse(url) {
        case let .success(.addApp(path, label, assignments)):
            XCTAssertEqual(path, "/Applications/Figma.app")
            XCTAssertEqual(label, "Figma")
            XCTAssertEqual(assignments.map { $0.keyPath }, ["scrollMode", "scroll.smooth", "buttonMode"])
        default:
            XCTFail("Expected .addApp")
        }
    }

    func testRejectUnknownKeyAndBadScheme() throws {
        let badKey = try XCTUnwrap(URL(string: "mos://set?evil.key=true"))
        if case .success = CLIDeeplinkHandler.parse(badKey) {
            XCTFail("Must reject unknown setting keys")
        }

        let badScheme = try XCTUnwrap(URL(string: "https://set?scroll.smooth=true"))
        XCTAssertEqual(CLIDeeplinkHandler.parse(badScheme).error, .unsupportedScheme)

        let missingPath = try XCTUnwrap(URL(string: "mos://app/add?scrollMode=custom&scroll.smooth=false"))
        XCTAssertEqual(CLIDeeplinkHandler.parse(missingPath).error, .missingAppPath)

        let badMode = try XCTUnwrap(URL(string: "mos://app/add?path=%2FApplications%2FFigma.app&buttonMode=invalid"))
        if case .success = CLIDeeplinkHandler.parse(badMode) {
            XCTFail("Must reject invalid buttonMode values")
        }

        let outOfRange = try XCTUnwrap(URL(string: "mos://set?scroll.duration=999"))
        if case .success = CLIDeeplinkHandler.parse(outOfRange) {
            XCTFail("Must reject out-of-range values")
        }
    }
}

private extension Result {
    var error: Failure? {
        if case let .failure(err) = self { return err }
        return nil
    }
}
