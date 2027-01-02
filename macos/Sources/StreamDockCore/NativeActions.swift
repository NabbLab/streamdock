import CoreAudio
import CoreGraphics
import Foundation
import ServiceManagement
import Yams

public enum NativeAction: String, Codable, CaseIterable, Sendable {
    case volumeUp, volumeDown, mute

    public var title: String {
        switch self {
        case .volumeUp: "Volume Up"
        case .volumeDown: "Volume Down"
        case .mute: "Toggle System Mute"
        }
    }
}

public enum PressOrigin: Sendable { case physical, inspector, ipc, web }

public enum DeckSession: Sendable {
    case unknown, locked, unlocked, trialConsole

    public static func current() -> Self {
        current(localTrial: false)
    }

    public static func current(localTrial: Bool) -> Self {
        classify(CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:], localTrial: localTrial)
    }

    static func classify(_ fields: [String: Any], localTrial: Bool = false) -> Self {
        guard confirmedConsole(fields) else { return .unknown }
        // CGSSessionScreenIsLocked is undocumented. Absence never means unlocked.
        if localTrial { return .trialConsole }
        guard let locked = sessionBit(fields["CGSSessionScreenIsLocked"]) else { return .unknown }
        return locked ? .locked : .unlocked
    }

    public func permits(_ origin: PressOrigin, key: KeyConfiguration? = nil) -> Bool {
        if self == .trialConsole {
            return origin == .physical && (key?.trigger.kind.supportsLocalTrial ?? true)
        }
        if key?.trigger.kind == .shortcut { return origin == .physical && self == .unlocked }
        if let key, case .native = key.trigger {
            return origin == .physical && (self == .unlocked || (self == .locked && key.allowWhenLocked))
        }
        return self == .unlocked
    }
}

public extension KeyTrigger.Kind {
    var supportsLocalTrial: Bool {
        switch self {
        case .none, .switchPage, .sleepDeck, .native, .shortcut: true
        case .launchApplication, .shellCommand, .inlineScript, .scriptFile, .caffeinate: false
        }
    }
}

public enum LocalTrial {
    public static func canRequestLoginRegistration(status: SMAppService.Status) -> Bool {
        // A missing registration can still be created by an explicit register() call.
        // This does not authorize automatic startup or taking over a registered item.
        status == .notRegistered || status == .notFound
    }

    public static var workspace: Fixture? {
        #if DEBUG
        return workspace(bundle: Bundle.main.bundleURL)
        #else
        return nil
        #endif
    }

    static func workspace(bundle: URL) -> Fixture? {
        let suffix = [".build", "local-trial-xcode", "Build", "Products", "Debug", "StreamDock.app"]
        guard bundle.pathComponents.suffix(suffix.count).elementsEqual(suffix),
              bundle.path == bundle.resolvingSymlinksInPath().path else { return nil }
        return Fixture(bundle: bundle, buildRoot: suffix.dropFirst().reduce(bundle) { url, _ in
            url.deletingLastPathComponent()
        })
    }

    public struct Fixture {
        private let folder: URL
        public let url: URL

        private let bundle: URL

        init(bundle: URL = Bundle.main.bundleURL, buildRoot: URL) {
            self.bundle = bundle
            folder = buildRoot.appendingPathComponent("local-trial", isDirectory: true)
            url = folder.appendingPathComponent("m18-local-trial.yaml", isDirectory: false)
        }

        public var loginIdentity: [String: String] {
            ["bundle": bundle.path, "fixture": url.path]
        }

        // Only a launch without explicit mode or configuration can inherit consent.
        public func loginEnvironment(environment: [String: String],
                                     consent: @autoclosure () -> [String: String]?,
                                     serviceEnabled: @autoclosure () -> Bool) -> [String: String]? {
            guard StartupMode.resolve(environment) == .editor,
                  consent() == loginIdentity, serviceEnabled() else { return nil }
            return ["STREAMDOCK_LOCAL_TRIAL": "1", "STREAMDOCK_CONFIG_PATH": url.path]
        }

        private struct Document: Codable {
            let m18LocalTrialV1: Layout
        }

        // Decode required pages before DeckConfiguration can substitute a default page.
        private struct Layout: Codable {
            let settings: DeckSettings?
            let pages: [DeckPage]
        }

        private func validatePath() throws {
            let canonical = url.resolvingSymlinksInPath().path
            let reserved = [ConfigurationStore.defaultConfigurationURL] + ConfigurationStore.legacyConfigurationURLs
            guard folder.resolvingSymlinksInPath().path == folder.path,
                  canonical.hasPrefix(folder.path + "/"), canonical == url.path,
                  !reserved.contains(where: { $0.resolvingSymlinksInPath().path == canonical }),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.referenceCount] as? Int == 1 else {
                throw CocoaError(.fileReadInvalidFileName)
            }
        }

        public func load(environment: [String: String]) throws -> DeckConfiguration {
            guard environment["STREAMDOCK_LOCAL_TRIAL"] == "1",
                  environment["STREAMDOCK_HARDWARE_DIAGNOSTIC"] == nil,
                  environment["STREAMDOCK_UI_TESTING"] != "1",
                  environment["STREAMDOCK_CONFIG_PATH"] == url.path else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            return try read()
        }

        private func read() throws -> DeckConfiguration {
            try validatePath()
            let text = try String(contentsOf: url, encoding: .utf8)
            guard let root = try Yams.compose(yaml: text), let mapping = root.mapping,
                  mapping.count == 1, mapping["m18LocalTrialV1"] != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let layout = try YAMLDecoder().decode(Document.self, from: text).m18LocalTrialV1
            guard !layout.pages.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let configuration = DeckConfiguration(settings: layout.settings ?? .init(), pages: layout.pages)
            guard LocalTrial.accepts(configuration) else { throw CocoaError(.fileReadCorruptFile) }
            return configuration
        }

        public func save(_ configuration: DeckConfiguration, to destination: URL) throws {
            guard destination.path == url.path, !configuration.pages.isEmpty,
                  LocalTrial.accepts(configuration) else { throw CocoaError(.fileWriteInvalidFileName) }
            let layout = Layout(settings: configuration.settings, pages: configuration.pages)
            let text = try YAMLEncoder().encode(Document(m18LocalTrialV1: layout))
            _ = try read()
            try validatePath()
            try Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    public static func accepts(_ layout: DeckConfiguration) -> Bool {
        layout.pages.allSatisfy { $0.keys.allSatisfy { $0.trigger.kind.supportsLocalTrial } }
    }
}

enum AudioFailure: Error { case unsupported, failed }

protocol OutputDevice {
    func mute() throws -> UInt32
    func setMute(_ value: UInt32) throws
    func volume() throws -> Float
    func setVolume(_ value: Float) throws
}

struct DeckAudio {
    var output: () throws -> any OutputDevice = { try DefaultOutput() }

    func readMute() throws -> Bool {
        let value = try output().mute()
        guard value <= 1 else { throw AudioFailure.failed }
        return value == 1
    }

    func toggleMute() throws -> (muted: Bool, changed: Bool) {
        let device = try output()
        let previous = try device.mute()
        guard previous <= 1 else { throw AudioFailure.failed }
        try device.setMute(1 - previous)
        let actual = try device.mute()
        guard actual <= 1 else { throw AudioFailure.failed }
        return (actual == 1, actual != previous)
    }

    func adjust(up: Bool) throws {
        let device = try output()
        let level = try device.volume()
        guard level.isFinite else { throw AudioFailure.failed }
        try device.setVolume(min(1, max(0, level + (up ? 0.0625 : -0.0625))))
    }
}

private struct DefaultOutput: OutputDevice {
    let id: AudioDeviceID

    init() throws {
        id = try Self.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                           scope: kAudioObjectPropertyScopeGlobal)
        guard id != kAudioObjectUnknown else { throw AudioFailure.unsupported }
    }

    private static func read<T: Numeric>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                         scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { throw AudioFailure.unsupported }
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, size == MemoryLayout<T>.size else { throw AudioFailure.failed }
        return value
    }

    private func write<T>(_ selector: AudioObjectPropertySelector, _ value: T) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var writable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(id, &address, &writable) == noErr, writable.boolValue
        else { throw AudioFailure.unsupported }
        let status = withUnsafeBytes(of: value) {
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32($0.count), $0.baseAddress!)
        }
        guard status == noErr else { throw AudioFailure.failed }
    }

    func mute() throws -> UInt32 { try Self.read(id, kAudioDevicePropertyMute) }
    func setMute(_ value: UInt32) throws { try write(kAudioDevicePropertyMute, value) }
    func volume() throws -> Float { try Self.read(id, kAudioDevicePropertyVolumeScalar) }
    func setVolume(_ value: Float) throws { try write(kAudioDevicePropertyVolumeScalar, value) }
}

// Prevent inherited legacy credentials and live opt-in reaching child processes.
public func childEnvironment(_ source: [String: String]) -> [String: String] {
    source.filter { !["STREAMDOCK_LIGHT_WEBHOOK", "STREAMDOCK_FAN_WEBHOOK", "STREAMDOCK_ENABLE_LIVE",
                       "STREAMDOCK_LOCAL_TRIAL"].contains($0.key) }
}

public enum StartupMode: String, Sendable {
    case editor, blocked
    case trial = "STREAMDOCK_LOCAL_TRIAL"
    case preview = "STREAMDOCK_SHORTCUT_PREVIEW"
    case fixture = "STREAMDOCK_UI_TESTING"
    case diagnostic = "STREAMDOCK_HARDWARE_DIAGNOSTIC"
    case live = "STREAMDOCK_ENABLE_LIVE"

    public static func resolve(_ environment: [String: String], allowDeveloperModes: Bool = true) -> Self {
        var flags = environment.filter { $0.key.hasPrefix("STREAMDOCK_") }
        let path = flags.removeValue(forKey: "STREAMDOCK_CONFIG_PATH")
        if flags.isEmpty && path == nil { return .editor }
        guard allowDeveloperModes, flags.count == 1, let flag = flags.first, flag.value == "1",
              let mode = Self(rawValue: flag.key) else { return .blocked }
        if mode == .preview { return path == nil ? mode : .blocked }
        if mode == .live && path == nil { return mode }
        return path?.hasPrefix("/") == true ? mode : .blocked
    }
}

public extension KeyTrigger.Kind {
    var availableInEditor: Bool { self == .shortcut || isEditorBuiltIn }

    fileprivate var isEditorBuiltIn: Bool {
        switch self {
        case .none, .native, .switchPage, .sleepDeck: true
        default: false
        }
    }
}

private func sessionBit(_ value: Any?) -> Bool? {
    guard let value, CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
    return value as? Bool
}

private func confirmedConsole(_ fields: [String: Any]) -> Bool {
    sessionBit(fields[kCGSessionOnConsoleKey as String]) == true &&
        sessionBit(fields[kCGSessionLoginDoneKey as String]) == true
}

public enum EditorPolicy: Sendable {
    case strict, localBuiltIns, localShortcutsOnly, localShortcuts

    public init(lockedBuiltIns: Bool, lockedShortcuts: Bool) {
        switch (lockedBuiltIns, lockedShortcuts) {
        case (false, false): self = .strict
        case (true, false): self = .localBuiltIns
        case (false, true): self = .localShortcutsOnly
        case (true, true): self = .localShortcuts
        }
    }

    public var lockedBuiltIns: Bool { self == .localBuiltIns || self == .localShortcuts }
    public var lockedShortcuts: Bool { self == .localShortcutsOnly || self == .localShortcuts }

    func allows(_ fields: [String: Any]) -> Bool {
        switch self {
        case .strict: DeckSession.classify(fields) == .unlocked
        case .localBuiltIns, .localShortcutsOnly, .localShortcuts: confirmedConsole(fields)
        }
    }

    public func currentAccess() -> Bool {
        let fields = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return allows(fields, userID: getuid()) && getuid() == geteuid()
    }

    func allows(_ fields: [String: Any], userID: uid_t) -> Bool {
        guard let uid = fields[kCGSessionUserIDKey as String] as? NSNumber,
              CFGetTypeID(uid) != CFBooleanGetTypeID(),
              uid.compare(NSNumber(value: userID)) == .orderedSame else { return false }
        return allows(fields)
    }

    func permitsPhysicalKey(_ key: KeyConfiguration?) -> Bool {
        guard let key else { return true }
        return key.trigger.kind.isEditorBuiltIn || (lockedShortcuts && key.trigger.kind == .shortcut)
    }
}

// Use only the app's persistent domain, never argument defaults or layout data.
// Bind approvals to the canonical app location in the current account's domain.
public struct EditorPermissionStore {
    private let defaults: UserDefaults
    private let domain: String
    private let path: String
    private let key = "EditorPhysicalPermissionsV1"

    public init(defaults: UserDefaults = .standard, domain: String, path: String) {
        self.defaults = defaults
        self.domain = domain
        self.path = path
    }

    public func load() -> EditorPolicy {
        guard let record = defaults.persistentDomain(forName: domain)?[key] as? [String: Any],
              record["path"] as? String == path,
              let builtIns = sessionBit(record["builtIns"]), let shortcuts = sessionBit(record["shortcuts"])
        else { return .strict }
        return EditorPolicy(lockedBuiltIns: builtIns, lockedShortcuts: shortcuts)
    }

    public func save(_ policy: EditorPolicy) -> Bool {
        if policy == .strict { defaults.removeObject(forKey: key) }
        else { defaults.set(["path": path, "builtIns": policy.lockedBuiltIns, "shortcuts": policy.lockedShortcuts], forKey: key) }
        return load() == policy
    }
}

public enum EditorLoginPolicy {
    public static func connection(installedPath: String?, consentPath: String?, serviceEnabled: Bool,
                                  hasSavedLayout: Bool, eligibleConsole: Bool,
                                  startupOverride: Bool, permissions: EditorPolicy = .strict) -> EditorPolicy? {
        guard let installedPath, consentPath == installedPath, serviceEnabled,
              hasSavedLayout, eligibleConsole, !startupOverride else { return nil }
        return permissions
    }
}
