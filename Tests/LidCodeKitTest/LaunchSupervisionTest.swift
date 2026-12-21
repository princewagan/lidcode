import XCTest
@testable import LidCodeKit

/// Pure predicates `AppRelaunchAgent`/`LidCodeApp` use to decide launch ownership
/// without ever touching `Bundle.main`, the real environment, or `launchctl`
/// (Amendment 2, review #5, #6).
final class LaunchSupervisionTest: XCTestCase {
    func testOnlyTheRealInstalledPathCounts() {
        XCTAssertTrue(LaunchSupervision.isInstalledBundle("/Applications/LidCode.app"))
        XCTAssertFalse(LaunchSupervision.isInstalledBundle("/Users/x/dev/lidcode/.build/debug/LidCodeApp"))
        XCTAssertFalse(LaunchSupervision.isInstalledBundle("/Users/x/dist/LidCode.app"))
        XCTAssertFalse(LaunchSupervision.isInstalledBundle(""))
    }

    func testStartedByLaunchdOnlyWhenXpcServiceNameMatchesOurLabelExactly() {
        XCTAssertTrue(LaunchSupervision.isStartedByLaunchd(
            environment: ["XPC_SERVICE_NAME": "com.lidcode.app"], label: "com.lidcode.app"))
        // A normal Finder/LaunchServices launch sets a different, LaunchServices-
        // assigned value — never an exact match to our own label.
        XCTAssertFalse(LaunchSupervision.isStartedByLaunchd(
            environment: ["XPC_SERVICE_NAME": "application.com.lidcode.LidCode.502.abc"],
            label: "com.lidcode.app"))
        XCTAssertFalse(LaunchSupervision.isStartedByLaunchd(environment: [:], label: "com.lidcode.app"))
    }
}
