import XCTest
@testable import StreamDockCore

final class LayoutImportTests: XCTestCase {
    private func withFolder(_ run: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try run(folder)
    }

    func testTrialPreviewBackupAndReloadDoesNotMigrateAuthority() throws {
        try withFolder { folder in
            let source = folder.appendingPathComponent("trial.yaml")
            let editor = folder.appendingPathComponent("editor.yaml")
            var input = DeckConfiguration()
            input.pages[0].name = "Home"
            input.settings.lighting = .solid(DeckRGB(32, 64, 176))
            input.settings.ledBrightness = 5
            input.settings.webServerEnabled = true
            input.settings.environmentFile = "not-read.env"
            input.settings.resourceRoot = "/not-read"
            input.pages[0].keys = [
                .init(position: 0, label: "Fixture Shortcut", image: "not-read.png", trigger: .shortcut(UUID())),
                .init(position: 1, trigger: .shellCommand(.init(source: "not executed"))),
                .init(position: 17, trigger: .native(.mute), allowWhenLocked: true),
            ]
            let bindings = ShortcutBindings(read: { [:] }, write: { _ in })
            let tokenized = bindings.save(input) { _ in }
            let token = try XCTUnwrap(tokenized.pages[0].keys[0].shortcutToken)
            let currentStore = ConfigurationStore()
            try currentStore.save(tokenized, to: source)
            let normal = try String(contentsOf: source, encoding: .utf8)
            let trial = Data(("m18LocalTrialV1:\n" + normal.split(separator: "\n").filter {
                !$0.hasPrefix("version:")
            }.map { "  " + $0 }.joined(separator: "\n") + "\n").utf8)
            try trial.write(to: source)
            let previous = Data("# keep this comment exactly\npages: [{name: Before}]\n".utf8)
            try previous.write(to: editor)

            let prepared = try LayoutImport.prepare(source: source, destination: editor)
            XCTAssertTrue(prepared.replacesExisting)
            XCTAssertEqual(prepared.shortcutCount, 1)
            XCTAssertEqual(prepared.omittedActionCount, 1)
            XCTAssertEqual(prepared.omittedImageCount, 1)
            XCTAssertEqual(try Data(contentsOf: editor), previous)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
            let backup = try XCTUnwrap(prepared.commit())
            XCTAssertEqual(try Data(contentsOf: backup), previous)
            XCTAssertEqual(try Data(contentsOf: source), trial)
            let loaded = try currentStore.loadEditor(from: editor)
            XCTAssertEqual(loaded.settings.lighting, input.settings.lighting)
            XCTAssertEqual(loaded.settings.ledBrightness, 5)
            XCTAssertFalse(loaded.settings.webServerEnabled)
            XCTAssertNil(loaded.settings.resourceRoot)
            XCTAssertNil(loaded.settings.environmentFile)
            XCTAssertEqual(loaded.pages[0].keys.map(\.position), [0, 1, 17])
            let key = loaded.pages[0].keys[0]
            let index = "\(token.uuidString)/\(loaded.pages[0].id.uuidString)/\(key.id.uuidString)/0"
            let previouslyAuthorized = ShortcutBindings(read: { [index: UUID().uuidString] }, write: { _ in
                XCTFail("Import must not touch local Shortcut records")
            })
            XCTAssertNil(key.shortcutToken)
            XCTAssertEqual(previouslyAuthorized.restore(loaded).pages[0].keys[0].trigger, .shortcut(nil))
            XCTAssertEqual(loaded.pages[0].keys[1].trigger, .none)
            XCTAssertEqual(loaded.pages[0].keys[2].trigger, .native(.mute))
            XCTAssertFalse(loaded.pages[0].keys[2].allowWhenLocked)
        }
    }

    func testInvalidInputAndDestinationChangesAreRejectedWithoutReplacement() throws {
        try withFolder { folder in
            let source = folder.appendingPathComponent("source.yml")
            let editor = folder.appendingPathComponent("editor.yaml")
            for invalid in [
                "other: []", "pages: []", "version: 99\npages: [{}]", "m18LocalTrialV1: {pages: []}",
                "pages: [{name: A}, {name: a}]", "pages: [{}]\n---\npages: [{}]",
                "pages: [{name: &label A, unused: *label}]", "pages: [{name: A, name: B}]",
            ] {
                try Data(invalid.utf8).write(to: source)
                XCTAssertThrowsError(try LayoutImport.prepare(source: source, destination: editor), invalid)
                XCTAssertFalse(FileManager.default.fileExists(atPath: editor.path))
            }
            try Data("pages: [{name: Imported}]".utf8).write(to: source)
            XCTAssertThrowsError(try LayoutImport.prepare(source: source, destination: source))
            let prepared = try LayoutImport.prepare(source: source, destination: editor)
            let new = Data("pages: [{name: Changed}]".utf8)
            try new.write(to: editor)
            XCTAssertThrowsError(try prepared.commit())
            XCTAssertEqual(try Data(contentsOf: editor), new)
        }
    }

    func testFirstImportCreatesNoBackupAndSecondImportBacksUpUnreadableYAML() throws {
        try withFolder { folder in
            let source = folder.appendingPathComponent("source.yml")
            let editor = folder.appendingPathComponent("editor.yaml")
            try Data("version: 2\npages: [{name: Imported}]".utf8).write(to: source)
            let fresh = try LayoutImport.prepare(source: source, destination: editor)
            XCTAssertFalse(fresh.replacesExisting)
            XCTAssertNil(try fresh.commit())
            let invalidYAML = Data([0xFF, 0xFE])
            try invalidYAML.write(to: editor)
            let replacement = try LayoutImport.prepare(source: source, destination: editor)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(replacement.commit())), invalidYAML)
            XCTAssertEqual(try ConfigurationStore().loadEditor(from: editor).pages[0].name, "Imported")
        }
    }
}
