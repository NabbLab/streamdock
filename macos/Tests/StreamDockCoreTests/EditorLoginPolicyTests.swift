import XCTest
@testable import StreamDockCore

final class EditorLoginPolicyTests: XCTestCase {
    func testStartupRequiresMatchingConsentEnabledServiceAndSavedLayout() {
        let path = "/Users/example/Applications/StreamDock.app"
        for (consent, enabled, layout, console, override) in [
            (nil, true, true, true, false),
            ("/other/StreamDock.app", true, true, true, false),
            (path, false, true, true, false),
            (path, true, false, true, false),
            (path, true, true, false, false),
            (path, true, true, true, true),
        ] {
            XCTAssertNil(EditorLoginPolicy.connection(installedPath: path, consentPath: consent,
                serviceEnabled: enabled, hasSavedLayout: layout, eligibleConsole: console, startupOverride: override))
        }
        XCTAssertNil(EditorLoginPolicy.connection(installedPath: nil, consentPath: path,
            serviceEnabled: true, hasSavedLayout: true, eligibleConsole: true, startupOverride: false))
        let policy = EditorLoginPolicy.connection(installedPath: path, consentPath: path,
            serviceEnabled: true, hasSavedLayout: true, eligibleConsole: true, startupOverride: false)
        XCTAssertEqual(policy, .localBuiltIns)
        XCTAssertTrue(policy?.permitsPhysicalKey(nil) == true)
        XCTAssertTrue(policy?.permitsPhysicalKey(.init(position: 0, trigger: .switchPage("next"))) == true)
        for trigger: KeyTrigger in [.shortcut(UUID()), .shellCommand(.init(source: "not executed")), .caffeinate(.init())] {
            XCTAssertFalse(policy?.permitsPhysicalKey(.init(position: 0, trigger: trigger)) ?? true)
        }
    }
}
