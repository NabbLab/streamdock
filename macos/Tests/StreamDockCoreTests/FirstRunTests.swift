import CoreGraphics
import XCTest
@testable import StreamDockCore

final class FirstRunTests: XCTestCase {
    func testStartup() {
        XCTAssertEqual(StartupMode.resolve(["PATH": "/bin"]), .editor)
        XCTAssertEqual(StartupMode.resolve(["PATH": "/bin"], allowDeveloperModes: false), .editor)
        let path = "STREAMDOCK_CONFIG_PATH"
        let live = "STREAMDOCK_ENABLE_LIVE"
        let trial = "STREAMDOCK_LOCAL_TRIAL"
        XCTAssertEqual(StartupMode.resolve([live: "1"]), .live)
        for mode in [StartupMode.fixture, .trial, .diagnostic, .live] {
            XCTAssertEqual(StartupMode.resolve([mode.rawValue: "1", path: "/fixture.yaml"]), mode)
            XCTAssertEqual(StartupMode.resolve([mode.rawValue: "1", path: "/fixture.yaml"], allowDeveloperModes: false), .blocked)
        }
        XCTAssertEqual(StartupMode.resolve([StartupMode.preview.rawValue: "1"], allowDeveloperModes: false), .blocked)
        for flags in [[live: "0"], [path: "/fixture.yaml"], [trial: "1"],
                      [live: "1", trial: "1", path: "/fixture.yaml"],
                      [live: "1", path: ""], ["STREAMDOCK_UI_TESTING": "1"],
                      ["STREAMDOCK_UNKNOWN": "1"]] {
            XCTAssertEqual(StartupMode.resolve(flags), .blocked)
        }
    }

    func testEditorStartsEmptyAndReopensOnlyItsOwnFile() throws {
        XCTAssertNotEqual(ConfigurationStore.editorURL, ConfigurationStore.defaultConfigurationURL)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("editor.yaml")
        let store = ConfigurationStore()
        try store.save(.init(pages: [.init(name: "Legacy")]), to: root.appendingPathComponent("config.yaml"))
        var layout = try store.loadEditor(from: url)
        XCTAssertEqual(layout.pages.count, 1)
        XCTAssertTrue(layout.pages[0].keys.isEmpty)
        XCTAssertNotEqual(layout.pages[0].name, "Legacy")
        layout.pages[0].name = "Saved"
        try store.save(layout, to: url)
        XCTAssertEqual(try store.loadEditor(from: url).pages.first?.name, "Saved")
        try Data("pages: [".utf8).write(to: url)
        XCTAssertThrowsError(try store.loadEditor(from: url))
    }

    func testPhysicalPolicyAfterSave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ConfigurationStore()
        for kind in KeyTrigger.Kind.allCases {
            var key = KeyConfiguration(position: 0, trigger: .blank(kind))
            key.allowWhenLocked = true
            try store.save(.init(pages: [.init(keys: [key])]), to: url)
            let applied = try XCTUnwrap(store.load(from: url).pages.first?.keys.first)
            let allowed = [.none, .native, .switchPage, .sleepDeck].contains(kind)
            XCTAssertEqual(EditorPolicy.localShortcuts.permitsPhysicalKey(applied), allowed || kind == .shortcut)
            for policy in [EditorPolicy.strict, .localBuiltIns] {
                XCTAssertEqual(policy.permitsPhysicalKey(applied), allowed)
                XCTAssertTrue(policy.permitsPhysicalKey(nil))
            }
        }
    }

    func testEditorRequiresPositiveConsoleAndLogin() {
        let console = kCGSessionOnConsoleKey as String
        let login = kCGSessionLoginDoneKey as String
        var fields: [String: Any] = [console: true, login: true]
        XCTAssertFalse(EditorPolicy.strict.allows(fields))
        XCTAssertTrue(EditorPolicy.localBuiltIns.allows(fields))
        XCTAssertTrue(EditorPolicy.localShortcuts.allows(fields))
        fields["CGSSessionScreenIsLocked"] = true
        XCTAssertFalse(EditorPolicy.strict.allows(fields))
        XCTAssertTrue(EditorPolicy.localBuiltIns.allows(fields))
        XCTAssertTrue(EditorPolicy.localShortcuts.allows(fields))
        fields["CGSSessionScreenIsLocked"] = false
        XCTAssertTrue(EditorPolicy.strict.allows(fields))
        for field in [console, login] {
            for invalid: Any? in [nil, false, NSNumber(value: 1), "true"] {
                var denied = fields
                denied[field] = invalid
                XCTAssertFalse(EditorPolicy.localBuiltIns.allows(denied))
                XCTAssertFalse(EditorPolicy.strict.allows(denied))
                XCTAssertFalse(EditorPolicy.localShortcuts.allows(denied))
            }
        }
    }
}
