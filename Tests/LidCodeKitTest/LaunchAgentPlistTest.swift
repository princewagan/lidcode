import XCTest
@testable import LidCodeKit

/// The pure half of the launchd-owned launch path (`AppRelaunchAgent`,
/// `LidCodeApp`): the plist `AppRelaunchAgent.reconcile(isSupervised:)` builds, and the
/// change-detection it uses to skip the `launchctl bootout`/`bootstrap` churn on
/// every ordinary launch. Exercised here against a temp file, never the real
/// `~/Library/LaunchAgents` — no `launchctl` invocation happens in this file at all.
final class LaunchAgentPlistTest: XCTestCase {
    private var tempURL: URL!

    override func setUp() {
        super.setUp()
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lidcode-launchagent-\(UUID().uuidString).plist")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempURL)
        super.tearDown()
    }

    func testBuildProducesTheExactCrashOnlyKeepAliveShape() throws {
        let data = try XCTUnwrap(LaunchAgentPlist.build(label: "com.lidcode.app", executablePath: "/tmp/fake/LidCode"))
        let object = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])

        XCTAssertEqual(object["Label"] as? String, "com.lidcode.app")
        XCTAssertEqual(object["ProgramArguments"] as? [String], ["/tmp/fake/LidCode"])
        // RunAtLoad must be true: launchd is the single owner of launching LidCode,
        // so it starts the app at login (Amendment 2, review #5).
        XCTAssertEqual(object["RunAtLoad"] as? Bool, true)
        let keepAlive = try XCTUnwrap(object["KeepAlive"] as? [String: Any])
        // The whole point of this plist: relaunch on crash, never on a normal quit.
        XCTAssertEqual(keepAlive["SuccessfulExit"] as? Bool, false)
        XCTAssertEqual(object["ThrottleInterval"] as? Int, 10)
        XCTAssertEqual(object["LimitLoadToSessionType"] as? String, "Aqua")
        XCTAssertEqual(object["ProcessType"] as? String, "Interactive")
    }

    func testHasChangedIsTrueWhenNoFileExistsYet() throws {
        let data = try XCTUnwrap(LaunchAgentPlist.build(label: "com.lidcode.app", executablePath: "/tmp/fake/LidCode"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))
        XCTAssertTrue(LaunchAgentPlist.hasChanged(data, at: tempURL),
                      "a first install has nothing to compare against, so it must always proceed")
    }

    func testHasChangedIsFalseOnceTheSameBytesAreOnDisk() throws {
        let data = try XCTUnwrap(LaunchAgentPlist.build(label: "com.lidcode.app", executablePath: "/tmp/fake/LidCode"))
        try data.write(to: tempURL, options: .atomic)
        XCTAssertFalse(LaunchAgentPlist.hasChanged(data, at: tempURL),
                       "an unchanged plist must skip the bootout/bootstrap churn on every ordinary launch")
    }

    func testHasChangedIsTrueAfterAnUpgradeMovesTheExecutablePath() throws {
        let before = try XCTUnwrap(LaunchAgentPlist.build(label: "com.lidcode.app", executablePath: "/Applications/LidCode-old.app/Contents/MacOS/LidCode"))
        try before.write(to: tempURL, options: .atomic)

        let after = try XCTUnwrap(LaunchAgentPlist.build(label: "com.lidcode.app", executablePath: "/Applications/LidCode.app/Contents/MacOS/LidCode"))
        XCTAssertTrue(LaunchAgentPlist.hasChanged(after, at: tempURL),
                      "a relocated/renamed bundle must rewrite the plist's Program path")
    }
}
