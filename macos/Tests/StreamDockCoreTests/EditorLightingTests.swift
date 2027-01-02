import XCTest
@testable import StreamDockCore

final class EditorLightingTests: XCTestCase {
    func testLightingCommitPreservesAppliedAssignmentsAndUnrelatedDraftEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("editor.yaml")
        let store = ConfigurationStore()
        XCTAssertNil(try store.editorSnapshot(from: url).bytes)
        let token = UUID()
        var key = KeyConfiguration(position: 0, label: "Saved", trigger: .shortcut(UUID()))
        key.shortcutToken = token
        var applied = DeckConfiguration(pages: [.init(name: "Home", keys: [key])])
        applied.settings.lighting = .solid(DeckRGB(10, 20, 30))
        let initialBytes = try store.save(applied, to: url)
        XCTAssertEqual(try store.editorSnapshot(from: url).bytes, initialBytes)
        var draft = applied
        draft.pages[0].keys[0].label = "Draft"
        draft.settings.pressFlash = true
        var lighting = applied.settings
        lighting.brightness = 100
        lighting.lighting = .off
        lighting.ledBrightness = 19
        let result = try store.saveEditorLighting(lighting, applied: applied, draft: draft,
                                                  previousBytes: initialBytes, to: url)
        let reopened = try store.editorSnapshot(from: url)
        XCTAssertEqual(reopened.bytes, result.bytes)
        XCTAssertEqual(reopened.layout.pages[0].keys[0].label, "Saved")
        XCTAssertEqual(reopened.layout.pages[0].keys[0].shortcutToken, token)
        XCTAssertEqual(reopened.layout.pages[0].keys[0].trigger, .shortcut(nil))
        XCTAssertEqual(result.applied.pages, applied.pages)
        XCTAssertFalse(reopened.layout.settings.pressFlash)
        XCTAssertEqual(result.draft.pages, draft.pages)
        XCTAssertTrue(result.draft.settings.pressFlash)
        XCTAssertEqual(result.draft.settings.brightness, 100)
        XCTAssertEqual(reopened.layout.settings.brightness, 100)
        XCTAssertEqual(reopened.layout.settings.ledBrightness, 19)
        var restored = reopened.layout.settings
        restored.selectSolidLighting()
        XCTAssertEqual(restored.lighting, .solid(DeckRGB(10, 20, 30)))

        var alternate = reopened.layout
        alternate.pages[0].name = "External edit"
        let externalBytes = try store.save(alternate, to: url)
        XCTAssertThrowsError(try store.saveEditorLighting(lighting, applied: result.applied, draft: result.draft,
                                                          previousBytes: result.bytes, to: url))
        XCTAssertThrowsError(try store.saveEditor(result.draft, previousBytes: result.bytes, to: url))
        XCTAssertEqual(try Data(contentsOf: url), externalBytes)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        if geteuid() != 0 {
            XCTAssertThrowsError(try store.saveEditorLighting(lighting, applied: alternate, draft: result.draft,
                                                              previousBytes: externalBytes, to: url))
            XCTAssertEqual(try Data(contentsOf: url), externalBytes, "Failed atomic write must preserve the last document")
        }
    }

    @MainActor
    func testLightingBatchCoalescesAndFlushesLatestValue() async {
        let batch = EditorLightingBatch()
        var settings = DeckSettings()
        var applied = [Int]()
        let timed = expectation(description: "timed latest value")
        for value in [70, 80, 100] {
            settings.brightness = value
            batch.stage(settings) { applied.append($0.brightness); timed.fulfill() }
        }
        XCTAssertTrue(applied.isEmpty)
        await fulfillment(of: [timed], timeout: 1)
        XCTAssertEqual(applied, [100])
        settings.brightness = 99
        batch.stage(settings) { applied.append($0.brightness) }
        batch.flush()
        batch.flush()
        XCTAssertEqual(applied, [100, 99])
    }
}
