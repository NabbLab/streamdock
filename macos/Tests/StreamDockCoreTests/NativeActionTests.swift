import XCTest
import CoreGraphics
@testable import StreamDockCore

private final class MockOutput: OutputDevice {
    var reads: [UInt32] = []
    var writes: [UInt32] = []
    var level: Float = 0
    func mute() throws -> UInt32 {
        guard !reads.isEmpty else { throw AudioFailure.unsupported }
        return reads.removeFirst()
    }
    func setMute(_ value: UInt32) { writes.append(value) }
    func volume() -> Float { level }
    func setVolume(_ value: Float) { level = value }
}

final class NativeActionTests: XCTestCase {
    func testTrialRequiresExplicitConsoleLoginWithoutClassifyingLock() {
        let console = kCGSessionOnConsoleKey as String
        let login = kCGSessionLoginDoneKey as String
        let lock = "CGSSessionScreenIsLocked"
        var fields: [String: Any] = [console: true, login: true]
        XCTAssertEqual(DeckSession.classify(fields), .unknown)
        for value in [nil, false, true, "invalid", NSNumber(value: 1)] as [Any?] {
            fields[lock] = value
            XCTAssertEqual(DeckSession.classify(fields, localTrial: true), .trialConsole)
            for name in [console, login] {
                for invalid in [nil, false, "true", NSNumber(value: 1)] as [Any?] {
                    var sample = fields
                    sample[name] = invalid
                    XCTAssertEqual(DeckSession.classify(sample, localTrial: true), .unknown)
                }
            }
        }
    }

    func testTrialPhysicalAllowlistAndFixtureValidation() {
        let supported: [KeyTrigger.Kind] = [.none, .sleepDeck, .switchPage, .native, .shortcut]
        XCTAssertTrue(DeckSession.trialConsole.permits(.physical))
        for kind in KeyTrigger.Kind.allCases {
            let key = KeyConfiguration(position: 0, trigger: .blank(kind))
            let layout = DeckConfiguration(pages: [DeckPage(keys: [key])])
            XCTAssertEqual(LocalTrial.accepts(layout), supported.contains(kind))
            XCTAssertEqual(DeckSession.trialConsole.permits(.physical, key: key), supported.contains(kind))
            for origin: PressOrigin in [.inspector, .ipc, .web] {
                XCTAssertFalse(DeckSession.trialConsole.permits(origin, key: key))
            }
        }
    }

    func testTrialLoginRegistrationAllowsAbsentButNotExistingService() {
        XCTAssertTrue(LocalTrial.canRequestLoginRegistration(status: .notFound))
        XCTAssertTrue(LocalTrial.canRequestLoginRegistration(status: .notRegistered))
        XCTAssertFalse(LocalTrial.canRequestLoginRegistration(status: .enabled))
        XCTAssertFalse(LocalTrial.canRequestLoginRegistration(status: .requiresApproval))
    }

    func testTrialLoginPolicy() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suffix = ".build/local-trial-xcode/Build/Products/Debug/StreamDock.app"
        let bundle = root.appendingPathComponent(suffix, isDirectory: true)
        let file = try XCTUnwrap(LocalTrial.workspace(bundle: bundle))
        XCTAssertNil(LocalTrial.workspace(bundle: root.appendingPathComponent("StreamDock.app")))
        let path = root.path + "/.build/local-trial/m18-local-trial.yaml"
        let identity = ["fixture": path, "bundle": bundle.path]
        let login = try XCTUnwrap(file.loginEnvironment(environment: [:], consent: identity, serviceEnabled: true))
        XCTAssertEqual(login, ["STREAMDOCK_LOCAL_TRIAL": "1", "STREAMDOCK_CONFIG_PATH": path])
        XCTAssertThrowsError(try file.load(environment: login))
        XCTAssertNil(file.loginEnvironment(environment: [:], consent: nil, serviceEnabled: true))
        XCTAssertNil(file.loginEnvironment(environment: [:], consent: identity, serviceEnabled: false))
        for field in ["fixture", "bundle", "remove"] {
            var changed = identity
            changed[field] = "other"
            XCTAssertNil(file.loginEnvironment(environment: [:], consent: changed, serviceEnabled: true))
        }
        for mode in ["SHORTCUT_PREVIEW", "UI_TESTING", "HARDWARE_DIAGNOSTIC", "ENABLE_LIVE",
                     "LOCAL_TRIAL", "CONFIG_PATH"] {
            for value in ["", "0", "1"] {
                XCTAssertNil(file.loginEnvironment(environment: ["STREAMDOCK_" + mode: value],
                                                   consent: identity, serviceEnabled: true))
            }
        }
    }

    func testTrialFixturePersistence() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let file = LocalTrial.Fixture(buildRoot: root)
        let folder = root.appendingPathComponent("local-trial")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let url = folder.appendingPathComponent("m18-local-trial.yaml")
        let env = ["STREAMDOCK_CONFIG_PATH": url.path, "STREAMDOCK_LOCAL_TRIAL": "1"]
        let valid = "m18LocalTrialV1:\n  pages:\n    - name: Home\n      keys: []\n"
        XCTAssertThrowsError(try file.load(environment: env))
        try Data(valid.utf8).write(to: url)
        var layout = try file.load(environment: env)
        XCTAssertEqual(layout.pages.first?.name, "Home")
        XCTAssertFalse(layout.settings.pressFlash)
        layout.settings.pressFlash = true
        layout.pages[0].name = "Audio"
        try file.save(layout, to: url)
        XCTAssertEqual(try file.load(environment: env), layout)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("press_flash: true"))
        XCTAssertFalse(try JSONDecoder().decode(DeckSettings.self, from: Data("{}".utf8)).pressFlash)
        XCTAssertThrowsError(try file.load(environment: ["STREAMDOCK_CONFIG_PATH": url.path]))
        for path in ["relative.yaml", folder.path + "/config.yaml", folder.path + "/./m18-local-trial.yaml",
                     folder.path + "/M18-LOCAL-TRIAL.yaml",
                     ConfigurationStore.defaultConfigurationURL.path] + ConfigurationStore.legacyConfigurationURLs.map({ $0.path }) {
            var alias = env
            alias["STREAMDOCK_CONFIG_PATH"] = path
            XCTAssertThrowsError(try file.load(environment: alias))
        }
        for foreign in ["project: other", "pages: [{name: Home}]", "m18LocalTrialV1: {}",
                        "m18LocalTrialV1: {pages: []}", "m18LocalTrialV2: {pages: [{}]}", "project: other\n" + valid] {
            try Data(foreign.utf8).write(to: url)
            XCTAssertThrowsError(try file.load(environment: env))
            XCTAssertThrowsError(try file.save(layout, to: url))
            XCTAssertEqual(try Data(contentsOf: url), Data(foreign.utf8))
        }

        let sibling = root.appendingPathComponent("local-trial-other")
        try manager.createDirectory(at: sibling, withIntermediateDirectories: false)
        let target = sibling.appendingPathComponent(url.lastPathComponent)
        try Data(valid.utf8).write(to: target)
        try manager.removeItem(at: url)
        try manager.linkItem(at: target, to: url)
        XCTAssertThrowsError(try file.load(environment: env))
        XCTAssertThrowsError(try file.save(layout, to: url))
        try manager.removeItem(at: url)
        try manager.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertThrowsError(try file.load(environment: env))
        XCTAssertThrowsError(try file.save(layout, to: url))
        try manager.removeItem(at: folder)
        try manager.createSymbolicLink(at: folder, withDestinationURL: sibling)
        XCTAssertThrowsError(try file.load(environment: env))
        XCTAssertThrowsError(try file.save(layout, to: url))
        XCTAssertEqual(try Data(contentsOf: target), Data(valid.utf8))
    }

    @MainActor
    func testTrialRechecksSessionAtShortcutSpawn() {
        for command: ShortcutCommand in [.list, .run(UUID())] {
            for state: DeckSession in [.unknown, .trialConsole] {
                var attempted = false
                command.launch(localTrial: true, session: { state }, spawn: { _ in
                    attempted = true
                    throw CancellationError()
                }) { XCTAssertNil($0) }
                XCTAssertEqual(attempted, state == .trialConsole)
            }
        }
    }

    func testPolicyAndCoding() throws {
        let old = try JSONDecoder().decode(KeyConfiguration.self, from: Data(#"{"position":1}"#.utf8))
        XCTAssertFalse(old.allowWhenLocked)
        for origin: PressOrigin in [.physical, .ipc, .web, .inspector] {
            for trigger: KeyTrigger in [.sleepDeck, .switchPage("next"), .shellCommand(.init()), .none] {
                let key = KeyConfiguration(position: 0, trigger: trigger, allowWhenLocked: true)
                XCTAssertFalse(DeckSession.unknown.permits(origin, key: key))
                XCTAssertFalse(DeckSession.locked.permits(origin, key: key))
                XCTAssertTrue(DeckSession.unlocked.permits(origin, key: key))
            }
            XCTAssertFalse(DeckSession.locked.permits(origin))
            XCTAssertFalse(DeckSession.unknown.permits(origin))
            for action in NativeAction.allCases {
                for opted in [true, false] {
                    let key = KeyConfiguration(position: 1, trigger: .native(action), allowWhenLocked: opted)
                    let data = try JSONEncoder().encode(key)
                    XCTAssertEqual(try JSONDecoder().decode(KeyConfiguration.self, from: data), key)
                    XCTAssertFalse(DeckSession.unknown.permits(origin, key: key))
                    XCTAssertEqual(DeckSession.locked.permits(origin, key: key), opted && origin == .physical)
                    XCTAssertEqual(DeckSession.unlocked.permits(origin, key: key), origin == .physical)
                }
            }
        }
    }

    func testStrictSession() {
        let lock = "CGSSessionScreenIsLocked"
        let fields: [String: Any] = [kCGSessionOnConsoleKey as String: true,
                                     kCGSessionLoginDoneKey as String: true, lock: false]
        XCTAssertEqual(DeckSession.classify(fields), .unlocked)
        for name in fields.keys {
            var sample = fields
            sample[name] = nil
            XCTAssertEqual(DeckSession.classify(sample), .unknown)
            sample[name] = NSNumber(value: 1)
            XCTAssertEqual(DeckSession.classify(sample), .unknown)
            sample[name] = name == lock
            XCTAssertEqual(DeckSession.classify(sample), name == lock ? .locked : .unknown)
        }
    }

    func testMutePresentationAfterFailedReadback() {
        let output = MockOutput()
        output.reads = [0]
        let audio = DeckAudio { output }
        let result = try? audio.toggleMute()
        XCTAssertEqual(output.writes, [1])
        XCTAssertNil(result)

        let key = KeyConfiguration(position: 0, label: "Mute", image: "custom.png", trigger: .native(.mute))
        let unknown = DeckKeyPresentation(key: key, muted: result?.muted, active: true)
        let unmuted = DeckKeyPresentation(key: key, muted: false, active: true)
        let muted = DeckKeyPresentation(key: key, muted: true, active: false)
        XCTAssertNil(unknown.key.image)
        XCTAssertEqual(unknown.key.label, "Mute")
        XCTAssertFalse(unknown.isActive)
        XCTAssertNotEqual(unknown, unmuted)
        XCTAssertNotEqual(unknown, muted)
        XCTAssertEqual(KeyIcon.symbol(for: unknown.key), "questionmark.circle")
        XCTAssertNil(unmuted.key.image)
        XCTAssertNil(muted.key.image)
        XCTAssertEqual(unmuted.key.label, "Mute")
        XCTAssertEqual(muted.key.label, "Unmute")
        XCTAssertEqual(KeyIcon.symbol(for: unmuted.key), "speaker.wave.2")
        XCTAssertEqual(KeyIcon.symbol(for: muted.key), "speaker.slash")
        XCTAssertFalse(unmuted.isActive)
        XCTAssertFalse(muted.isActive)
        XCTAssertTrue(DeckKeyPresentation(key: .init(position: 1), muted: true, active: true).isActive)
    }

    func testMutePresentationUsesDefaultTextWithoutChangingCustomLabels() {
        let blank = KeyConfiguration(position: 0, label: "", trigger: .native(.mute))
        XCTAssertEqual(DeckKeyPresentation(key: blank, muted: true, active: false).key.label, "Unmute")
        XCTAssertEqual(DeckKeyPresentation(key: blank, muted: nil, active: false).key.label, "Mute")

        let custom = KeyConfiguration(position: 0, label: "Office Audio", trigger: .native(.mute))
        for muted in [true, false, nil] as [Bool?] {
            XCTAssertEqual(DeckKeyPresentation(key: custom, muted: muted, active: false).key.label, custom.label)
        }
        let other = KeyConfiguration(position: 0, label: "Mute", trigger: .native(.volumeDown))
        XCTAssertEqual(DeckKeyPresentation(key: other, muted: true, active: false).key, other)
    }

    func testIconAliasesAndShortcutDefault() {
        var key = KeyConfiguration(position: 0)
        XCTAssertNil(KeyIcon.symbol(for: key))
        key.trigger = .shortcut(nil)
        XCTAssertEqual(KeyIcon.symbol(for: key), "square.stack.3d.up.fill")
        for (name, symbol) in ["brightness": "sun.max.fill", "sun": "sun.max.fill",
                               "minus": "minus", "bulb": "lightbulb.fill", "fan": "fan.ceiling.fill", "dot": "circle.fill",
                               "cycle": "arrow.triangle.2.circlepath", "refresh": "arrow.clockwise"] {
            key.icon = name
            XCTAssertEqual(KeyIcon.symbol(for: key), symbol)
        }
    }

    @MainActor
    func testKeyLabelsWrapAndTruncateAtDeckWidth() {
        XCTAssertEqual(KeyLabelLayout.lines(for: "Fan"), ["Fan"])
        XCTAssertEqual(KeyLabelLayout.lines(for: "Ceiling Fan Light"), ["Ceiling Fan", "Light"])
        XCTAssertTrue(KeyLabelLayout.lines(for: "   ").isEmpty)

        let long = KeyLabelLayout.lines(for: "Ceiling Fan Light in the Upstairs Bedroom")
        XCTAssertEqual(long.count, 2)
        XCTAssertEqual(long.first, "Ceiling Fan")
        XCTAssertTrue(long.last?.hasSuffix("…") == true)
        let emoji = "👩🏽‍💻"
        let emojiLines = KeyLabelLayout.lines(for: String(repeating: emoji, count: 30))
        XCTAssertEqual(emojiLines.count, 2)
        XCTAssertTrue(emojiLines.last?.hasSuffix("…") == true)
        XCTAssertTrue(emojiLines.joined().dropLast().allSatisfy { String($0) == emoji })
    }

    @MainActor
    func testFanIconRendersOnLCD() throws {
        var key = KeyConfiguration(position: 0, label: "Fan")
        let textOnly = try KeyFaceRenderer.jpegData(for: key)
        key.icon = "fan"
        XCTAssertNotEqual(try KeyFaceRenderer.jpegData(for: key), textOnly)
    }

    @MainActor
    func testLCDRendererDistinguishesMuteAndFeedbackStates() throws {
        let mute = KeyConfiguration(position: 0, label: "Mute", trigger: .native(.mute))
        let muteImages = try [nil, false, true].map { state in
            let face = DeckKeyPresentation(key: mute, muted: state, active: false)
            return try KeyFaceRenderer.jpegData(for: face.key, isActive: face.isActive)
        }
        XCTAssertEqual(Set(muteImages).count, 3)

        let minus = KeyConfiguration(position: 1, label: "Down", icon: "minus")
        let indicatorImages = try [(false, false), (true, false), (false, true), (true, true)].map {
            try KeyFaceRenderer.jpegData(for: minus, isActive: $0.0, flashing: $0.1)
        }
        XCTAssertEqual(Set(indicatorImages).count, 4)
    }

    @MainActor
    func testFlashReplacementIndependenceAndCancellation() async {
        let flashes = PressFlashes()
        var restored: [Int] = []
        let first = flashes.begin(at: 1, duration: .zero) { restored.append(-1) }
        let other = flashes.begin(at: 2, duration: .seconds(60)) { restored.append(2) }
        let latest = flashes.begin(at: 1, duration: .zero) { restored.append(1) }
        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(flashes.contains(1))
        await latest.value
        await first.value
        XCTAssertEqual(restored, [1])
        XCTAssertFalse(flashes.contains(1))
        XCTAssertTrue(flashes.contains(2))
        flashes.cancelAll()
        await other.value
        XCTAssertFalse(flashes.contains(2))
        XCTAssertEqual(restored, [1])
    }

    func testAudio() throws {
        let output = MockOutput()
        var lookups = 0
        let audio = DeckAudio { lookups += 1; return output }
        output.reads = [0, 1, 1, 1, 0]
        XCTAssertTrue(try audio.toggleMute().muted)
        let unchanged = try audio.toggleMute()
        XCTAssertTrue(unchanged.muted)
        XCTAssertFalse(unchanged.changed)
        XCTAssertThrowsError(try audio.toggleMute())
        XCTAssertThrowsError(try audio.toggleMute())
        XCTAssertEqual(output.writes, [1, 0, 1])
        output.level = 0.99
        try audio.adjust(up: true)
        XCTAssertEqual(output.level, 1)
        output.level = 0.01
        try audio.adjust(up: false)
        XCTAssertEqual(output.level, 0)
        XCTAssertEqual(lookups, 6)
    }

    func testDeniedDownIsConsumedUntilRelease() {
        var filter = ButtonPressFilter()
        func dispatch(_ state: DeckSession) -> Bool {
            filter.accepts(position: 0, isDown: true) && state.permits(.physical)
        }
        XCTAssertFalse(dispatch(.unknown))
        XCTAssertFalse(dispatch(.unlocked))
        XCTAssertFalse(filter.accepts(position: 0, isDown: false))
        XCTAssertTrue(dispatch(.unlocked))
    }

    @MainActor
    func testSessionRevokedBeforeShortcutLaunch() {
        for state: DeckSession in [.unknown, .locked] {
            for command: ShortcutCommand in [.list, .run(UUID())] {
                command.launch(session: { state }, spawn: { _ in
                    XCTFail("Denied command reached spawn")
                    throw CancellationError()
                }) { XCTAssertNil($0) }
            }
        }
    }

    @MainActor
    func testEditorDenialAtProcessBoundary() {
        for command in [ShortcutCommand.list, .run(UUID())] {
            command.launchIfAllowed({ false }, spawn: { _ in XCTFail("Unauthorized process") }) {
                XCTAssertNil($0)
            }
        }
    }

    @MainActor
    func testShortcutCommands() {
        let id = UUID()
        let list = ShortcutCommand.list.process()
        XCTAssertEqual(list.executableURL?.path, "/usr/bin/shortcuts")
        XCTAssertEqual(list.arguments, ["list", "--show-identifiers"])
        XCTAssertTrue(list.standardOutput is Pipe)
        let run = ShortcutCommand.run(id).process()
        XCTAssertEqual(list.environment, ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        XCTAssertEqual(run.environment, list.environment)
        XCTAssertEqual(run.executableURL, list.executableURL)
        XCTAssertEqual(run.arguments, ["run", id.uuidString])
        XCTAssertTrue(run.standardInput as? FileHandle === FileHandle.nullDevice)
        XCTAssertTrue(run.standardOutput as? FileHandle === FileHandle.nullDevice)
        XCTAssertTrue(run.standardError as? FileHandle === FileHandle.nullDevice)
        XCTAssertTrue(childEnvironment(["STREAMDOCK_LIGHT_WEBHOOK": "x", "STREAMDOCK_FAN_WEBHOOK": "y",
                                        "STREAMDOCK_ENABLE_LIVE": "1", "STREAMDOCK_LOCAL_TRIAL": "1"]).isEmpty)
    }

    func testShortcutSaveAndRestart() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        let files = ConfigurationStore()
        var disk = ShortcutBindings.Records()
        func localStore() -> ShortcutBindings {
            ShortcutBindings(read: { disk }, write: { disk = $0 })
        }
        let id = UUID()
        let key = KeyConfiguration(position: 2, trigger: .shortcut(id))
        let draft = DeckConfiguration(pages: [.init(keys: [key])])
        let saved = try localStore().save(draft) { try files.save($0, to: url) }
        let yaml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(yaml.contains("shortcutToken"))
        XCTAssertFalse(yaml.localizedCaseInsensitiveContains(id.uuidString))
        let decoded = try files.load(from: url)
        XCTAssertEqual(decoded.pages[0].keys[0].trigger, .shortcut(nil))
        XCTAssertEqual(localStore().restore(decoded), saved)

        let foreign = ShortcutBindings(read: { [:] }, write: { _ in XCTFail() })
        XCTAssertEqual(foreign.restore(decoded).pages[0].keys[0].trigger, .shortcut(nil))
        var changed = decoded
        changed.pages[0].keys[0].id = UUID()
        XCTAssertEqual(localStore().restore(changed).pages[0].keys[0].trigger, .shortcut(nil))
        changed = decoded
        changed.pages[0].keys[0].shortcutToken = UUID()
        XCTAssertEqual(localStore().restore(changed).pages[0].keys[0].trigger, .shortcut(nil))

        var preview = saved
        preview.pages[0].keys[0].trigger = .shortcut(UUID())
        XCTAssertEqual(localStore().restore(decoded), saved)
        XCTAssertThrowsError(try localStore().save(preview) { _ in throw CocoaError(.fileWriteUnknown) })
        XCTAssertEqual(localStore().restore(decoded), saved)
        preview.pages[0].keys[0].trigger = .shortcut(nil)
        _ = localStore().save(preview) { _ in }
        XCTAssertTrue(disk.isEmpty)
        XCTAssertEqual(localStore().restore(decoded).pages[0].keys[0].trigger, .shortcut(nil))
    }

    func testInjectedShortcutMetadataCannotBind() throws {
        let json = #"{"position":0,"trigger":{"type":"shortcut","uuid":"\#(UUID())","name":"Injected"}}"#
        let key = try JSONDecoder().decode(KeyConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(key.trigger, .shortcut(nil))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(key), as: UTF8.self).contains("Injected"))
    }

    func testShortcutPolicyAndImport() throws {
        let id = UUID()
        let key = KeyConfiguration(position: 1, trigger: .shortcut(id), allowWhenLocked: true)
        for origin: PressOrigin in [.physical, .inspector, .ipc, .web] {
            XCTAssertFalse(DeckSession.unknown.permits(origin, key: key))
            XCTAssertFalse(DeckSession.locked.permits(origin, key: key))
            XCTAssertEqual(DeckSession.unlocked.permits(origin, key: key), origin == .physical)
        }
        let data = try JSONEncoder().encode(key)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(id.uuidString))
        XCTAssertEqual(try JSONDecoder().decode(KeyConfiguration.self, from: data).trigger, .shortcut(nil))
        for old in ["light", "fan"] {
            let legacy = Data(#"{"type":"native","native":"\#(old)"}"#.utf8)
            XCTAssertEqual(try JSONDecoder().decode(KeyTrigger.self, from: legacy), .none)
        }
    }

    @MainActor
    func testPreviewCatalogListsSamplesAndRejectsExecution() throws {
        let library = ShortcutLibrary.samplePreview()
        XCTAssertNil(library.entries)
        library.refresh()
        let entries = try XCTUnwrap(library.entries)
        XCTAssertEqual(entries.map(\.name), ["Start Focus Session", "Desk Lighting", "Open Daily Notes"])
        let selected = try XCTUnwrap(entries.first)
        XCTAssertEqual(library.available(selected.id), selected)
        var outcome: Bool?
        library.press(selected.id) { outcome = $0 }
        XCTAssertEqual(outcome, false)
        XCTAssertFalse(library.busy)
    }

    @MainActor
    func testShortcutStartupAndPickerLoadOnlyListAndDropPressesWhileLoading() {
        let id = UUID()
        var commands = [ShortcutCommand]()
        var finish: ShortcutLibrary.Completion?
        let library = ShortcutLibrary { command, done in
            commands.append(command)
            finish = done
        }
        let unbound = KeyConfiguration(position: 0, trigger: .shortcut(nil))
        let bound = KeyConfiguration(position: 1, trigger: .shortcut(id))
        library.prepareSavedBindings(in: .init(pages: [.init(keys: [unbound])]))
        XCTAssertTrue(commands.isEmpty)

        library.prepareSavedBindings(in: .init(pages: [.init(keys: [bound])]))
        library.loadIfNeeded()
        XCTAssertEqual(commands, [.list])
        XCTAssertTrue(library.isLoading)
        library.press(id) { XCTAssertFalse($0) }
        finish?(Data("Renamed Shortcut (\(id))".utf8))
        XCTAssertFalse(library.isLoading)
        library.loadIfNeeded()
        XCTAssertEqual(commands, [.list])
        library.press(id) { XCTAssertTrue($0) }
        XCTAssertEqual(commands, [.list, .run(id)])
        finish?(Data())

        var pickerCommands = [ShortcutCommand]()
        let picker = ShortcutLibrary { command, done in
            pickerCommands.append(command)
            done(Data())
        }
        picker.loadIfNeeded()
        picker.loadIfNeeded()
        XCTAssertEqual(pickerCommands, [.list])
        picker.refresh()
        XCTAssertEqual(pickerCommands, [.list, .list])
    }

    @MainActor
    func testShortcutRefreshAndDispatch() {
        var commands = [ShortcutCommand]()
        var finish: ShortcutLibrary.Completion?
        let library = ShortcutLibrary { command, done in
            commands.append(command)
            finish = done
        }
        let id = UUID()
        let other = UUID()
        func refresh(_ text: String) {
            library.refresh()
            XCTAssertEqual(commands.last, .list)
            finish?(Data(text.utf8))
        }
        XCTAssertTrue(commands.isEmpty)
        refresh("")
        XCTAssertEqual(library.entries, [])
        refresh("Bad (not-a-uuid)")
        XCTAssertTrue(library.failed)
        refresh("A (\(id))\nB (\(id))")
        XCTAssertTrue(library.failed)
        refresh("A (\(id))\nA (\(other))")
        XCTAssertNil(library.available(id))
        refresh("A (\(other))")
        XCTAssertNil(library.available(id))
        library.press(id) { XCTAssertFalse($0) }
        XCTAssertEqual(commands.count, 5)
        refresh("New (name) (\(id))\r\nA (\(other))")
        XCTAssertEqual(library.available(id)?.name, "New (name)")
        library.press(id) { XCTAssertFalse($0) }
        library.press(other) { XCTAssertFalse($0) }
        finish?(nil)
        XCTAssertFalse(library.busy)
        XCTAssertEqual(commands.count, 7)
        XCTAssertEqual(commands.last, .run(id))
    }
}

final class M18ControlTests: XCTestCase {
    func testBottomDefaultsAndSavedOverrides() throws {
        let store = ConfigurationStore()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("pages: []\n".utf8).write(to: url)
        XCTAssertEqual(try store.load(from: url).settings.lighting, .unchanged)
        let positions = StreamDockProtocol.bottomButtonPositions
        XCTAssertEqual(positions.map { BottomButton.fallback(at: $0, binding: nil) }, ["prev", "first", "next"])
        XCTAssertNil(BottomButton.fallback(at: 14, binding: nil))
        let keys = [KeyConfiguration(position: 15, trigger: .none),
                    KeyConfiguration(position: 16, trigger: .switchPage("next")),
                    KeyConfiguration(position: 17, trigger: .native(.volumeUp))]
        var layout = DeckConfiguration(pages: [DeckPage(keys: keys)])
        for setting in [DeckLighting.unchanged, .deviceDefault, .off, .solid(DeckRGB(0, 128, 255))] {
            layout.settings.lighting = setting
            try store.save(layout, to: url)
            let saved = try store.load(from: url)
            XCTAssertEqual(saved, layout)
            for key in saved.pages[0].keys {
                XCTAssertNil(BottomButton.fallback(at: key.position, binding: key))
            }
        }
        for value in ["#abc", "abcdef", "#abcdef00", "#-12345", "#12345g", " #abcdef", "rainbow"] {
            try Data("settings: {lighting: '\(value)'}\npages: [{name: Media, keys: []}]\n".utf8).write(to: url)
            let saved = try store.load(from: url)
            XCTAssertEqual(saved.settings.lighting, .unchanged, value)
            XCTAssertEqual(saved.pages.map(\.name), ["Media"], value)
        }
    }

    func testRenamePage() {
        let page = DeckPage(name: "Media", keys: [.init(position: 1, trigger: .switchPage("MEDIA"))])
        let targets = ["media", "prev", "first", "next", "Other", " Media"]
        let other = DeckPage(name: "Other", keys: targets.enumerated().map {
            KeyConfiguration(position: $0.offset + 12, trigger: .switchPage($0.element))
        })
        let original = DeckConfiguration(pages: [page, other])
        var draft = original
        for invalid in [" \n", " oTHER ", "prev", "NEXT", "First"] {
            draft.renamePage(id: page.id, to: invalid)
            XCTAssertEqual(draft, original)
        }
        draft.renamePage(id: page.id, to: " Audio ")
        XCTAssertEqual(draft.pages[0].id, page.id)
        XCTAssertEqual(draft.pages[0].name, "Audio")
        XCTAssertEqual(draft.pages[0].keys[0].trigger, .switchPage("Audio"))
        XCTAssertEqual(draft.pages[1].keys.map(\.trigger),
                       ["Audio", "prev", "first", "next", "Other", " Media"].map { .switchPage($0) })
    }

    func testSolidColorSurvivesModeChangesAndReload() throws {
        let store = ConfigurationStore()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("settings: {lighting: '#1372ab'}\npages: []\n".utf8).write(to: url)
        let original = try store.load(from: url)
        XCTAssertEqual(original.settings.lighting, .solid(DeckRGB(19, 114, 171)))

        var draft = original
        draft.settings.lighting = .off
        draft.settings.lighting = .deviceDefault
        draft.settings.selectSolidLighting()
        XCTAssertEqual(draft, original)

        for mode in [DeckLighting.off, .deviceDefault] {
            draft.settings.lighting = .solid(.black)
            draft.settings.lighting = mode
            try store.save(draft, to: url)
            var restored = try store.load(from: url)
            XCTAssertEqual(restored.settings, draft.settings)
            XCTAssertEqual(restored.settings.lighting, mode)
            restored.settings.selectSolidLighting()
            XCTAssertEqual(restored.settings.lighting, .solid(.black))
        }

        for invalid in ["off", "'#bad'", "[1, 2, 3]"] {
            try Data("settings: {lighting: off, last_solid_color: \(invalid)}\npages: []\n".utf8).write(to: url)
            var restored = try store.load(from: url)
            XCTAssertEqual(restored.settings.lighting, .off)
            restored.settings.selectSolidLighting()
            XCTAssertEqual(restored.settings.lighting, .solid(DeckRGB(32, 32, 32)))
        }
    }

    func testLEDBrightnessConfig() throws {
        let store = ConfigurationStore()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        var layout = DeckConfiguration()
        for value in [nil, 0, 37, 100] as [Int?] {
            layout.settings.ledBrightness = value
            try store.save(layout, to: url)
            XCTAssertEqual(try store.load(from: url), layout)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).contains("led_brightness"), value != nil)
        }
        for invalid in ["-1", "101", "1.5", "wrong", "true"] {
            try Data("settings: {led_brightness: \(invalid), brightness: 61}\npages: []\n".utf8).write(to: url)
            let settings = try store.load(from: url).settings
            XCTAssertNil(settings.ledBrightness)
            XCTAssertEqual(settings.brightness, 61)
        }
    }

    func testLEDBrightness() {
        for percent: UInt8 in [0, 37, 100] {
            let header = Data([0, 67, 82, 84, 0, 0, 76, 66, 76, 73, 71, percent])
            XCTAssertEqual(StreamDockProtocol.ledBrightness(percent), header + Data(repeating: 0, count: 1013))
        }
        var settings = DeckSettings()
        for event in [LightingEvent.saved, .connected, .wake, .sleep] {
            for mode in [DeckLighting.unchanged, .off, .deviceDefault, .solid(.black)] {
                settings.lighting = mode
                settings.ledBrightness = nil
                let isManaged = event != .sleep && mode != .off && mode != .unchanged
                XCTAssertEqual(event.brightness(for: settings, asleep: false, diagnostic: false),
                               isManaged ? 100 : nil)
                for percent in [0, 45, 100, 101, -1] {
                    settings.ledBrightness = percent
                    XCTAssertNil(event.brightness(for: settings, asleep: true, diagnostic: false))
                    XCTAssertNil(event.brightness(for: settings, asleep: false, diagnostic: true))
                    XCTAssertEqual(event.brightness(for: settings, asleep: false, diagnostic: false),
                                   isManaged ? UInt8(exactly: (0...100).contains(percent) ? percent : 100) : nil)
                }
            }
        }
    }

    func testLightingPacket() {
        var expected = Data([0, 67, 82, 84, 0, 0, 83, 69, 84, 76, 66])
        expected.append(contentsOf: Array(repeating: [UInt8(1), 128, 255], count: 24).joined())
        expected.append(Data(repeating: 0, count: 942))
        XCTAssertEqual(StreamDockProtocol.lighting(DeckRGB(1, 128, 255)), expected)
        let reset = Data([0, 67, 82, 84, 0, 0] + Array("DELED".utf8))
        XCTAssertEqual(StreamDockProtocol.resetLighting(), reset + Data(repeating: 0, count: 1014))
    }

    func testLightingTransitions() {
        let color = DeckRGB(8, 16, 32)
        for event in [LightingEvent.connected, .saved, .wake, .sleep] {
            let asleep = event == .sleep
            XCTAssertNil(event.output(for: .unchanged, asleep: asleep, diagnostic: false))
            XCTAssertNil(event.output(for: .solid(color), asleep: asleep, diagnostic: true))
            XCTAssertNil(event.output(for: .deviceDefault, asleep: asleep, diagnostic: true))
            XCTAssertEqual(event.output(for: .off, asleep: asleep, diagnostic: false), .color(.black))
            XCTAssertEqual(event.output(for: .solid(color), asleep: asleep, diagnostic: false), .color(asleep ? .black : color))
            XCTAssertEqual(event.output(for: .deviceDefault, asleep: asleep, diagnostic: false), asleep ? .color(.black) : .reset)
        }
        XCTAssertNil(LightingEvent.saved.output(for: .solid(color), asleep: true, diagnostic: false))
        XCTAssertNil(LightingEvent.saved.output(for: .deviceDefault, asleep: true, diagnostic: false))
        XCTAssertEqual(LightingEvent.connected.output(for: .solid(color), asleep: true, diagnostic: false), .color(.black))
    }
}
