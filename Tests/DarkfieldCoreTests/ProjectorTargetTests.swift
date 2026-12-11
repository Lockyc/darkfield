import DarkfieldCore
import XCTest

final class ProjectorTargetTests: XCTestCase {
    /// The main display never takes the projector window: it would cover the menu bar, the panel
    /// and every app, with no other screen for the cursor.
    func testTheMainDisplayIsNeverATarget() {
        XCTAssertEqual(ProjectorTarget(connected: true, mirrored: false, isMain: true), .mainDisplay)
        XCTAssertNotNil(ProjectorTarget.mainDisplay.fallbackNotice)
    }

    func testOnlyAConnectedExtendedSecondDisplayIsUsable() {
        XCTAssertEqual(ProjectorTarget(connected: true, mirrored: false, isMain: false), .usable)
        XCTAssertNil(ProjectorTarget.usable.fallbackNotice)
        XCTAssertEqual(ProjectorTarget(connected: false, mirrored: false, isMain: false), .disconnected)
        XCTAssertEqual(ProjectorTarget(connected: true, mirrored: true, isMain: false), .mirrored)
    }
}
