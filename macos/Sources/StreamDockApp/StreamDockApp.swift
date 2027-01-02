import AppKit
import Combine
import ServiceManagement
import StreamDockCore
import SwiftUI

@main
enum StreamDockApplication {
    @MainActor static func main() {
        if #available(macOS 15, *) {
            BackgroundCapableApp.main()
        } else {
            StandardApp.main()
        }
    }
}

private struct StandardApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        EditorScene(model: model)
        AppServices(model: model)
    }
}

@available(macOS 15, *)
private struct BackgroundCapableApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        EditorScene(model: model)
            .defaultLaunchBehavior(model.isBackgroundTrial || model.isBackgroundLogin ? .suppressed : .automatic)
            .restorationBehavior(model.isBackgroundTrial || model.isBackgroundLogin ? .disabled : .automatic)
        AppServices(model: model)
    }
}

private struct EditorScene: Scene {
    @ObservedObject var model: AppModel

    var body: some Scene {
        Window("StreamDock", id: "editor") {
            if model.isShortcutPreview {
                ShortcutPreviewView()
                    .frame(minWidth: 480, idealWidth: 580, minHeight: 400, idealHeight: 460)
            } else if model.isLocalTrial && !model.trialReady {
                Text(model.deviceStatus).padding()
            } else {
                ContentView()
                    .environmentObject(model)
                    .frame(minWidth: 980, minHeight: 640)
            }
        }
        .defaultSize(width: model.isShortcutPreview ? 580 : 1180,
                     height: model.isShortcutPreview ? 460 : 760)

    }
}

private struct AppServices: Scene {
    @ObservedObject var model: AppModel

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
                .environmentObject(model)
        } label: {
            Label(
                "StreamDock",
                systemImage: model.activeActions.isEmpty
                    ? "rectangle.grid.3x2.fill"
                    : "bolt.circle.fill"
            )
        }
        .menuBarExtraStyle(.window)

        Settings {
            if model.isShortcutPreview {
                Text("Settings aren’t available in the Shortcut preview.")
                    .padding(24)
            } else if model.isLocalTrial {
                Text("Settings are unavailable in the local trial.").padding(24)
            } else {
                SettingsView()
                    .environmentObject(model)
                    .frame(width: 560, height: 620)
            }
        }
    }
}

private struct MenuBarContent: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.deviceStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(model.isLocalTrial ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            if model.isLocalTrial {
                Divider()
                Text("Physical keys work while the screen is locked.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if #available(macOS 15, *), let fixture = LocalTrial.workspace {
                    TrialLogin(fixture: fixture, ready: model.trialReady)
                }
            }
            Divider()
            Text("Active Actions")
                .font(.headline)
            if model.activeActions.isEmpty {
                Text("None")
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    ForEach(model.sortedActiveActions) { action in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(action.label)
                                Text(action.detail(now: context.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Stop") { model.stopActiveAction(action.id) }
                        }
                    }
                }
                Button("Stop All Actions") { model.stopAllActiveActions() }
            }
            Divider()
            HStack {
                Button("Open Editor") {
                    openWindow(id: "editor")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button("Secrets…") {
                    openWindow(id: "editor")
                    NSApp.activate(ignoringOtherApps: true)
                    model.isShowingSecrets = true
                }
                .disabled(model.isShortcutPreview || model.isLocalTrial || model.isEditor)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var settings = SettingsModel()

    var body: some View {
        if model.isEditor {
            TabView(selection: $model.settingsPane) {
                Form {
                    deckSections
                    EditorPermissionSettings()
                    Section("Offline editor") {
                        Text(model.configurationURL.path).textSelection(.enabled)
                        Text("Direct commands, scripts, app launches and phone controls are unavailable.")
                    }
                }
                .formStyle(.grouped)
                .tabItem { Label("Deck", systemImage: "rectangle.grid.3x2") }
                .tag(SettingsPane.deck)
                if #available(macOS 15, *) {
                    Form { Section("Startup") { EditorLogin() } }
                        .formStyle(.grouped)
                        .tabItem { Label("Startup", systemImage: "power") }
                        .tag(SettingsPane.startup)
                }
            }
            .padding()
        } else {
            Form { deckSections; liveSettings }
                .formStyle(.grouped)
                .padding()
        }
    }

    private var deckSections: some View {
        Group {
            Section("Button Displays") {
                LabeledContent("LCD brightness") {
                    HStack {
                        Slider(value: brightness, in: 0...100, step: 1)
                            .frame(width: 220)
                            .accessibilityLabel("LCD brightness")
                            .accessibilityValue("\(lightingSettings.wrappedValue.brightness)%")
                        Text("\(lightingSettings.wrappedValue.brightness)%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                .disabled(model.editorLoadFailed || model.isHardwareDiagnostic || lightingSettings.wrappedValue.profile == nil)
                Text(model.isEditor ? "Configured level, not device readback. Lighting saves automatically and updates the connected deck." : "Configured level, not a reading from the deck. Save Configuration applies changes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Screen Off", selection: screenOffSelection) {
                    ForEach(screenOffOptions, id: \.self) { option in
                        Text(screenOffLabel(for: option)).tag(option)
                    }
                }
                .help("Turn the deck displays off after this much inactivity")
                .accessibilityIdentifier("screen-off-picker")
                if model.isEditor {
                    Text("Screen Off is saved with the layout from the editor.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let profile = lightingSettings.wrappedValue.profile,
               profile.supportsColor || profile.supportsReset || profile.supportsLEDBrightness {
                Section("Perimeter Lighting") {
                    LightingEditor(profile: profile, settings: lightingSettings)
                        .disabled(model.isHardwareDiagnostic || model.editorLoadFailed)
                }
            }
            if !model.isEditor {
                Section {
                    Button("Save Configuration") { model.save() }
                        .disabled(!model.isDirty || model.editorLoadFailed || model.isHardwareDiagnostic)
                        .accessibilityIdentifier("settings-save-button")
                }
            } else if let failure = model.lightingSaveError {
                Text(failure).foregroundStyle(.red)
            } else if model.connectionRequested && model.deviceStatus.contains("write failed") {
                Text("Lighting was saved, but the deck rejected a write. \(model.deviceStatus)")
                    .foregroundStyle(.orange)
            }

        }
    }

    @ViewBuilder
    private var liveSettings: some View {
        Group {
            Section("Application") {
                Toggle("Launch StreamDock at login", isOn: $settings.launchAtLogin)
                    .disabled(!model.isLive)
                    .onChange(of: settings.launchAtLogin) { _, enabled in
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            model.present(error)
                            settings.launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                LabeledContent("Configuration") {
                    Text(model.configurationURL.path)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                Button("Refresh Login-Shell Environment") {
                    model.refreshExecutionEnvironment()
                }
            }

            Section("Phone Controls") {
                Toggle("Serve button interface on local network", isOn: webServerEnabled)
                    .accessibilityIdentifier("web-server-toggle")
                LabeledContent("Port") {
                    TextField("Port", value: webServerPort, format: .number.grouping(.never))
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                        .disabled(!model.configuration.settings.webServerEnabled)
                        .accessibilityIdentifier("web-server-port")
                }
                if let url = model.webServerURL {
                    LabeledContent("Phone URL") {
                        Text(url)
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(model.webServerStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Anyone who can reach this address can run your configured button actions. Keep it off on untrusted networks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var brightness: Binding<Double> {
        Binding(
            get: { Double(lightingSettings.wrappedValue.brightness) },
            set: {
                var settings = lightingSettings.wrappedValue
                settings.brightness = Int($0)
                lightingSettings.wrappedValue = settings
            }
        )
    }

    private var lightingSettings: Binding<DeckSettings> {
        if model.isEditor {
            return Binding(get: { model.editorLightingSettings }, set: { model.stageEditorLighting($0) })
        }
        return $model.configuration.settings
    }

    private var screenOffSelection: Binding<Double?> {
        Binding(
            get: { model.configuration.settings.screenOffAfterSeconds },
            set: { newValue in
                guard model.configuration.settings.screenOffAfterSeconds != newValue else { return }
                model.configuration.settings.screenOffAfterSeconds = newValue
            }
        )
    }

    private var webServerEnabled: Binding<Bool> {
        Binding(
            get: { model.configuration.settings.webServerEnabled },
            set: { enabled in
                guard model.configuration.settings.webServerEnabled != enabled else { return }
                model.configuration.settings.webServerEnabled = enabled
            }
        )
    }

    private var webServerPort: Binding<Int> {
        Binding(
            get: { model.configuration.settings.webServerPort },
            set: { port in
                guard model.configuration.settings.webServerPort != port else { return }
                model.configuration.settings.webServerPort = port
            }
        )
    }

    /// The preset intervals, plus whatever custom value a hand-edited
    /// configuration may carry so the picker never shows an empty selection.
    private var screenOffOptions: [Double?] {
        var options: [Double?] = [nil, 60, 300, 600, 1800, 3600]
        if let current = model.configuration.settings.screenOffAfterSeconds,
           !options.contains(current) {
            options.append(current)
            options.sort { ($0 ?? -1) < ($1 ?? -1) }
        }
        return options
    }

    private func screenOffLabel(for seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return "Never" }
        if seconds < 60 { return "\(Int(seconds)) seconds" }
        let minutes = seconds / 60
        if minutes < 60 {
            let value = Int(minutes.rounded())
            return value == 1 ? "1 minute" : "\(value) minutes"
        }
        let hours = Int((minutes / 60).rounded())
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }
}

private struct EditorPermissionSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmBuiltIns = false
    @State private var confirmShortcuts = false

    var body: some View {
        Section("Physical Deck Access") {
            Toggle("Allow built-in controls while locked", isOn: Binding(get: { model.editorPermissions.lockedBuiltIns }, set: {
                if $0 { confirmBuiltIns = true }
                else { model.changeEditorPermissions(builtIns: false) }
            }))
            .alert("Remember locked built-in access?", isPresented: $confirmBuiltIns) {
                Button("Allow Built-in Controls") { model.changeEditorPermissions(builtIns: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Anyone at the deck can change pages, sleep or wake the deck, and change volume or mute while this Mac is locked or unlock cannot be confirmed. This setting is remembered on this Mac.")
            }
            Toggle("Allow Shortcuts while locked", isOn: Binding(get: { model.editorPermissions.lockedShortcuts }, set: {
                if $0 { confirmShortcuts = true }
                else { model.changeEditorPermissions(shortcuts: false) }
            }))
            .alert("Remember locked Shortcut access?", isPresented: $confirmShortcuts) {
                Button("Allow Shortcuts", role: .destructive) { model.changeEditorPermissions(shortcuts: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Anyone at the deck can run locally assigned Shortcuts while this Mac is locked or unlock cannot be confirmed. Shortcuts can change after assignment and can run scripts, open apps or access the network. This setting is remembered on this Mac.")
            }
            Text("If StreamDock can’t confirm unlock, built-in presses pause unless allowed here. Shortcuts always require their own permission. Turn off either setting to revoke it without disconnecting.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

@available(macOS 15, *)
struct EditorLogin: View {
    @EnvironmentObject private var model: AppModel
    @State private var record = Self.saved
    @State private var status = SMAppService.mainApp.status
    @State private var failure: String?

    private static let bundleID = "com.nabblab.StreamDock"
    private static let key = "EditorBuiltInsLoginV1"

    private static var installedPath: String? {
        guard Bundle.main.bundleIdentifier == bundleID else { return nil }
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let parent = bundle.deletingLastPathComponent().path
        guard bundle.pathExtension == "app", parent == "/Applications" || parent == homeApps.path else { return nil }
        return bundle.path
    }

    private static var saved: String? {
        guard Bundle.main.bundleIdentifier == bundleID else { return nil }
        return UserDefaults.standard.persistentDomain(forName: bundleID)?[key] as? String
    }

    private static var eligibleConsole: Bool { EditorPolicy.localBuiltIns.currentAccess() }

    static func startupPolicy(environment: [String: String], hasSavedLayout: Bool, permissions: EditorPolicy) -> EditorPolicy? {
        guard let path = installedPath, saved == path else { return nil }
        return EditorLoginPolicy.connection(installedPath: path, consentPath: saved,
            serviceEnabled: SMAppService.mainApp.status == .enabled, hasSavedLayout: hasSavedLayout,
            eligibleConsole: eligibleConsole, startupOverride: environment.keys.contains { $0.hasPrefix("STREAMDOCK_") },
            permissions: permissions)
    }

    private var pendingRemoval: String? { Self.installedPath.map { $0 + "/pending-removal" } }
    private var optedIn: Bool { Self.installedPath != nil && record == Self.installedPath }
    private var needsRemoval: Bool { pendingRemoval != nil && record == pendingRemoval }
    private var available: Bool { status == .notRegistered || status == .notFound }

    private var detail: String {
        if needsRemoval { return "Off. Retry removing the macOS login item." }
        if Self.installedPath == nil { return "Available when StreamDock is installed in Applications." }
        if optedIn && status == .requiresApproval { return "Approval required in System Settings → General → Login Items." }
        if optedIn && status != .enabled { return "Off in macOS. Turn this off before enabling it again." }
        if !optedIn && (record != nil || !available) { return "Check Login Items for an existing StreamDock entry." }
        if !optedIn && !model.canEnableLogin { return "Save a supported deck layout first." }
        return "Starts in the menu bar and connects the saved deck at a local login. Physical actions follow your separate Deck permissions."
    }

    var body: some View {
        Toggle("Launch at Login", isOn: Binding(get: { optedIn }, set: change))
            .disabled(!optedIn && !(Self.installedPath != nil && record == nil && available && model.canEnableLogin))
            .onAppear { refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        Text(detail).foregroundStyle(.secondary)
        if let failure { Text(failure).foregroundStyle(.red) }
        if needsRemoval { Button("Retry Removal") { change(false) } }
        if status == .requiresApproval || (!optedIn && !available) {
            Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    private func refresh() {
        status = SMAppService.mainApp.status
        record = Self.saved
    }

    private func change(_ enabled: Bool) {
        refresh()
        failure = nil
        guard let path = Self.installedPath, let pendingRemoval else { return }
        let service = SMAppService.mainApp
        let defaults = UserDefaults.standard
        defer { refresh() }
        do {
            if enabled {
                guard record == nil, available, model.canEnableLogin, Self.eligibleConsole else {
                    failure = "Couldn’t enable startup. Check the saved layout and your macOS login settings."
                    return
                }
                try service.register()
                if service.status == .enabled || service.status == .requiresApproval {
                    defaults.set(path, forKey: Self.key)
                } else {
                    defaults.set(pendingRemoval, forKey: Self.key)
                    failure = "macOS didn’t enable the login item."
                }
            } else {
                guard optedIn || needsRemoval else { return }
                defaults.set(pendingRemoval, forKey: Self.key)
                model.stopLoginConnection()
                if service.status != .notRegistered { try service.unregister() }
                defaults.removeObject(forKey: Self.key)
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}

@MainActor
private final class SettingsModel: ObservableObject {
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
}

struct TrialLogin: View {
    let fixture: LocalTrial.Fixture
    let ready: Bool
    @State private var status = SMAppService.mainApp.status
    @State private var record = Self.saved
    @State private var failure: String?

    private static let key = "LocalTrialLoginV1"

    // Read only the persisted app domain, excluding argument and registration defaults.
    private static var saved: [String: String]? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        return UserDefaults.standard.persistentDomain(forName: id)?[key] as? [String: String]
    }

    static func startup(_ environment: [String: String]) -> [String: String]? {
        guard #available(macOS 15, *) else { return nil }
        return LocalTrial.workspace?.loginEnvironment(environment: environment, consent: saved,
                                                     serviceEnabled: SMAppService.mainApp.status == .enabled)
    }

    private var pendingRemoval: [String: String] {
        var value = fixture.loginIdentity
        value["remove"] = "true"
        return value
    }

    private var optedIn: Bool { record == fixture.loginIdentity }
    private var canRegister: Bool {
        ready && record == nil && LocalTrial.canRequestLoginRegistration(status: status)
    }

    private var detail: String {
        if record == pendingRemoval { return "Off. Retry removal of the login item." }
        guard optedIn else {
            if record != nil || !LocalTrial.canRequestLoginRegistration(status: status) {
                return "Off. Check existing login items or another copy of StreamDock."
            }
            return ready ? "Off" : "Off. Restore the layout and relaunch to enable."
        }
        switch status {
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval required in System Settings → General → Login Items."
        default: return "Off in macOS. Turn off here to clear consent before retrying."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Launch at Login", isOn: Binding(get: { optedIn }, set: change))
                .disabled(!optedIn && !canRegister)
            Text(detail).foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.red) }
            if record == pendingRemoval {
                Button("Retry Removal") { change(false) }
            }
            if status == .requiresApproval || (status == .enabled && !optedIn) {
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        status = SMAppService.mainApp.status
        record = Self.saved
    }

    private func change(_ enabled: Bool) {
        refresh()
        failure = nil
        guard LocalTrial.workspace?.loginIdentity == fixture.loginIdentity else { return }
        let service = SMAppService.mainApp
        let defaults = UserDefaults.standard
        defer { refresh() }
        do {
            if enabled {
                guard canRegister, DeckSession.current(localTrial: true) == .trialConsole else {
                    failure = "Cannot enable. Check console login and Login Items."
                    return
                }
                // Record ownership without granting launch consent until confirmed.
                defaults.set(pendingRemoval, forKey: Self.key)
                do {
                    try service.register()
                    if service.status == .enabled || service.status == .requiresApproval {
                        defaults.set(fixture.loginIdentity, forKey: Self.key)
                    } else {
                        failure = "macOS did not enable the login item."
                        if LocalTrial.canRequestLoginRegistration(status: service.status) {
                            defaults.removeObject(forKey: Self.key)
                        }
                    }
                } catch {
                    // A failed register call does not establish ownership of any item.
                    defaults.removeObject(forKey: Self.key)
                    failure = error.localizedDescription
                }
            } else {
                guard optedIn || record == pendingRemoval else { return }
                // Revoke before unregistering. Keep ownership for a retry on failure.
                defaults.set(pendingRemoval, forKey: Self.key)
                if service.status != .notRegistered { try service.unregister() }
                defaults.removeObject(forKey: Self.key)
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}
