import os
import AppKit
import IOKit.hid
import XCTest
import Yams
@testable import StreamDockCore

// Only keepAlive runs off the main actor and it touches no mutable state.
private final class RecordingDriver: DeckDriver, @unchecked Sendable {
    let profile: DeviceProfile
    var onConnectionRead: (() -> Void)?
    var onImage: (() throws -> Void)?
    var lcdPercentages = [Int]()
    var rejectedLCDPercent: Int?
    private var connected = false
    var isConnected: Bool {
        get { onConnectionRead?(); return connected }
        set { connected = newValue }
    }
    var connections = 0
    var output = [String]()
    var ledPercentages = [UInt8]()
    var onLEDBrightness: (() -> Void)?
    var images = [Int: Data]()
    var removal: StreamDockHIDDevice.RemovalHandler?

    init(_ profile: DeviceProfile) { self.profile = profile }
    var button: StreamDockHIDDevice.ButtonHandler?
    func setButtonHandler(_ handler: StreamDockHIDDevice.ButtonHandler?) { button = handler }
    func setRemovalHandler(_ handler: StreamDockHIDDevice.RemovalHandler?) { removal = handler }
    func connect() { connections += 1; isConnected = true }
    func disconnect() { isConnected = false }
    func initialize(brightness: Int?) { output.append("initialize") }
    func keepAlive() {}
    func wake() { output.append("wake") }
    func sleepDisplay() { output.append("sleep") }
    func setBrightness(_ value: Int) throws {
        lcdPercentages.append(value)
        if value == rejectedLCDPercent { throw HIDDeviceError.writeFailed(kIOReturnError) }
        output.append("display")
    }
    func clearAll() { output.append("clear") }
    func setImage(position: Int, jpeg: Data) throws {
        try onImage?()
        images[position] = jpeg
    }
    func setLighting(_ color: DeckRGB) { output.append("color") }
    func setLEDBrightness(_ percent: UInt8) {
        output.append("brightness")
        ledPercentages.append(percent)
        onLEDBrightness?()
    }
    func resetLighting() { output.append("reset") }
}

final class DeviceProfileTests: XCTestCase {
    @MainActor
    func testChangingEditorPermissionsFencesQueuedPressesWithoutReconnecting() async throws {
        let driver = RecordingDriver(.m18)
        let id = UUID()
        var runs = 0
        var revokeAtLaunch: (() -> Void)?
        let runtime = DeckRuntimeController(driver: driver, launch: { command, allowed, finish in
            if command == .list { return finish(allowed() ? Data("Test (\(id))".utf8) : nil) }
            revokeAtLaunch?()
            if allowed() { runs += 1; finish(Data()) } else { finish(nil) }
        }, editorSession: { $0 != .strict })
        defer { runtime.stop() }
        var layout = DeckConfiguration(pages: [.init(name: "Home", keys: [.init(position: 0, trigger: .shortcut(id))]),
                                               .init(name: "Other")])
        layout.pages[0].keys[0].shortcutToken = UUID()
        runtime.startEditor(configuration: layout, policy: .localShortcutsOnly)
        runtime.editorCatalog.refresh()
        let press = try XCTUnwrap(driver.button)
        func tap(_ position: Int) { press(position, true); press(position, false) }
        tap(17)
        tap(0)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Home", "Shortcut permission must not grant locked navigation")
        XCTAssertEqual(runs, 1)
        tap(0)
        runtime.replaceEditorPolicy {
            tap(0) // a concurrent HID receipt while preferences are being written
            return .localBuiltIns
        }
        await Task.yield()
        XCTAssertEqual(runs, 1)
        XCTAssertNil(runtime.editorCatalog.entries)
        tap(17)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Other")
        runtime.switchPage("Home")
        runtime.replaceEditorPolicy { .localShortcuts }
        runtime.editorCatalog.refresh()
        revokeAtLaunch = { runtime.replaceEditorPolicy { .strict } }
        tap(0)
        await Task.yield()
        revokeAtLaunch = nil
        XCTAssertEqual(runs, 1, "Revoke after reservation still denies the final launch")
        XCTAssertEqual(driver.connections, 1)
        XCTAssertTrue(driver.isConnected)
    }

    @MainActor
    func testLiveLightingDoesNotRedrawAndDefersWhileAsleep() async throws {
        let driver = RecordingDriver(.m18)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in true })
        defer { runtime.stop() }
        var layout = DeckConfiguration()
        layout.settings.lighting = .solid(.black)
        layout.settings.ledBrightness = 10
        runtime.startEditor(configuration: layout)
        driver.output.removeAll()
        var settings = layout.settings
        settings.brightness = 99
        runtime.updateEditorLighting(settings)
        XCTAssertEqual(driver.output, ["display"])
        settings.ledBrightness = 30
        driver.output.removeAll()
        runtime.updateEditorLighting(settings)
        XCTAssertEqual(driver.output, ["color", "brightness"])
        runtime.sleepDeck()
        driver.output.removeAll()
        settings.brightness = 100
        settings.ledBrightness = 40
        driver.rejectedLCDPercent = 100
        runtime.updateEditorLighting(settings)
        XCTAssertTrue(driver.output.isEmpty)
        let press = try XCTUnwrap(driver.button)
        press(0, true)
        await Task.yield()
        XCTAssertTrue(driver.isConnected)
        XCTAssertEqual(driver.lcdPercentages.last, 100)
        XCTAssertEqual(driver.ledPercentages.last, 40)
        runtime.stop()
        layout.settings = settings
        runtime.startEditor(configuration: layout)
        XCTAssertTrue(driver.isConnected, "A rejected initial LCD percentage must not abort initialization")
    }

    @MainActor
    func testEditorSaveKeepsConnectionWhenOnlyLCDBrightnessWriteFails() {
        let driver = RecordingDriver(.m18)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in true })
        defer { runtime.stop() }
        var status = ""
        runtime.onStatusChange = { status = $0 }
        var configuration = DeckConfiguration()
        runtime.startEditor(configuration: configuration)
        configuration.settings.brightness = 99
        runtime.update(configuration: configuration)
        XCTAssertTrue(driver.isConnected)
        driver.rejectedLCDPercent = 100
        configuration.settings.brightness = 100
        runtime.update(configuration: configuration)
        XCTAssertTrue(driver.isConnected)
        XCTAssertTrue(status.contains("LCD brightness write failed"))
        XCTAssertEqual(driver.output.last, "clear", "Required redraw still runs after a rejected LCD write")
        configuration.settings.brightness = 99
        runtime.update(configuration: configuration)
        XCTAssertTrue(driver.isConnected)
        XCTAssertEqual(status, "Connected")
        XCTAssertEqual(Array(driver.lcdPercentages.suffix(3)), [99, 100, 99])
    }

    func testLCDBrightnessReportEncodes99And100AsBinaryPercent() {
        for (percent, byte): (Int, UInt8) in [(99, 0x63), (100, 0x64)] {
            let report = StreamDockProtocol.brightness(percent).dropFirst()
            XCTAssertEqual(Array(report.prefix(11)), [0x43, 0x52, 0x54, 0, 0, 0x4c, 0x49, 0x47, 0, 0, byte])
            XCTAssertEqual(report.count, StreamDockProtocol.packetSize)
        }
    }
    @MainActor
    func testM18ReappliesSavedBrightnessWithoutRewritingColor() async {
        let driver = RecordingDriver(.m18)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in true })
        defer { runtime.stop() }
        var layout = DeckConfiguration()
        layout.settings.lighting = .solid(.black)
        layout.settings.ledBrightness = 5
        let reapplied = expectation(description: "brightness-only settle write")
        driver.onLEDBrightness = {
            if driver.ledPercentages.count == 2 { reapplied.fulfill() }
        }
        defer { driver.onLEDBrightness = nil }
        runtime.startEditor(configuration: layout, policy: .localBuiltIns)
        XCTAssertEqual(driver.ledPercentages, [5])
        await fulfillment(of: [reapplied], timeout: 1)
        XCTAssertEqual(Array(driver.output.suffix(3)), ["color", "brightness", "brightness"])
        XCTAssertEqual(driver.ledPercentages, [5, 5])
    }

    @MainActor
    func testM18CancelsPendingStartupBrightnessOnSaveSleepAndDisconnect() async throws {
        for event in ["save", "sleep", "disconnect"] {
            let driver = RecordingDriver(.m18)
            let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in true })
            defer { runtime.stop() }
            var layout = DeckConfiguration()
            layout.settings.lighting = .solid(.black)
            layout.settings.ledBrightness = 5
            runtime.startEditor(configuration: layout, policy: .localBuiltIns)
            let pending = try XCTUnwrap(runtime.startupLEDBrightnessTask)
            switch event {
            case "save":
                layout.settings.ledBrightness = 9
                runtime.update(configuration: layout)
            case "sleep": runtime.sleepDeck()
            default: runtime.stop()
            }
            XCTAssertTrue(pending.isCancelled, event)
            await pending.value
            XCTAssertEqual(driver.ledPercentages, event == "save" ? [5, 9] : [5], event)
        }
    }

    @MainActor
    func testM18SendsSavedLEDBrightnessOnConnectionBeforeAnyEdit() throws {
        let saved = try YAMLDecoder().decode(DeckConfiguration.self, from: """
        settings: {brightness: 65, led_brightness: 5, lighting: '#102030'}
        pages: [{name: Home}]
        """)
        for ordinaryEditor in [false, true] {
            let driver = RecordingDriver(.m18)
            let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in true })
            defer { runtime.stop() }
            if ordinaryEditor {
                runtime.startEditor(configuration: saved, policy: .localBuiltIns)
            } else {
                runtime.start(configuration: saved, localTrial: true)
            }
            XCTAssertTrue(driver.isConnected)
            XCTAssertEqual(Array(driver.output.suffix(2)), ["color", "brightness"])
            XCTAssertEqual(driver.ledPercentages, [5])

            var edited = saved
            edited.settings.ledBrightness = 9
            runtime.update(configuration: edited)
            XCTAssertEqual(Array(driver.output.suffix(2)), ["color", "brightness"])
            XCTAssertEqual(driver.ledPercentages, [5, 9])
        }
    }

    @MainActor
    func testEditorRejectsPressDuringPageRender() async throws {
        try await verifyShortcutBoundary(duringRender: true)
    }

    @MainActor
    func testEditorRechecksConsoleAfterFinalConnectionRead() async throws {
        try await verifyShortcutBoundary(duringRender: false)
    }

    @MainActor
    private func verifyShortcutBoundary(duringRender: Bool) async throws {
        let driver = RecordingDriver(.m18)
        let console = OSAllocatedUnfairLock(initialState: true)
        let id = UUID()
        var runs = 0
        var checked = false
        let runtime = DeckRuntimeController(driver: driver, launch: { command, allowed, done in
            if command == .list {
                return done(allowed() ? Data("Local (\(id))".utf8) : nil)
            }
            if !duringRender {
                driver.onConnectionRead = {
                    checked = true
                    console.withLock { $0 = false }
                }
            }
            if allowed() { runs += 1 }
            driver.onConnectionRead = nil
            done(nil)
        }, editorSession: { _ in console.withLock { $0 } })
        defer { runtime.stop() }
        var records = ShortcutBindings.Records()
        let bindings = ShortcutBindings(read: { records }, write: { records = $0 })
        let draft = DeckConfiguration(pages: [.init(name: "Before"), .init(name: "After", keys: [
            .init(position: 0, trigger: .shortcut(id))
        ])])
        let saved = bindings.save(draft) { _ in }
        runtime.startEditor(configuration: bindings.restore(saved), policy: .localShortcuts)
        runtime.editorCatalog.refresh()
        let button = try XCTUnwrap(driver.button)
        let tap = { button(0, true); button(0, false) }
        if duringRender {
            driver.onImage = {
                checked = true
                tap()
            }
        }
        XCTAssertTrue(runtime.switchPage("After"))
        driver.onImage = nil
        if !duringRender { tap() }
        await Task.yield()
        XCTAssertTrue(checked)
        XCTAssertEqual(runs, 0)
        if duringRender {
            tap()
            await Task.yield()
            XCTAssertEqual(runs, 1)

            driver.onImage = { throw CocoaError(.fileWriteUnknown) }
            XCTAssertThrowsError(try runtime.renderActivePage())
            driver.onImage = nil
            tap()
            await Task.yield()
            XCTAssertEqual(runs, 1)
            try runtime.renderActivePage()
            tap()
            await Task.yield()
            XCTAssertEqual(runs, 2)
        } else {
            XCTAssertFalse(driver.isConnected)
        }
    }

    @MainActor
    func testEditorShortcutRequiresFreshPhysicalConsentAndCatalog() async throws {
        let driver = RecordingDriver(.m18)
        let console = OSAllocatedUnfairLock(initialState: true)
        let id = UUID()
        var calls = [ShortcutCommand]()
        var finish: ShortcutLibrary.Completion?
        let denyAtSpawn = OSAllocatedUnfairLock(initialState: false)
        let runtime = DeckRuntimeController(driver: driver, launch: { command, allowed, done in
            if denyAtSpawn.withLock({ $0 }) { console.withLock { $0 = false } }
            guard allowed() else { return done(nil) }
            calls.append(command)
            finish = done
        }, editorSession: { _ in console.withLock { $0 } })
        defer { runtime.stop() }
        runtime.onExecutableAction = { _ in XCTFail("Unexpected executable action") }
        let draft = DeckConfiguration(pages: [.init(keys: [.init(position: 0, trigger: .shortcut(id))])])
        var records = ShortcutBindings.Records()
        let bindings = ShortcutBindings(read: { records }, write: { records = $0 })
        let saved = bindings.save(draft) { _ in }
        let layout = bindings.restore(saved)
        func tap() throws {
            let press = try XCTUnwrap(driver.button)
            press(0, true)
            press(0, false)
        }
        runtime.startEditor(configuration: layout, policy: .localShortcuts)
        try tap()
        await Task.yield()
        XCTAssertTrue(calls.isEmpty)
        runtime.editorCatalog.refresh()
        try tap()
        finish?(Data("Local (\(id))".utf8))
        await Task.yield()
        runtime.editorCatalog.press(id) { XCTAssertFalse($0) }
        for policy in [EditorPolicy.strict, .localBuiltIns] {
            runtime.startEditor(configuration: layout, policy: policy)
            try tap()
            await Task.yield()
        }
        runtime.startEditor(configuration: layout, policy: .localShortcuts)
        try tap()
        runtime.update(configuration: layout)
        await Task.yield()
        try tap()
        try XCTUnwrap(driver.removal)()
        await Task.yield()
        XCTAssertFalse(driver.isConnected)
        XCTAssertEqual(calls, [.list])

        runtime.startEditor(configuration: layout, policy: .localShortcuts)
        try tap()
        await Task.yield()
        XCTAssertEqual(calls, [.list, .run(id)])
        try tap()
        runtime.editorCatalog.refresh()
        finish?(Data())
        await Task.yield()
        let stale = try XCTUnwrap(driver.button)
        runtime.stop()
        runtime.startEditor(configuration: layout, policy: .localShortcuts)
        stale(0, true)
        await Task.yield()
        XCTAssertEqual(calls, [.list, .run(id)])

        console.withLock { $0 = false }
        try tap()
        console.withLock { $0 = true }
        await Task.yield()
        XCTAssertFalse(driver.isConnected)

        runtime.startEditor(configuration: layout, policy: .localShortcuts)
        try tap()
        var changed = layout
        changed.settings.deviceModel = "unknown"
        runtime.update(configuration: changed)
        await Task.yield()
        XCTAssertFalse(driver.isConnected)
        XCTAssertEqual(calls, [.list, .run(id)])

        runtime.startEditor(configuration: layout, policy: .localShortcuts)
        denyAtSpawn.withLock { $0 = true }
        try tap()
        await Task.yield()
        XCTAssertFalse(driver.isConnected)
        runtime.editorCatalog.refresh()
        XCTAssertTrue(runtime.editorCatalog.failed)
        XCTAssertEqual(calls, [.list, .run(id)])
    }

    @MainActor
    func testStrictAttachmentSeparatesConsoleFromPhysicalPressAuthority() async throws {
        let driver = RecordingDriver(.m18)
        let lock = OSAllocatedUnfairLock(initialState: Bool?.none)
        let console = OSAllocatedUnfairLock(initialState: true)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { policy in
            var fields: [String: Any] = [kCGSessionOnConsoleKey as String: console.withLock { $0 },
                                         kCGSessionLoginDoneKey as String: true]
            fields["CGSSessionScreenIsLocked"] = lock.withLock { $0 }
            return policy.allows(fields)
        })
        defer { runtime.stop() }
        var status = ""
        runtime.onStatusChange = { status = $0 }
        let layout = DeckConfiguration(pages: [.init(name: "Home"), .init(name: "Other")])
        runtime.startEditor(configuration: layout)
        XCTAssertTrue(driver.isConnected)
        XCTAssertTrue(status.contains("presses paused: unlock not confirmed"))
        let press = try XCTUnwrap(driver.button)
        // Only the local Console condition is known when this press arrives.
        press(17, true)
        press(17, false)
        lock.withLock { $0 = false }
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Home", "A denied receipt cannot become a press after unlock")
        // The queued press sees stale unlock evidence by the time it dispatches.
        press(17, true)
        press(17, false)
        lock.withLock { $0 = true }
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Home")
        XCTAssertTrue(driver.isConnected)
        lock.withLock { $0 = false }
        press(17, true)
        press(17, false)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Other")
        console.withLock { $0 = false }
        press(17, true)
        await Task.yield()
        XCTAssertFalse(driver.isConnected)
        runtime.startEditor(configuration: layout)
        XCTAssertEqual(driver.connections, 1, "No reattachment without confirmed console/login")
    }

    @MainActor
    func testEditorLocalBuiltIns() async throws {
        let driver = RecordingDriver(.m18)
        let console = OSAllocatedUnfairLock(initialState: true)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { policy in
            policy.allows([kCGSessionOnConsoleKey as String: console.withLock { $0 },
                           kCGSessionLoginDoneKey as String: true])
        })
        defer { runtime.stop() }
        var layout = DeckConfiguration(pages: [
            .init(name: "Home", keys: [.init(position: 0, trigger: .shellCommand(.init(source: "echo forbidden"))),
                                       .init(position: 1, trigger: .shortcut(UUID())),
                                       .init(position: 2, trigger: .sleepDeck)]),
            .init(name: "Other")
        ])
        for key in layout.pages[0].keys.prefix(2) {
            XCTAssertFalse(EditorPolicy.localBuiltIns.permitsPhysicalKey(key))
        }
        runtime.onExecutableAction = { _ in XCTFail("Command dispatched") }
        runtime.startEditor(configuration: layout, policy: .localBuiltIns)
        let press = try XCTUnwrap(driver.button)
        for position in [0, 1, 2, 17] {
            press(position, true)
            press(position, false)
            await Task.yield()
        }
        XCTAssertTrue(driver.output.contains("sleep"))
        XCTAssertTrue(driver.output.contains("wake"))
        XCTAssertEqual(runtime.activePageName, "Home")
        press(17, true)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Other")
        for loseAtReceipt in [true, false] {
            runtime.startEditor(configuration: layout, policy: .localBuiltIns)
            let stale = try XCTUnwrap(driver.button)
            console.withLock { $0 = !loseAtReceipt }
            stale(17, true)
            console.withLock { $0 = loseAtReceipt }
            await Task.yield()
            XCTAssertFalse(driver.isConnected)
            console.withLock { $0 = true }
            runtime.startEditor(configuration: layout, policy: .localBuiltIns)
            stale(17, true)
            await Task.yield()
            XCTAssertEqual(runtime.activePageName, "Home")
        }
        let queued = try XCTUnwrap(driver.button)
        queued(17, true)
        try XCTUnwrap(driver.removal)()
        await Task.yield()
        XCTAssertFalse(driver.isConnected)
        XCTAssertEqual(runtime.activePageName, "Home")
        runtime.startEditor(configuration: layout, policy: .localBuiltIns)
        let stopped = try XCTUnwrap(driver.button)
        runtime.stop()
        runtime.startEditor(configuration: layout, policy: .localBuiltIns)
        stopped(17, true)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Home")
        layout.settings.deviceModel = "unknown"
        runtime.update(configuration: layout)
        XCTAssertFalse(driver.isConnected)
    }

    @MainActor
    func testEditorUsesAppliedLayoutAndRevokesAccess() async throws {
        let driver = RecordingDriver(.m18)
        let state = OSAllocatedUnfairLock(initialState: DeckSession.unknown)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in state.withLock { $0 == .unlocked } })
        defer { runtime.stop() }
        var draft = DeckConfiguration(pages: [
            .init(name: "Home", keys: [.init(position: 17, trigger: .blank(.shellCommand))]),
            .init(name: "Other")
        ])
        runtime.onExecutableAction = { _ in XCTFail("Editor dispatched a command") }
        runtime.start(configuration: draft, editor: true)
        XCTAssertEqual(driver.connections, 0)
        state.withLock { $0 = .unlocked }
        runtime.start(configuration: draft, editor: true)
        let press = try XCTUnwrap(driver.button)
        draft.pages[0].keys[0].trigger = .switchPage("next")
        press(17, true)
        press(17, false)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Home")
        runtime.update(configuration: draft)
        press(17, true)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Other")
        state.withLock { $0 = .locked }
        runtime.update(configuration: draft)
        XCTAssertFalse(driver.isConnected)
        XCTAssertNil(driver.button)
    }

    @MainActor
    func testEditorRevokesOnObservedAccessLossEvenIfUnlockedBeforeDispatch() async throws {
        let driver = RecordingDriver(.m18)
        let state = OSAllocatedUnfairLock(initialState: DeckSession.unlocked)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in state.withLock { $0 == .unlocked } })
        defer { runtime.stop() }
        let layout = DeckConfiguration(pages: [.init(name: "Home"), .init(name: "Other")])

        for denied: DeckSession in [.locked, .unknown] {
            let revoked = expectation(description: "Editor consent revoked")
            runtime.onEditorAccessLost = { revoked.fulfill() }
            runtime.start(configuration: layout, editor: true)
            let press = try XCTUnwrap(driver.button)
            state.withLock { $0 = denied }
            press(17, true)
            state.withLock { $0 = .unlocked }
            await fulfillment(of: [revoked], timeout: 1)
            XCTAssertFalse(driver.isConnected)
            XCTAssertNil(driver.button)
            XCTAssertNil(driver.removal)
            XCTAssertEqual(runtime.activePageName, "Home")
        }
        XCTAssertEqual(driver.connections, 2)
    }

    @MainActor
    func testEditorRemovalInvalidatesPressesEvenAfterExplicitReconnect() async throws {
        let driver = RecordingDriver(.m18)
        let runtime = DeckRuntimeController(driver: driver, editorSession: { _ in true })
        defer { runtime.stop() }
        let layout = DeckConfiguration(pages: [.init(name: "Home"), .init(name: "Other")])
        let revoked = expectation(description: "Editor consent revoked after removal")
        runtime.onEditorAccessLost = { revoked.fulfill() }
        runtime.start(configuration: layout, editor: true)
        let oldPress = try XCTUnwrap(driver.button)
        let oldRemoval = try XCTUnwrap(driver.removal)
        oldRemoval()
        await fulfillment(of: [revoked], timeout: 1)
        XCTAssertFalse(driver.isConnected)
        XCTAssertNil(driver.button)
        XCTAssertEqual(driver.connections, 1)
        runtime.start(configuration: layout, editor: true)
        oldPress(17, true)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Home")
        XCTAssertEqual(driver.connections, 2)
        let currentPress = try XCTUnwrap(driver.button)
        currentPress(17, true)
        await Task.yield()
        XCTAssertEqual(runtime.activePageName, "Other")
    }

    func testOnlyOneExactVendorCollectionIsAccepted() {
        let usb = DeviceProfile.m18.usb
        let fields = [kIOHIDVendorIDKey as String: 0x5548,
                      kIOHIDProductIDKey as String: 0x1000,
                      kIOHIDPrimaryUsagePageKey as String: 0xFFA0]
        for count in 0...2 {
            XCTAssertEqual(usb.accepts(collectionCount: count) { fields[$0] }, count == 1)
        }
        for key in fields.keys {
            XCTAssertFalse(usb.accepts(collectionCount: 1) { $0 == key ? nil : fields[$0] })
            XCTAssertFalse(usb.accepts(collectionCount: 1) { $0 == key ? 1 : fields[$0] })
        }
        XCTAssertTrue(WebDeckState(activePage: "", pages: [], profile: nil).positions.isEmpty)
        XCTAssertEqual(WebDeckState(activePage: "", pages: []).positions, Array(0..<15))
    }

    func testLegacyPositionsAndSelectionRoundTrip() throws {
        var layout = try YAMLDecoder().decode(DeckConfiguration.self, from: """
        settings: {brightness: 37, lighting: '#102030'}
        pages:
          - name: Home
            keys: [\( (0..<18).map { "{position: \($0)}" }.joined(separator: ", ") )]
        """)
        XCTAssertEqual(layout.settings.profile?.id, DeviceProfile.m18.id)
        XCTAssertEqual(layout.pages[0].keys.map(\.position), Array(0..<18))
        for id in ["foreign", "", DeviceProfile.m18.id] {
            layout.settings.deviceModel = id
            let saved = try YAMLEncoder().encode(layout)
            let restored = try YAMLDecoder().decode(DeckConfiguration.self, from: saved)
            XCTAssertEqual(restored.settings.deviceModel, id)
            XCTAssertEqual(restored.settings.profile != nil, id == DeviceProfile.m18.id)
            XCTAssertEqual(restored.pages[0].keys.map(\.position), Array(0..<18))
            XCTAssertEqual(restored.settings.lighting, .solid(DeckRGB(16, 32, 48)))
            XCTAssertEqual(restored.settings.brightness, 37)
        }
    }

    @MainActor
    func testUnknownNeverConnectsAndOldRemovalCannotDisconnectNewSession() async throws {
        let driver = RecordingDriver(.m18)
        let runtime = DeckRuntimeController(driver: driver)
        defer { runtime.stop() }
        var layout = DeckConfiguration()
        layout.settings.clearOnExit = true
        layout.settings.deviceModel = "foreign"
        runtime.start(configuration: layout)
        runtime.update(configuration: layout)
        try runtime.renderActivePage()
        XCTAssertEqual(driver.connections, 0)
        XCTAssertTrue(driver.output.isEmpty)
        layout.settings.deviceModel = DeviceProfile.m18.id
        runtime.update(configuration: layout)
        let stale = try XCTUnwrap(driver.removal)
        XCTAssertTrue(driver.isConnected)
        driver.output.removeAll()
        layout.settings.deviceModel = "foreign"
        runtime.update(configuration: layout)
        XCTAssertFalse(driver.isConnected)
        XCTAssertTrue(driver.output.isEmpty)
        layout.settings.deviceModel = DeviceProfile.m18.id
        runtime.update(configuration: layout)
        stale()
        await Task.yield()
        XCTAssertEqual(driver.connections, 2)
        XCTAssertTrue(driver.isConnected)
    }

    @MainActor
    func testLCDOnly() async throws {
        let lcd = DeviceProfile(id: "fixture", name: "Fixture", usb: DeviceProfile.m18.usb,
                                columns: 1, keyPixelSize: 80, displayKeys: [.init(reportID: 42, slot: 9)],
                                controls: [], rgbCount: 0, supportsReset: false, supportsLEDBrightness: false)
        XCTAssertEqual(DeviceProfile.supported.map(\.id), [DeviceProfile.m18.id])
        XCTAssertNil(lcd.fallback(at: 15, binding: nil))
        var report = Data([65, 67, 75, 0, 0, 0, 0, 0, 0, 42, 1])
        XCTAssertEqual(StreamDockProtocol.parseButtonReport(report, profile: lcd)?.position, 0)
        for id: UInt8 in [1, 0x25, 0x30, 0x31] {
            report[9] = id
            XCTAssertNil(StreamDockProtocol.parseButtonReport(report, profile: lcd))
        }
        let driver = RecordingDriver(lcd)
        let m18 = RecordingDriver(.m18)
        let runtime = DeckRuntimeController(driver: m18) { id in
            switch id {
            case lcd.id: driver
            case m18.profile.id: m18
            default: nil
            }
        }
        defer { runtime.stop() }
        var layout = DeckConfiguration()
        layout.pages[0].keys = [0, 1, 15].map { KeyConfiguration(position: $0) }
        layout.settings.lighting = .solid(.black)
        runtime.start(configuration: layout)
        XCTAssertTrue(m18.isConnected)
        layout.settings.deviceModel = lcd.id
        runtime.update(configuration: layout)
        XCTAssertFalse(m18.isConnected)
        XCTAssertTrue(driver.isConnected)
        layout.settings.lighting = .deviceDefault
        runtime.update(configuration: layout)
        runtime.sleepDeck()
        XCTAssertEqual(driver.output, ["initialize", "clear", "display", "clear", "sleep"])
        XCTAssertEqual(Array(driver.images.keys), [0])
        let image = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(driver.images[0])))
        XCTAssertEqual(image.pixelsWide, 80)
        XCTAssertEqual(image.pixelsHigh, 80)
        let web = WebDeckState(activePage: "", pages: [], profile: lcd)
        XCTAssertEqual(web.positions, [0])
        XCTAssertEqual(web.columns, 1)
    }

    func testM18ImageHeaderAndRefresh() {
        func padded(_ bytes: [UInt8]) -> Data {
            Data(bytes + Array(repeating: 0, count: 1025 - bytes.count))
        }
        let prefix: [UInt8] = [0, 67, 82, 84, 0, 0]
        XCTAssertEqual(StreamDockProtocol.beginImage(slot: DeviceProfile.m18.displayKeys[0].slot, byteCount: 0x1234),
                       padded(prefix + [66, 65, 84, 0, 0, 0x12, 0x34, 11]))
        XCTAssertEqual(StreamDockProtocol.refresh(), padded(prefix + [83, 84, 80]))
    }
}
