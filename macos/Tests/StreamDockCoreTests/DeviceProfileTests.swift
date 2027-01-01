import os
import AppKit
import IOKit.hid
import XCTest
import Yams
@testable import StreamDockCore

// Only keepAlive runs off the main actor and it touches no mutable state.
private final class RecordingDriver: DeckDriver, @unchecked Sendable {
    let profile: DeviceProfile
    var isConnected = false
    var connections = 0
    var output = [String]()
    var images = [Int: Data]()
    var removal: StreamDockHIDDevice.RemovalHandler?

    init(_ profile: DeviceProfile) { self.profile = profile }
    var button: StreamDockHIDDevice.ButtonHandler?
    func setButtonHandler(_ handler: StreamDockHIDDevice.ButtonHandler?) { button = handler }
    func setRemovalHandler(_ handler: StreamDockHIDDevice.RemovalHandler?) { removal = handler }
    func connect() { connections += 1; isConnected = true }
    func disconnect() { isConnected = false }
    func initialize(brightness: Int) { output.append("initialize") }
    func keepAlive() {}
    func wake() { output.append("wake") }
    func sleepDisplay() { output.append("sleep") }
    func setBrightness(_ value: Int) { output.append("display") }
    func clearAll() { output.append("clear") }
    func setImage(position: Int, jpeg: Data) { images[position] = jpeg }
    func setLighting(_ color: DeckRGB) { output.append("color") }
    func setLEDBrightness(_ percent: UInt8) { output.append("brightness") }
    func resetLighting() { output.append("reset") }
}

final class DeviceProfileTests: XCTestCase {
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
        runtime.start(configuration: layout, editor: true)
        XCTAssertEqual(driver.connections, 0)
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
