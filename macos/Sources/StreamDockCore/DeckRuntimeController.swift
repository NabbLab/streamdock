import AppKit
import Foundation
import os

enum LightingEvent {
    case connected, saved, sleep, wake

    func brightness(for settings: DeckSettings, asleep: Bool, diagnostic: Bool) -> UInt8? {
        guard self != .sleep, !asleep, !diagnostic,
              settings.lighting != .unchanged, settings.lighting != .off else { return nil }
        return UInt8(settings.effectiveLEDBrightness)
    }

    func output(for setting: DeckLighting, asleep: Bool, diagnostic: Bool) -> LightingOutput? {
        guard !diagnostic, setting != .unchanged else { return nil }
        if asleep { return self == .saved ? nil : .color(.black) }
        switch setting {
        case .unchanged: return nil
        case .deviceDefault: return .reset
        case .off: return .color(.black)
        case let .solid(color): return .color(color)
        }
    }
}

enum LightingOutput: Equatable {
    case reset, color(DeckRGB)
}

struct ButtonPressFilter {
    private var downPositions: Set<Int> = []

    mutating func accepts(position: Int, isDown: Bool) -> Bool {
        if isDown { return downPositions.insert(position).inserted }
        downPositions.remove(position)
        return false
    }

    mutating func reset() { downPositions.removeAll() }
}

struct HeartbeatPolicy {
    /// The firmware expects CONNECT at least every few seconds. Keep hand-edited
    /// values in a safe range instead of allowing a configuration typo to put
    /// the deck back into kiosk mode.
    static func normalizedInterval(_ interval: TimeInterval) -> TimeInterval {
        min(2, max(0.5, interval.isFinite ? interval : 1))
    }

    /// If the process was suspended long enough to approach the firmware's
    /// timeout, CONNECT alone is not sufficient: restore software mode and all
    /// key images instead.
    static func recoveryThreshold(for interval: TimeInterval) -> TimeInterval {
        min(3, max(2, normalizedInterval(interval) * 1.5))
    }

    static func requiresRecovery(elapsed: TimeInterval, interval: TimeInterval) -> Bool {
        elapsed >= recoveryThreshold(for: interval)
    }
}

private enum HeartbeatFailure: Sendable {
    case missedDeadline(TimeInterval)
    case writeFailed(String)
}

/// Sends firmware keepalives independently of AppKit's run-loop modes. The HID
/// transport serializes this with image uploads, so CONNECT can never split a
/// BAT/raw/STP transaction.
private final class DeviceHeartbeat: @unchecked Sendable {
    private let device: any DeckDriver
    private let queue = DispatchQueue(label: "com.streamdock.heartbeat", qos: .userInitiated)
    private let onSuccess: @MainActor @Sendable () -> Void
    private let onFailure: @MainActor @Sendable (HeartbeatFailure) -> Void
    private var timer: DispatchSourceTimer?
    private var interval: TimeInterval
    private var lastTickNanoseconds: UInt64 = 0
    private var paused = true
    private var awaitingRecovery = false
    private var activity: NSObjectProtocol?

    init(
        device: any DeckDriver,
        interval: TimeInterval,
        onSuccess: @escaping @MainActor @Sendable () -> Void,
        onFailure: @escaping @MainActor @Sendable (HeartbeatFailure) -> Void
    ) {
        self.device = device
        self.interval = HeartbeatPolicy.normalizedInterval(interval)
        self.onSuccess = onSuccess
        self.onFailure = onFailure
    }

    func start() {
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Maintain the Stream Dock hardware connection"
        )
        queue.sync {
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            timer = source
            schedule(source)
            source.setEventHandler { [weak self] in self?.fire() }
            source.resume()
        }
    }

    func updateInterval(_ value: TimeInterval) {
        queue.async { [weak self] in
            guard let self else { return }
            interval = HeartbeatPolicy.normalizedInterval(value)
            if let timer { schedule(timer) }
        }
    }

    func connected() {
        queue.async { [weak self] in
            self?.paused = false
            self?.awaitingRecovery = false
            self?.lastTickNanoseconds = DispatchTime.now().uptimeNanoseconds
        }
    }

    func pause() {
        queue.async { [weak self] in
            self?.paused = true
            self?.awaitingRecovery = true
        }
    }

    func stop() {
        queue.sync {
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            paused = true
            awaitingRecovery = true
        }
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func schedule(_ timer: DispatchSourceTimer) {
        let milliseconds = max(1, Int((interval * 1_000).rounded()))
        timer.schedule(
            deadline: .now() + .milliseconds(milliseconds),
            repeating: .milliseconds(milliseconds),
            leeway: .milliseconds(50)
        )
    }

    private func fire() {
        guard !paused, !awaitingRecovery else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = lastTickNanoseconds == 0
            ? interval
            : TimeInterval(now - lastTickNanoseconds) / 1_000_000_000

        if HeartbeatPolicy.requiresRecovery(elapsed: elapsed, interval: interval) {
            awaitingRecovery = true
            Task { @MainActor [onFailure] in onFailure(.missedDeadline(elapsed)) }
            return
        }
        do {
            try device.keepAlive()
            // Measure from the actual completed write. A key-image upload can
            // legitimately hold the transport lock while still generating HID
            // traffic that keeps the firmware alive.
            lastTickNanoseconds = DispatchTime.now().uptimeNanoseconds
            Task { @MainActor [onSuccess] in onSuccess() }
        } catch {
            awaitingRecovery = true
            let message = error.localizedDescription
            Task { @MainActor [onFailure] in onFailure(.writeFailed(message)) }
        }
    }
}

@MainActor
final class PressFlashes {
    private var pending: [Int: Task<Void, Never>] = [:]

    func contains(_ position: Int) -> Bool { pending[position] != nil }

    @discardableResult
    func begin(at position: Int, duration: Duration = .milliseconds(200),
               restore: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        pending[position]?.cancel()
        let task = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            // Cancellation and restoration run on the same actor, without a suspension between them.
            guard let self, !Task.isCancelled else { return }
            self.pending[position] = nil
            restore()
        }
        pending[position] = task
        return task
    }

    func cancelAll() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
    }
}

@MainActor
public final class DeckRuntimeController {
    public var onStatusChange: ((String) -> Void)?
    public var onExecutableAction: ((KeyConfiguration) -> Void)?

    private var device: any DeckDriver
    private let makeDriver: ((String) -> (any DeckDriver)?)?
    private var configuration = DeckConfiguration()
    private var activePageIndex = 0
    private var heartbeat: DeviceHeartbeat?
    private var reconnectTask: Task<Void, Never>?
    private(set) var startupLEDBrightnessTask: Task<Void, Never>?
    private var powerObservers: [NSObjectProtocol] = []
    private var asleep = false
    private var restoreSleepAfterReconnect = false
    private var lastActivity = Date()
    private let audio = DeckAudio()
    private var displayedMute: Bool?
    private let flashes = PressFlashes()
    private var activeKeyIDs: Set<UUID> = []
    private var pressFilter = ButtonPressFilter()
    private var hardwareDiagnostic = false
    private let logger = Logger(subsystem: "com.stevemurr.StreamDock", category: "Runtime")

    // Sampled on the HID callback thread. Nil until a complete editor display is ready.
    private let displayGeneration = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private let permissionGeneration = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private var session: UUID?
    private var profile: DeviceProfile { device.profile }

    public convenience init() {
        self.init(driver: StreamDockHIDDevice(), makeDriver: { id in
            DeviceProfile.supported.first { $0.id == id }.map { StreamDockHIDDevice(profile: $0) }
        }, launch: Self.launchEditorCommand)
    }

    public convenience init(device: StreamDockHIDDevice) {
        self.init(driver: device, launch: Self.launchEditorCommand)
    }

    public private(set) lazy var editorCatalog = ShortcutLibrary.editorCatalog(console: { [weak self] in
        guard let self else { return false }
        guard self.editorSession(.localShortcuts) else {
            if self.editor { self.endEditorConnection(status: "Offline · local login not confirmed") }
            return false
        }
        return true
    }, launch: launch)
    private static let launchEditorCommand: ShortcutLibrary.EditorLaunch = { command, allowed, finish in
        command.launchIfAllowed(allowed, completion: finish)
    }
    private let launch: ShortcutLibrary.EditorLaunch
    private let editorSession: @Sendable (EditorPolicy) -> Bool

    init(driver device: any DeckDriver,
         makeDriver: ((String) -> (any DeckDriver)?)? = nil,
         launch: @escaping ShortcutLibrary.EditorLaunch = { _, _, finish in finish(nil) },
         editorSession: @escaping @Sendable (EditorPolicy) -> Bool = { $0.currentAccess() }) {
        self.launch = launch
        self.editorSession = editorSession
        self.device = device
        self.makeDriver = makeDriver
    }

    private var localTrial = false
    private var editorPolicy: EditorPolicy?
    private var lastModeWasEditor = false
    private var editor: Bool { editorPolicy != nil }
    public var onEditorAccessLost: (() -> Void)?
    private var sessionCheck: Task<Void, Never>?
    private var strictPressesEnabled: Bool?
    private var editorLCDBrightnessWriteFailed = false
    private var editorPerimeterWriteFailed = false

    private func checkAccess() -> Bool {
        // Console/login qualifies attachment, but never authorizes a strict press.
        guard editor, !editorSession(.localBuiltIns) else { return true }
        endEditorConnection(status: "Offline · local login not confirmed")
        return false
    }

    private func publishConnectedStatus() {
        let allowed = editorPolicy.map { $0.lockedBuiltIns || editorSession(.strict) }
        strictPressesEnabled = allowed
        let label = asleep ? (allowed == false ? "Deck asleep" : "Deck asleep · press any key to wake") : "Connected"
        let gate = allowed == false ? (editorPolicy?.lockedShortcuts == true ? " · built-ins paused: unlock not confirmed" : " · presses paused: unlock not confirmed") : ""
        let brightness = editorLCDBrightnessWriteFailed ? " · LCD brightness write failed" : ""
        let perimeter = editorPerimeterWriteFailed ? " · perimeter lighting write failed" : ""
        onStatusChange?(label + gate + brightness + perimeter)
    }

    private func endEditorConnection(status: String) {
        endSession()
        onEditorAccessLost?()
        onStatusChange?(status)
    }


    public func start(configuration: DeckConfiguration, hardwareDiagnostic: Bool = false,
                      localTrial: Bool = false, editor: Bool = false) {
        if editor {
            startEditor(configuration: configuration)
        } else {
            begin(configuration: configuration, hardwareDiagnostic: hardwareDiagnostic,
                  localTrial: localTrial, editorPolicy: nil)
        }
    }

    public func startEditor(configuration: DeckConfiguration, policy: EditorPolicy = .strict) {
        begin(configuration: configuration, hardwareDiagnostic: false, localTrial: false, editorPolicy: policy)
    }

    /// Invalidate pending receipts before invoking the preference writer. Never
    /// reconnect or reset held-button tracking to apply a permission change.
    public func replaceEditorPolicy(_ update: () -> EditorPolicy) {
        guard let previous = editorPolicy, session != nil else { _ = update(); return }
        permissionGeneration.withLock { $0 = nil }
        let next = update()
        if previous.lockedShortcuts && !next.lockedShortcuts { editorCatalog.invalidateEditorEntries() }
        guard checkAccess() else { return }
        editorPolicy = next
        permissionGeneration.withLock { $0 = UUID() }
        publishConnectedStatus()
    }

    private func begin(configuration: DeckConfiguration, hardwareDiagnostic: Bool,
                       localTrial: Bool, editorPolicy: EditorPolicy?) {
        endSession()
        self.editorPolicy = editorPolicy
        lastModeWasEditor = editorPolicy != nil
        let editor = editorPolicy != nil
        guard checkAccess() else { return }
        if editor { activePageIndex = 0 }
        self.localTrial = localTrial
        self.configuration = configuration
        self.hardwareDiagnostic = hardwareDiagnostic
        let id = configuration.settings.deviceModel
        let selected = makeDriver == nil ? device : makeDriver?(id)
        guard let selected, selected.profile.id == id else {
            if editor { endEditorConnection(status: "Offline · unsupported model"); return }
            onStatusChange?("Unsupported device model · choose a supported model and save")
            return
        }
        device = selected
        let token = UUID()
        session = token
        if editor {
            permissionGeneration.withLock { $0 = UUID() }
            sessionCheck = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self, self.session == token, self.checkAccess() else { return }
                    if self.editorPolicy?.lockedBuiltIns == false, self.strictPressesEnabled != self.editorSession(.strict) {
                        self.publishConnectedStatus()
                    }
                }
            }
        }
        // Invalidate queued presses immediately, even before MainActor processes removal.
        let revoked = OSAllocatedUnfairLock(initialState: false)
        let revision = editorCatalog.revision
        device.setButtonHandler { [weak self, editorSession, displayGeneration, permissionGeneration] position, isDown in
            let permission = permissionGeneration.withLock { $0 }
            let display = displayGeneration.withLock { $0 }
            let receipt = revision.withLock { $0 }
            if hardwareDiagnostic, position == 0 {
                Self.diagnosticEvent(isDown ? "hid_down" : "hid_up")
            }
            let received: DeckSession = hardwareDiagnostic || !isDown || editor
                ? .unknown : .current(localTrial: localTrial)
            if editor, !editorSession(.localBuiltIns) {
                revoked.withLock { $0 = true }
            }
            let strictAllowedAtReceipt = editor && isDown && editorSession(.strict)
            Task { @MainActor in
                guard let self, self.session == token else { return }
                if editor, revoked.withLock({ $0 }) {
                    self.endEditorConnection(status: "Offline · connection access lost")
                    return
                }
                if editor {
                    guard self.checkAccess() else { return }
                    guard self.device.isConnected else { self.deviceWasRemoved(); return }
                }
                // Track releases and held buttons even when the display changed.
                guard self.pressFilter.accepts(position: position, isDown: isDown) else { return }
                if editor {
                    guard let display, displayGeneration.withLock({ $0 == display }),
                          isDown, let permission, permissionGeneration.withLock({ $0 == permission }),
                          self.checkAccess(), !revoked.withLock({ $0 }), let policy = self.editorPolicy else { return }
                    let key = self.asleep ? nil : self.activePage?.keys.first { $0.position == position }
                    guard policy.permitsPhysicalKey(key) else { return }
                    if key?.trigger.kind != .shortcut && !policy.lockedBuiltIns {
                        guard strictAllowedAtReceipt, editorSession(.strict) else { return }
                    }
                }
                self.handle(position: position, isDown: isDown, received: received) { id in
                    guard self.editorPolicy?.lockedShortcuts == true, let display, let permission else { return }
                    self.runEditorShortcut(id, token: token, receipt: receipt, display: display,
                                           permission: permission, revoked: revoked)
                }
            }
        }
        device.setRemovalHandler { [weak self] in
            if editor { revoked.withLock { $0 = true } }
            Task { @MainActor in
                guard let self, self.session == token else { return }
                self.deviceWasRemoved()
            }
        }
        installPowerObservers(token: token)
        let heartbeat = DeviceHeartbeat(
            device: device,
            interval: configuration.settings.keepaliveSeconds,
            onSuccess: { [weak self] in if self?.session == token { self?.autoSleepIfIdle() } },
            onFailure: { [weak self] failure in if self?.session == token { self?.heartbeatFailed(failure) } }
        )
        self.heartbeat = heartbeat
        heartbeat.start()
        connectIfNeeded()
    }

    public func stop() {
        if session != nil, configuration.settings.clearOnExit, editorPolicy.map(editorSession) ?? true {
            try? device.clearAll()
        }
        endSession()
        onStatusChange?("Stopped")
    }

    private func endSession() {
        cancelStartupLEDBrightness()
        displayGeneration.withLock { $0 = nil }
        permissionGeneration.withLock { $0 = nil }
        editorPolicy = nil
        strictPressesEnabled = nil
        editorLCDBrightnessWriteFailed = false
        editorPerimeterWriteFailed = false
        guard session != nil else { return }
        session = nil
        sessionCheck?.cancel()
        sessionCheck = nil
        flashes.cancelAll()
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeat?.stop()
        heartbeat = nil
        removePowerObservers()
        device.disconnect()
        device.setButtonHandler(nil)
        device.setRemovalHandler(nil)
        pressFilter.reset()
        asleep = false
        restoreSleepAfterReconnect = false
    }

    public func update(configuration: DeckConfiguration) {
        guard (!lastModeWasEditor || session != nil), checkAccess() else { return }
        let previousSettings = self.configuration.settings
        let perimeterChanged = !previousSettings.samePerimeterLighting(as: configuration.settings)
        if !editor || perimeterChanged { cancelStartupLEDBrightness() }
        flashes.cancelAll()
        let changedModel = self.configuration.settings.deviceModel != configuration.settings.deviceModel
        if changedModel && editor {
            endEditorConnection(status: "Offline · model changed")
            return
        }
        if changedModel { endSession() }
        let previousPage = activePage
        if editor, !asleep { displayGeneration.withLock { $0 = nil } }
        self.configuration = configuration
        heartbeat?.updateInterval(configuration.settings.keepaliveSeconds)
        lastActivity = Date()
        if let previousPage,
           let preserved = configuration.pages.firstIndex(where: { $0.id == previousPage.id })
                ?? configuration.pages.firstIndex(where: { $0.name == previousPage.name }) {
            activePageIndex = preserved
        } else {
            activePageIndex = 0
        }
        if changedModel {
            start(configuration: configuration, hardwareDiagnostic: hardwareDiagnostic, localTrial: localTrial)
            return
        }
        guard session != nil, device.isConnected, !asleep else { return }
        do {
            if !editor || previousSettings.brightness != configuration.settings.brightness { try writeLCDBrightness() }
            try renderActivePage()
            if !editor || perimeterChanged { applyLighting(.saved) }
            if editorPerimeterWriteFailed { publishConnectedStatus() }
        } catch {
            handleOperationalError(error)
        }
    }

    /// Update only the applied editor lighting: no face redraw or input rebinding.
    public func updateEditorLighting(_ settings: DeckSettings) {
        guard editor, session != nil, configuration.settings.deviceModel == settings.deviceModel, checkAccess() else { return }
        let before = configuration.settings
        configuration.settings.copyLighting(from: settings)
        guard !asleep else { return }
        guard device.isConnected else { deviceWasRemoved(); return }
        do {
            if before.brightness != settings.brightness || editorLCDBrightnessWriteFailed {
                try writeLCDBrightness()
            }
            if !before.samePerimeterLighting(as: settings) || editorPerimeterWriteFailed {
                cancelStartupLEDBrightness()
                applyLighting(.saved)
            }
            publishConnectedStatus()
        } catch { handleOperationalError(error) }
    }

    private func writeLCDBrightness() throws {
        do {
            try device.setBrightness(configuration.settings.brightness)
            editorLCDBrightnessWriteFailed = false
        } catch HIDDeviceError.writeFailed(let code) where editor {
            // Removal, heartbeat and required writes still drive transport recovery.
            editorLCDBrightnessWriteFailed = true
            logger.error("Editor LCD brightness write failed (IOKit \(code))")
        }
    }

    private func applyLighting(_ event: LightingEvent) {
        if editor { editorPerimeterWriteFailed = false }
        guard let output = event.output(for: configuration.settings.lighting, asleep: asleep,
                                       diagnostic: hardwareDiagnostic) else { return }
        do {
            switch output {
            case .reset:
                guard profile.supportsReset else { return }
                try device.resetLighting()
            case let .color(color):
                guard profile.supportsColor else { return }
                try device.setLighting(color)
            }
            if profile.supportsLEDBrightness, let percent = event.brightness(for: configuration.settings, asleep: asleep,
                                               diagnostic: hardwareDiagnostic) {
                try device.setLEDBrightness(percent)
                if event == .connected, profile.id == DeviceProfile.m18.id {
                    reapplyStartupLEDBrightness(percent)
                }
            }
        }
        catch {
            if editor { editorPerimeterWriteFailed = true }
            logger.error("Optional deck lighting write failed: \(error.localizedDescription)")
        }
    }

    private func cancelStartupLEDBrightness() {
        startupLEDBrightnessTask?.cancel()
        startupLEDBrightnessTask = nil
    }

    private func reapplyStartupLEDBrightness(_ percent: UInt8) {
        guard let token = session else { return }
        cancelStartupLEDBrightness()
        // The M18 can apply the startup color without applying the immediately
        // following brightness. Give it one brightness-only write after settling.
        startupLEDBrightnessTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled, session == token else { return }
            startupLEDBrightnessTask = nil
            guard !asleep, device.isConnected, checkAccess(),
                  !localTrial || DeckSession.current(localTrial: true) == .trialConsole else { return }
            do {
                try device.setLEDBrightness(percent)
                logger.info("M18 startup LED brightness reapplied")
            } catch {
                logger.error("Optional deck lighting write failed: \(error.localizedDescription)")
            }
        }
    }

    public func renderActivePage() throws {
        if editor { displayGeneration.withLock { $0 = nil } }
        guard session != nil, let page = activePage else { return }
        let needsMute = !hardwareDiagnostic && page.keys.contains {
            profile.displayPositions.contains($0.position) && $0.trigger == .native(.mute)
        }
        displayedMute = needsMute ? try? audio.readMute() : nil
        try device.clearAll()
        for key in page.keys.sorted(by: { $0.position < $1.position }) {
            try renderKey(key)
        }
        if editor { displayGeneration.withLock { $0 = UUID() } }
        publishConnectedStatus()
    }

    private func renderKey(_ key: KeyConfiguration) throws {
        guard profile.displayPositions.contains(key.position) else { return }
        let base = configuration.settings.resourceRoot.map {
            URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath, isDirectory: true)
        } ?? ConfigurationStore.defaultConfigurationURL.deletingLastPathComponent()
        let face = DeckKeyPresentation(key: key, muted: displayedMute, active: activeKeyIDs.contains(key.id))
        let jpeg = try KeyFaceRenderer.jpegData(
            for: face.key,
            baseDirectory: base,
            size: profile.keyPixelSize,
            isActive: face.isActive,
            flashing: flashes.contains(key.position)
        )
        try device.setImage(position: key.position, jpeg: jpeg)
    }

    private func flash(_ key: KeyConfiguration) {
        guard profile.displayPositions.contains(key.position),
              configuration.settings.pressFlash, device.isConnected else { return }
        // Navigation and sleep replace the display immediately.
        switch key.trigger {
        case .switchPage, .sleepDeck: return
        default: break
        }
        let position = key.position
        flashes.begin(at: position) { [weak self] in
            guard let self, device.isConnected, !asleep,
                  let current = activePage?.keys.first(where: { $0.position == position && $0.id == key.id })
            else { return }
            do { try renderKey(current) } catch { handleOperationalError(error) }
        }
        do { try renderKey(key) } catch { handleOperationalError(error) }
    }

    private var activePage: DeckPage? {
        guard configuration.pages.indices.contains(activePageIndex) else { return nil }
        return configuration.pages[activePageIndex]
    }

    /// Name of the page currently shown on the deck, if any.
    public var activePageName: String? { activePage?.name }

    public func updateActiveKeyIDs(_ keyIDs: Set<UUID>) {
        guard activeKeyIDs != keyIDs else { return }
        activeKeyIDs = keyIDs
        guard session != nil, device.isConnected, !asleep else { return }
        do { try renderActivePage() } catch { handleOperationalError(error) }
    }

    /// Puts the deck's displays to sleep; the next hardware press wakes it.
    public func sleepDeck() {
        guard session != nil, device.isConnected, !asleep else { return }
        cancelStartupLEDBrightness()
        do {
            if editor { displayGeneration.withLock { $0 = nil } }
            try device.sleepDisplay()
            flashes.cancelAll()
            asleep = true
            // A sleeping deck accepts wake-only presses, including after an asleep save.
            if editor { displayGeneration.withLock { $0 = UUID() } }
            applyLighting(.sleep)
            publishConnectedStatus()
        } catch { handleOperationalError(error) }
    }

    /// Puts the deck to sleep once it has been idle past the configured
    /// screen-off interval (`screen_off_seconds`; nil never sleeps).
    private func autoSleepIfIdle() {
        guard !asleep,
              let limit = configuration.settings.screenOffAfterSeconds, limit > 0,
              Date().timeIntervalSince(lastActivity) >= limit
        else { return }
        sleepDeck()
    }

    private func connectIfNeeded() {
        guard session != nil, checkAccess() else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        guard !device.isConnected else {
            heartbeat?.connected()
            return
        }
        do {
            flashes.cancelAll()
            try device.connect()
            guard checkAccess() else { return }
            try device.initialize(brightness: editor ? nil : configuration.settings.brightness)
            guard checkAccess() else { return }
            if editor { try writeLCDBrightness() }
            pressFilter.reset()
            asleep = false
            lastActivity = Date()
            try renderActivePage()
            if restoreSleepAfterReconnect {
                try device.sleepDisplay()
                asleep = true
                onStatusChange?("Deck asleep · press any key to wake")
            }
            applyLighting(.connected)
            if editorPerimeterWriteFailed { publishConnectedStatus() }
            restoreSleepAfterReconnect = false
            heartbeat?.connected()
            logger.info("Runtime connection initialized")
        } catch HIDDeviceError.ambiguousDevice {
            if editor { endEditorConnection(status: "Multiple matching devices · connect only one"); return }
            heartbeat?.pause()
            onStatusChange?("Multiple matching devices · connect only one")
            scheduleReconnect(after: 2)
        } catch HIDDeviceError.deviceNotFound {
            if editor { endEditorConnection(status: "Device not connected · choose Connect to retry"); return }
            heartbeat?.pause()
            device.disconnect()
            onStatusChange?("Device not connected · retrying")
            scheduleReconnect(after: 2)
        } catch {
            if editor { endEditorConnection(status: "Connection failed · choose Connect to retry"); return }
            heartbeat?.pause()
            device.disconnect()
            report(error)
            scheduleReconnect(after: 2)
        }
    }

    private func runEditorShortcut(_ selection: UUID?, token: UUID, receipt: Int, display: UUID, permission: UUID,
                                   revoked: OSAllocatedUnfairLock<Bool>) {
        let revision = editorCatalog.revision
        guard revision.withLock({ $0 == receipt }),
              let id = editorCatalog.reserveSelection(selection) else {
            onStatusChange?("Shortcut unavailable or busy · check selection and refresh")
            return
        }
        let reserved = revision.withLock { $0 }
        launch(.run(id), {
            self.session == token && self.editorPolicy?.lockedShortcuts == true &&
                self.device.isConnected && self.checkAccess() &&
                self.session == token && self.editorPolicy?.lockedShortcuts == true &&
                self.permissionGeneration.withLock { $0 == permission } &&
                self.displayGeneration.withLock { $0 == display } &&
                revision.withLock { $0 == reserved } && !revoked.withLock { $0 }
        }) { [weak self, editorCatalog] result in
            editorCatalog.releaseSelection()
            guard self?.session == token, self?.permissionGeneration.withLock({ $0 == permission }) == true else { return }
            if result == nil { self?.onStatusChange?("Shortcut denied or failed") }
            else { self?.publishConnectedStatus() }
        }
    }

    private func handle(position: Int, isDown: Bool, received: DeckSession, editorRun: (UUID?) -> Void) {
        lastActivity = Date()
        guard profile.displayPositions.contains(position) || profile.control(at: position) != nil else { return }
        let binding = activePage?.keys.first { $0.position == position }
        if let editorPolicy {
            guard isDown, editorPolicy.permitsPhysicalKey(asleep ? nil : binding) else { return }
        } else if !hardwareDiagnostic {
            let action = asleep ? nil : binding
            guard received.permits(.physical, key: action),
                  DeckSession.current(localTrial: localTrial).permits(.physical, key: action) else { return }
        }
        if asleep {
            if hardwareDiagnostic, position == 0 { Self.diagnosticEvent("wake_only") }
            do {
                if editor { displayGeneration.withLock { $0 = nil } }
                try device.wake()
                try writeLCDBrightness()
                asleep = false
                try renderActivePage()
                applyLighting(.wake)
                if editorPerimeterWriteFailed { publishConnectedStatus() }
            } catch { handleOperationalError(error) }
            return
        }
        if hardwareDiagnostic {
            if position == 0, binding?.trigger == KeyTrigger.none { Self.diagnosticEvent("noop_dispatch") }
            return
        }
        if let target = profile.fallback(at: position, binding: binding) {
            switchPage(target)
            return
        }
        guard let key = binding else { return }
        switch key.trigger {
        case .sleepDeck:
            sleepDeck()
        case let .switchPage(target):
            switchPage(target)
        case .none:
            break
        case let .shortcut(id):
            if editor {
                editorRun(key.shortcutToken == nil ? nil : id)
                break
            }
            let library = localTrial ? ShortcutLibrary.localTrial : ShortcutLibrary.shared
            if library.isLoading {
                onStatusChange?("Shortcuts are loading. Press again in a moment.")
                break
            }
            let token = session
            library.press(id) { [weak self] success in
                guard self?.session == token else { return }
                if !success { self?.onStatusChange?("Shortcut unavailable, busy or failed") }
                else if let self, self.device.isConnected, !self.asleep, self.activePage != nil {
                    self.onStatusChange?("Connected")
                }
            }
        case let .native(action):
            perform(action)
        case .launchApplication, .shellCommand, .inlineScript, .scriptFile, .caffeinate:
            onExecutableAction?(key)
        }
        flash(key)
    }

    private func perform(_ action: NativeAction) {
        switch action {
        case .mute:
            let result = try? audio.toggleMute()
            displayedMute = result?.muted
            guard session != nil, let page = activePage else { return }
            do {
                for key in page.keys where key.trigger == .native(.mute) {
                    try renderKey(key)
                }
            } catch {
                handleOperationalError(error)
                return
            }
            if result?.changed == true {
                publishConnectedStatus()
            } else {
                onStatusChange?("Mute unsupported or failed")
            }
        case .volumeUp, .volumeDown:
            do { try audio.adjust(up: action == .volumeUp) }
            catch { onStatusChange?("Volume unsupported or failed") }
        }
    }

    nonisolated private static func diagnosticEvent(_ event: String) {
        let timestamp = Date().timeIntervalSince1970
        FileHandle.standardError.write(Data("M18_DIAGNOSTIC \(timestamp) position=0 \(event)\n".utf8))
    }

    /// Switches to a page by name (case-insensitive) or to "next"/"prev"/"first".
    /// Works without a connected device — the page change simply takes effect
    /// on screen once the deck is connected and awake.
    @discardableResult
    public func switchPage(_ target: String) -> Bool {
        let count = configuration.pages.count
        guard count > 0 else { return false }
        let destination: Int
        switch DeckConfiguration.Navigation(rawValue: target) {
        case .next: destination = (activePageIndex + 1) % count
        case .prev: destination = (activePageIndex - 1 + count) % count
        case .first: destination = 0
        case nil:
            guard let index = configuration.namedPageIndex(target) else {
                onStatusChange?("Unknown page: \(target)")
                return false
            }
            destination = index
        }
        if editor, !asleep { displayGeneration.withLock { $0 = nil } }
        activePageIndex = destination
        flashes.cancelAll()
        if device.isConnected, !asleep {
            do { try renderActivePage() } catch { handleOperationalError(error) }
        }
        return true
    }

    private func heartbeatFailed(_ failure: HeartbeatFailure) {
        switch failure {
        case let .missedDeadline(elapsed):
            logger.error("Missed firmware keepalive window after \(elapsed, format: .fixed(precision: 2)) seconds")
            beginRecovery(status: "Keepalive delayed · restoring deck", reconnectAfter: 0)
        case let .writeFailed(message):
            logger.error("Keepalive failed: \(message, privacy: .public)")
            beginRecovery(status: "Connection lost · reconnecting", reconnectAfter: 0.5)
        }
    }

    private func deviceWasRemoved() {
        logger.error("HID removal callback received")
        beginRecovery(status: "Device disconnected · retrying", reconnectAfter: 1)
    }

    private func beginRecovery(status: String, reconnectAfter delay: TimeInterval) {
        cancelStartupLEDBrightness()
        if editor {
            endEditorConnection(status: "Connection lost · choose Connect to retry")
            return
        }
        flashes.cancelAll()
        restoreSleepAfterReconnect = restoreSleepAfterReconnect || asleep
        asleep = false
        heartbeat?.pause()
        reconnectTask?.cancel()
        reconnectTask = nil
        device.disconnect()
        pressFilter.reset()
        onStatusChange?(status)
        scheduleReconnect(after: delay)
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            reconnectTask = nil
            connectIfNeeded()
        }
    }

    private func handleOperationalError(_ error: Error) {
        switch error {
        case HIDDeviceError.deviceNotFound, HIDDeviceError.openFailed, HIDDeviceError.writeFailed:
            logger.error("HID operation failed: \(error.localizedDescription, privacy: .public)")
            beginRecovery(status: "Connection lost · reconnecting", reconnectAfter: 0.5)
        default:
            report(error)
        }
    }

    private func installPowerObservers(token: UUID) {
        guard powerObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        if editor {
            powerObservers.append(center.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard self?.session == token else { return }
                    self?.endEditorConnection(status: "Offline · console session changed")
                }
            })
        }
        powerObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.session == token else { return }
                self?.systemWillSleep()
            }
        })
        powerObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.session == token else { return }
                self?.systemDidWake()
            }
        })
    }

    private func removePowerObservers() {
        let center = NSWorkspace.shared.notificationCenter
        powerObservers.forEach(center.removeObserver)
        powerObservers.removeAll()
    }

    private func systemWillSleep() {
        cancelStartupLEDBrightness()
        if editor {
            endEditorConnection(status: "Offline after sleep · choose Connect to resume")
            return
        }
        flashes.cancelAll()
        logger.info("System sleep: closing HID session")
        restoreSleepAfterReconnect = restoreSleepAfterReconnect || asleep
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeat?.pause()
        device.disconnect()
        asleep = false
        pressFilter.reset()
        onStatusChange?("Mac asleep · reconnecting after wake")
    }

    private func systemDidWake() {
        if editor {
            endEditorConnection(status: "Offline after wake · choose Connect to resume")
            return
        }
        logger.info("System wake: scheduling fresh HID session")
        onStatusChange?("Mac woke · reconnecting deck")
        scheduleReconnect(after: 1)
    }

    private func report(_ error: Error) {
        onStatusChange?(error.localizedDescription)
    }
}

struct DeckKeyPresentation: Equatable {
    let key: KeyConfiguration
    let isActive: Bool

    init(key: KeyConfiguration, muted: Bool?, active: Bool) {
        var face = key
        if key.trigger == .native(.mute) {
            face.image = nil
            if key.label.isEmpty || key.label == "Mute" {
                face.label = muted == true ? "Unmute" : "Mute"
            }
            if let muted {
                face.icon = muted ? "speaker.slash" : "speaker.wave.2"
            } else {
                face.icon = "questionmark.circle"
                face.color = "#874500"
            }
            isActive = false
        } else {
            isActive = active
        }
        self.key = face
    }
}
