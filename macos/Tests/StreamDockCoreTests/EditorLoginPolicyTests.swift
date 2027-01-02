import CoreGraphics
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
        XCTAssertEqual(policy, .strict, "Startup consent is not consent for locked actions")
        XCTAssertTrue(policy?.permitsPhysicalKey(nil) == true)
        XCTAssertTrue(policy?.permitsPhysicalKey(.init(position: 0, trigger: .switchPage("next"))) == true)
        for trigger: KeyTrigger in [.shortcut(UUID()), .shellCommand(.init(source: "not executed")), .caffeinate(.init())] {
            XCTAssertFalse(policy?.permitsPhysicalKey(.init(position: 0, trigger: trigger)) ?? true)
        }
        for approved in [EditorPolicy.localBuiltIns, .localShortcutsOnly, .localShortcuts] {
            XCTAssertEqual(EditorLoginPolicy.connection(installedPath: path, consentPath: path,
                serviceEnabled: true, hasSavedLayout: true, eligibleConsole: true, startupOverride: false,
                permissions: approved), approved)
            XCTAssertNil(EditorLoginPolicy.connection(installedPath: path, consentPath: nil,
                serviceEnabled: true, hasSavedLayout: true, eligibleConsole: true, startupOverride: false,
                permissions: approved))
        }
    }

    func testPermissionsPersistIndependentlyAndScopeToInstallAndAccountDomain() throws {
        let domain = "StreamDockTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let path = "/Users/example/Applications/StreamDock.app"
        let store = EditorPermissionStore(defaults: defaults, domain: domain, path: path)
        defaults.set(path, forKey: "EditorBuiltInsLoginV1") // legacy startup is not action approval
        XCTAssertEqual(store.load(), .strict)
        for policy in [EditorPolicy.localShortcutsOnly, .localBuiltIns, .localShortcuts, .strict] {
            XCTAssertTrue(store.save(policy))
            let reopened = try XCTUnwrap(UserDefaults(suiteName: domain))
            XCTAssertEqual(EditorPermissionStore(defaults: reopened, domain: domain, path: path).load(), policy)
            XCTAssertEqual(EditorPermissionStore(defaults: reopened, domain: domain, path: "/other.app").load(), .strict)
            XCTAssertEqual(defaults.string(forKey: "EditorBuiltInsLoginV1"), path)
        }
        defaults.set(["path": path, "builtIns": 1, "shortcuts": true], forKey: "EditorPhysicalPermissionsV1")
        XCTAssertEqual(store.load(), .strict)
    }

    func testConfirmedConsoleMustBelongToTheCurrentUser() {
        let policy = EditorPolicy.localShortcuts
        var fields: [String: Any] = [kCGSessionOnConsoleKey as String: true, kCGSessionLoginDoneKey as String: true]
        XCTAssertFalse(policy.allows(fields, userID: 501))
        fields[kCGSessionUserIDKey as String] = 502
        XCTAssertFalse(policy.allows(fields, userID: 501))
        fields[kCGSessionUserIDKey as String] = 501
        XCTAssertTrue(policy.allows(fields, userID: 501))
        XCTAssertFalse(EditorPolicy.strict.allows(fields, userID: 501))
        fields[kCGSessionOnConsoleKey as String] = false
        XCTAssertFalse(policy.allows(fields, userID: 501))
    }
}
