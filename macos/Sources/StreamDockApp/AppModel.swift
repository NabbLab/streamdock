import AppKit
import Combine
import StreamDockCore
import SwiftUI

enum SettingsPane { case deck, startup }

struct ActiveActionStatus: Identifiable, Equatable {
    let id: UUID
    let label: String
    let startedAt: Date
    let endsAt: Date?

    func detail(now: Date = Date()) -> String {
        guard let endsAt else { return "On" }
        let remaining = max(0, Int(endsAt.timeIntervalSince(now).rounded(.up)))
        let hours = remaining / 3600
        let minutes = (remaining % 3600) / 60
        let seconds = remaining % 60
        let value = hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
        return "\(value) remaining"
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var configuration: DeckConfiguration
    @Published var selectedPageID: UUID?
    @Published var selectedPosition: Int?
    @Published var settingsPane: SettingsPane = .deck
    // Keep resolved Shortcut IDs, which are absent from the serialized layout.
    @Published private var savedConfiguration = DeckConfiguration()
    var profile: DeviceProfile? { configuration.settings.profile }
    var isDirty: Bool { configuration != savedConfiguration }

    @Published var executionResult: ExecutionResult?
    @Published var executionError: String?
    /// Keys with an execution in flight, whatever started it: the inspector's
    /// test run, a hardware press, the control socket, or the web interface.
    /// A repeat press of a key already in here is ignored, so the executor's
    /// `alreadyRunning` error never reaches the UI as an alert.
    @Published private(set) var runningKeyIDs: Set<UUID> = []
    @Published var deviceStatus = "Native device runtime starting"
    @Published var legacyAgentInstalled = false
    @Published var secrets: [SecretItem] = []
    @Published var isShowingSecrets = false
    @Published var secretsError: String?
    @Published private(set) var webServerStatus = "Phone controls disabled"
    @Published private(set) var activeActions: [UUID: ActiveActionStatus] = [:]

    let configurationURL: URL
    private let store = ConfigurationStore()
    private let executor: ActionExecutor
    private let runtime = DeckRuntimeController()
    var editorCatalog: ShortcutLibrary { runtime.editorCatalog }
    let isEditor: Bool
    @Published private(set) var editorLoadFailed = false
    @Published private(set) var connectionPolicy: EditorPolicy?
    @Published private(set) var editorPermissions: EditorPolicy = .strict
    private let editorLightingBatch = EditorLightingBatch()
    private var editorLayoutBytes: Data?
    @Published private var pendingEditorLighting: DeckSettings?
    @Published private(set) var lightingSaveError: String?
    var editorLightingSettings: DeckSettings { pendingEditorLighting ?? savedConfiguration.settings }
    private var editorPermissionStore: EditorPermissionStore? {
        guard let domain = Bundle.main.bundleIdentifier else { return nil }
        return EditorPermissionStore(domain: domain, path: Bundle.main.bundleURL.resolvingSymlinksInPath().path)
    }
    var connectionRequested: Bool { connectionPolicy != nil }
    let isHardwareDiagnostic: Bool
    let isShortcutPreview: Bool
    let isLive: Bool
    let isLocalTrial: Bool
    let isBackgroundTrial: Bool
    private(set) var isBackgroundLogin = false
    private var loginConnectionActive = false
    var trialReady: Bool { isLocalTrial && !isHardwareDiagnostic }
    private lazy var secretsStore = SecretsStore()
    private var controlServer: ControlServer?
    private var webControlServer: WebControlServer?
    private var importedFrom: URL?
    private var terminationObserver: NSObjectProtocol?
    private var actionTimers: [UUID: Task<Void, Never>] = [:]
    private var stoppingManagedActions: Set<UUID> = []

    init() {
        // UI tests point the app at a scratch config and disable everything
        // that touches shared machine state (HID device, control socket,
        // Keychain-backed secrets) so runs are hermetic and prompt-free.
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
        let login = TrialLogin.startup(environment)
        let mode = StartupMode.resolve(login ?? environment)
        #else
        let login: [String: String]? = nil
        let mode = StartupMode.resolve(environment, allowDeveloperModes: false)
        #endif
        isEditor = mode == .editor
        #if DEBUG
        isShortcutPreview = mode == .preview
        #else
        isShortcutPreview = false
        #endif
        isBackgroundTrial = login != nil
        isLocalTrial = mode == .trial
        if isEditor {
            isLive = false
            isHardwareDiagnostic = false
            executor = ActionExecutor(loginShellPath: "", baseEnvironment: [:])
            configurationURL = ConfigurationStore.editorURL
            do {
                let snapshot = try store.editorSnapshot(from: configurationURL)
                configuration = ShortcutBindings(layout: configurationURL).restore(snapshot.layout)
                editorLayoutBytes = snapshot.bytes
            } catch {
                configuration = .init()
                editorLoadFailed = true
                executionError = "Repair editor.yaml and relaunch. " + error.localizedDescription
            }
            savedConfiguration = configuration
            selectedPageID = configuration.pages.first?.id
            deviceStatus = editorLoadFailed ? "Offline · layout unreadable" : "Offline"
            editorPermissions = editorPermissionStore?.load() ?? .strict
            runtime.onStatusChange = { [weak self] status in self?.deviceStatus = status }
            runtime.onEditorAccessLost = { [weak self] in
                self?.connectionPolicy = nil
                self?.loginConnectionActive = false
            }
            observeTermination()
            if #available(macOS 15, *),
               let policy = EditorLogin.startupPolicy(environment: environment, hasSavedLayout: canEnableLogin,
                                                      permissions: editorPermissions) {
                isBackgroundLogin = true
                loginConnectionActive = true
                toggleConnection(policy: policy)
            }
            return
        }
        if isShortcutPreview || mode == .blocked || mode == .preview {
            isHardwareDiagnostic = true
            isLive = false
            executor = ActionExecutor(baseEnvironment: [:])
            configurationURL = URL(fileURLWithPath: "/dev/null")
            configuration = .init()
            deviceStatus = isShortcutPreview ? "Shortcut preview · no device or actions" : "Invalid startup options · disabled"
            return
        }
        if isLocalTrial {
            isLive = false
            executor = ActionExecutor(baseEnvironment: [:])
            guard DeckSession.current(localTrial: true) == .trialConsole,
                  let file = LocalTrial.workspace,
                  var fixture = try? file.load(environment: login ?? environment) else {
                isHardwareDiagnostic = true
                configurationURL = URL(fileURLWithPath: "/dev/null")
                configuration = .init()
                savedConfiguration = configuration
                deviceStatus = "Trial stopped. Check console login and missing or invalid workspace YAML. Repair and relaunch."
                return
            }
            isHardwareDiagnostic = false
            let url = file.url
            configurationURL = url
            if fixture.settings.resourceRoot == nil {
                fixture.settings.resourceRoot = url.deletingLastPathComponent().path
            }
            configuration = ShortcutBindings(layout: url).restore(fixture)
            savedConfiguration = configuration
            selectedPageID = configuration.pages.first?.id
            runtime.onStatusChange = { [weak self] status in self?.deviceStatus = status }
            runtime.start(configuration: configuration, localTrial: true)
            ShortcutLibrary.localTrial.prepareSavedBindings(in: configuration)
            observeTermination()
            return
        }
        legacyAgentInstalled = FileManager.default.fileExists(
            atPath: NSString(string: "~/Library/LaunchAgents/com.streamdock.run.plist").expandingTildeInPath
        )
        let isUITesting = mode == .fixture
        let requestedLive = mode == .live
        let liveCanStart = requestedLive && DeckSession.current() == .unlocked
        isHardwareDiagnostic = !isUITesting && (
            !liveCanStart
        )
        isLive = !isHardwareDiagnostic && !isUITesting
        if !isLive {
            executor = ActionExecutor(baseEnvironment: [:])
        } else {
            executor = ActionExecutor()
        }
        if isHardwareDiagnostic {
            let path = environment["STREAMDOCK_CONFIG_PATH"] ?? ""
            configurationURL = URL(fileURLWithPath: path.isEmpty ? "/dev/null" : path)
            configuration = .init()
            savedConfiguration = configuration
            if requestedLive {
                deviceStatus = "Live mode blocked: unlocked session not confirmed"
                return
            }
            deviceStatus = mode == .blocked ? "Startup options rejected · offline" : "Diagnostic fixture rejected; HID not started"
            guard mode == .diagnostic, path.hasPrefix("/"),
                  let fixture = try? store.load(from: configurationURL),
                  fixture.settings.environmentFile == nil,
                  !fixture.settings.webServerEnabled,
                  fixture.settings.screenOffAfterSeconds == nil,
                  !fixture.settings.clearOnExit,
                  fixture.settings.resourceRoot == configurationURL.deletingLastPathComponent().path,
                  fixture.pages.count == 1, let page = fixture.pages.first,
                  page.keys.count == 1, let key = page.keys.first,
                  key.position == 0, key.trigger == .none, key.image == "diagnostic.png"
            else { return }
            configuration = fixture
            savedConfiguration = configuration
            selectedPageID = page.id
            runtime.onStatusChange = { [weak self] status in self?.deviceStatus = status }
            runtime.start(configuration: configuration, hardwareDiagnostic: true)
            observeTermination()
            return
        }
        if let overridePath = environment["STREAMDOCK_CONFIG_PATH"], !overridePath.isEmpty {
            configurationURL = URL(fileURLWithPath: overridePath)
            do {
                configuration = try store.load(from: configurationURL)
            } catch {
                configuration = .init()
                executionError = error.localizedDescription
            }
        } else {
            do {
                let initial = try store.loadInitial()
                configuration = initial.configuration
                importedFrom = initial.source
            } catch {
                configuration = .init()
                executionError = error.localizedDescription
            }
            configurationURL = ConfigurationStore.defaultConfigurationURL
        }
        selectedPageID = configuration.pages.first?.id
        configureEnvironmentFile()
        if !isUITesting && (importedFrom == nil || importedFrom == configurationURL) {
            configuration = ShortcutBindings(layout: configurationURL).restore(configuration)
        }
        savedConfiguration = configuration
        guard !isUITesting else { return }
        executor.cleanupStaleManagedProcesses()
        loadSecrets()
        runtime.onStatusChange = { [weak self] status in self?.deviceStatus = status }
        runtime.onExecutableAction = { [weak self] key in
            // Hardware presses start a fresh chain: children see depth 1.
            self?.runAction(key, pageName: self?.runtime.activePageName, origin: .physical, depth: 0)
        }
        runtime.start(configuration: configuration)
        setUpControlServer()
        configureWebControlServer()
        observeTermination()
    }

    private func observeTermination() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controlServer?.stop()
                self?.webControlServer?.stop()
                self?.runtime.stop()
                self?.editorLightingBatch.flush()
                self?.executor.cancelAll()
            }
        }
    }

    var selectedPage: DeckPage? {
        guard let selectedPageID else { return nil }
        return configuration.pages.first(where: { $0.id == selectedPageID })
    }

    var selectedKey: KeyConfiguration? {
        get {
            guard let pageID = selectedPageID, let position = selectedPosition,
                  let page = configuration.pages.first(where: { $0.id == pageID }) else { return nil }
            return page.keys.first(where: { $0.position == position })
        }
        set {
            guard let pageID = selectedPageID, let position = selectedPosition,
                  let pageIndex = configuration.pages.firstIndex(where: { $0.id == pageID }) else { return }
            if let keyIndex = configuration.pages[pageIndex].keys.firstIndex(where: { $0.position == position }) {
                if let newValue {
                    // Inspector controls (notably the color picker) echo the
                    // current value back on appear; only a real change dirties.
                    guard configuration.pages[pageIndex].keys[keyIndex] != newValue else { return }
                    configuration.pages[pageIndex].keys[keyIndex] = newValue
                } else {
                    configuration.pages[pageIndex].keys.remove(at: keyIndex)
                }
            } else if let newValue {
                configuration.pages[pageIndex].keys.append(newValue)
            } else {
                return
            }
        }
    }

    func select(position: Int) {
        selectedPosition = position
        if selectedKey == nil, profile?.control(at: position) == nil {
            selectedKey = KeyConfiguration(position: position)
        }
    }

    func key(at position: Int) -> KeyConfiguration? {
        selectedPage?.keys.first(where: { $0.position == position })
    }

    func bindingForSelectedKey() -> Binding<KeyConfiguration>? {
        guard selectedKey != nil else { return nil }
        return Binding(
            get: { self.selectedKey ?? KeyConfiguration(position: self.selectedPosition ?? 0) },
            set: { self.selectedKey = $0 }
        )
    }

    func addPage() {
        let page = DeckPage(name: "Page \(configuration.pages.count + 1)")
        configuration.pages.append(page)
        selectedPageID = page.id
        selectedPosition = nil
    }

    func deletePage(id: UUID) {
        guard configuration.pages.count > 1,
              let index = configuration.pages.firstIndex(where: { $0.id == id }) else { return }
        configuration.pages.remove(at: index)
        if selectedPageID == id {
            selectedPageID = configuration.pages[min(index, configuration.pages.count - 1)].id
            selectedPosition = nil
        }
    }

    /// Moves (or swaps) keys on the selected page in response to a drag in the
    /// deck editor. Selection follows the moved key so the inspector keeps
    /// showing whatever the user dragged.
    func moveKey(from: Int, to: Int) {
        guard let selectedPageID,
              let pageIndex = configuration.pages.firstIndex(where: { $0.id == selectedPageID })
        else { return }
        let before = configuration.pages[pageIndex]
        var page = before
        page.moveKey(from: from, to: to, slotCount: profile?.displayPositions.count ?? 0)
        guard page != before else { return }
        let destinationWasOccupied = before.keys.contains { $0.position == to }
        configuration.pages[pageIndex] = page
        if selectedPosition == from {
            selectedPosition = to
        } else if selectedPosition == to, destinationWasOccupied {
            selectedPosition = from
        }
    }

    /// Removes the key at `position` on the selected page. Clears the
    /// selection when it pointed at the removed key so the inspector shows
    /// the placeholder instead of recreating a blank key.
    func deleteKey(at position: Int) {
        guard let selectedPageID,
              let pageIndex = configuration.pages.firstIndex(where: { $0.id == selectedPageID }),
              let keyIndex = configuration.pages[pageIndex].keys.firstIndex(where: { $0.position == position })
        else { return }
        configuration.pages[pageIndex].keys.remove(at: keyIndex)
        if selectedPosition == position { selectedPosition = nil }
    }

    func deleteSelectedKey() {
        guard let selectedPosition else { return }
        deleteKey(at: selectedPosition)
    }

    func discardChanges() {
        guard isDirty else { return }
        configuration = savedConfiguration
        if selectedPage == nil {
            selectedPageID = configuration.pages.first?.id
            selectedPosition = nil
        } else if selectedKey == nil || profile == nil {
            selectedPosition = nil
        }
    }

    var canImportLayout: Bool { isEditor && !connectionRequested && !isDirty && pendingEditorLighting == nil }

    func previewLayout(_ source: URL) throws -> LayoutImport.Preview {
        guard canImportLayout else { throw LayoutImport.ImportError.destinationChanged }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        return try LayoutImport.prepare(source: source, destination: configurationURL)
    }

    func importLayout(_ preview: LayoutImport.Preview) {
        guard canImportLayout else {
            executionError = "Disconnect and save or discard your edits before importing a layout."
            return
        }
        do {
            editorLayoutBytes = try preview.commitWithSnapshot().bytes
            configuration = preview.configuration
            savedConfiguration = preview.configuration
            selectedPageID = configuration.pages.first?.id
            selectedPosition = nil
            editorLoadFailed = false
            lightingSaveError = nil
            deviceStatus = "Offline"
        } catch {
            executionError = error.localizedDescription
        }
    }

    var canEnableLogin: Bool {
        isEditor && !editorLoadFailed && savedConfiguration.settings.profile != nil && !isDirty
            && (try? configurationURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    func stopLoginConnection() {
        if loginConnectionActive && connectionRequested { toggleConnection() }
    }

    func changeEditorPermissions(builtIns: Bool? = nil, shortcuts: Bool? = nil) {
        guard isEditor else { return }
        let requested = EditorPolicy(lockedBuiltIns: builtIns ?? editorPermissions.lockedBuiltIns,
                                     lockedShortcuts: shortcuts ?? editorPermissions.lockedShortcuts)
        guard requested != editorPermissions else { return }
        let granting = (requested.lockedBuiltIns && !editorPermissions.lockedBuiltIns)
            || (requested.lockedShortcuts && !editorPermissions.lockedShortcuts)
        guard !granting || EditorPolicy.localBuiltIns.currentAccess() else {
            executionError = "To allow locked actions, use StreamDock from this account’s local Mac session."
            return
        }
        runtime.replaceEditorPolicy {
            guard editorPermissionStore?.save(requested) == true else {
                _ = editorPermissionStore?.save(.strict)
                editorPermissions = .strict
                if connectionRequested { connectionPolicy = .strict }
                executionError = "Couldn’t save deck permissions. Locked actions are off for this session."
                return .strict
            }
            editorPermissions = requested
            if connectionRequested { connectionPolicy = requested }
            return requested
        }
        prepareEditorShortcuts()
    }

    private func prepareEditorShortcuts() {
        guard connectionPolicy?.lockedShortcuts == true else { return }
        runtime.editorCatalog.prepareSavedBindings(in: savedConfiguration)
    }

    func stageEditorLighting(_ settings: DeckSettings) {
        guard isEditor, !editorLoadFailed, settings != editorLightingSettings else { return }
        pendingEditorLighting = settings
        lightingSaveError = nil
        editorLightingBatch.stage(settings) { [weak self] in self?.persistEditorLighting($0) }
    }

    private func persistEditorLighting(_ settings: DeckSettings) {
        defer { pendingEditorLighting = nil }
        guard settings != savedConfiguration.settings else { return }
        do {
            let result = try store.saveEditorLighting(settings, applied: savedConfiguration, draft: configuration,
                                                      previousBytes: editorLayoutBytes, to: configurationURL)
            editorLayoutBytes = result.bytes
            savedConfiguration = result.applied
            configuration = result.draft
            if connectionRequested { runtime.updateEditorLighting(result.applied.settings) }
        } catch {
            lightingSaveError = "Lighting wasn’t saved. \(error.localizedDescription)"
        }
    }

    func toggleConnection(policy: EditorPolicy? = nil) {
        guard isEditor, !editorLoadFailed else { return }
        if connectionRequested {
            loginConnectionActive = false
            connectionPolicy = nil
            runtime.stop()
            deviceStatus = "Offline"
            return
        }
        guard savedConfiguration.settings.profile != nil, !isDirty else {
            deviceStatus = "Save a supported model first"
            return
        }
        let applied = policy ?? editorPermissions
        connectionPolicy = applied
        runtime.startEditor(configuration: savedConfiguration, policy: applied)
        prepareEditorShortcuts()
    }

    func save() {
        guard !editorLoadFailed, !isHardwareDiagnostic, !isLive || DeckSession.current().permits(.inspector) else { return }
        editorLightingBatch.flush()
        if isLocalTrial {
            guard trialReady, DeckSession.current(localTrial: true) == .trialConsole,
                  LocalTrial.accepts(configuration) else { return }
        }
        do {
            if isEditor || isLive || trialReady {
                configuration = try ShortcutBindings(layout: configurationURL).save(configuration) {
                    if trialReady {
                        guard let file = LocalTrial.workspace else { throw CocoaError(.fileWriteInvalidFileName) }
                        try file.save($0, to: configurationURL)
                    } else if isEditor {
                        editorLayoutBytes = try store.saveEditor($0, previousBytes: editorLayoutBytes, to: configurationURL)
                    } else { try store.save($0, to: configurationURL) }
                }
            } else {
                try store.save(configuration, to: configurationURL)
                configuration = configuration.upgraded()
            }
            let changedModel = savedConfiguration.settings.deviceModel != configuration.settings.deviceModel
            savedConfiguration = configuration
            if isEditor {
                if connectionRequested {
                    if changedModel { toggleConnection() }
                    else {
                        runtime.update(configuration: savedConfiguration)
                        prepareEditorShortcuts()
                    }
                }
                return
            }
            importedFrom = nil
            if trialReady {
                runtime.update(configuration: configuration)
                return
            }
            configureEnvironmentFile()
            guard isLive else { return }
            runtime.update(configuration: configuration)
            configureWebControlServer()
        } catch {
            present(error)
        }
    }

    var isSelectedKeyRunning: Bool {
        guard let id = selectedKey?.id else { return false }
        return runningKeyIDs.contains(id)
    }

    func runSelectedAction() {
        guard isLive else { return }
        guard let key = selectedKey, DeckSession.current().permits(.inspector, key: key), !runningKeyIDs.contains(key.id) else { return }
        runningKeyIDs.insert(key.id)
        executionError = nil
        executionResult = nil
        let context = KeyExecutionContext(
            keyPosition: key.position,
            pageName: selectedPage?.name,
            pressDepth: 0
        )
        Task {
            do {
                guard DeckSession.current().permits(.inspector, key: key) else {
                    runningKeyIDs.remove(key.id)
                    return
                }
                executionResult = try await executor.execute(key.trigger, keyID: key.id, context: context) {
                    DeckSession.current().permits(.inspector, key: key)
                }
            } catch {
                report(executionFailure: error)
            }
            runningKeyIDs.remove(key.id)
        }
    }

    func stopSelectedAction() {
        guard let key = selectedKey else { return }
        executor.cancel(keyID: key.id)
    }

    func refreshExecutionEnvironment() {
        guard isLive else { return }
        executor.refreshEnvironment()
        configureEnvironmentFile()
    }

    /// Runs a key press. Returns false when the press was ignored because the
    /// key is still running and the action does not allow concurrent runs —
    /// pressing a busy key is a no-op, not an error worth interrupting for.
    @discardableResult
    private func runAction(_ key: KeyConfiguration, pageName: String?, origin: PressOrigin, depth: Int) -> Bool {
        let options = key.trigger.executionOptions
        let behavior = options?.behavior ?? .runOnce
        if behavior != .runOnce, activeActions[key.id] != nil {
            stopActiveAction(key.id)
            return true
        }
        guard options?.allowConcurrent == true || !runningKeyIDs.contains(key.id) else { return false }
        let context = KeyExecutionContext(keyPosition: key.position, pageName: pageName, pressDepth: depth)
        if behavior != .runOnce {
            let duration = key.trigger.executionOptions?.durationSeconds ?? 3600
            let status = ActiveActionStatus(
                id: key.id,
                label: key.label.isEmpty ? "Key \(key.position + 1)" : key.label,
                startedAt: Date(),
                endsAt: behavior == .timed ? Date().addingTimeInterval(max(1, duration)) : nil
            )
            setActiveAction(status)
            if behavior == .timed {
                actionTimers[key.id] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(1, duration)))
                    guard !Task.isCancelled else { return }
                    self?.stopActiveAction(key.id)
                }
            }
        }
        runningKeyIDs.insert(key.id)
        Task {
            do {
                guard DeckSession.current().permits(origin, key: key) else {
                    runningKeyIDs.remove(key.id)
                    clearActiveAction(key.id)
                    return
                }
                let result = try await executor.execute(key.trigger, keyID: key.id, context: context) {
                    DeckSession.current().permits(origin, key: key)
                }
                executionResult = result
                let wasExpectedStop = stoppingManagedActions.remove(key.id) != nil
                if !result.succeeded, !wasExpectedStop {
                    executionError = "\(key.label.isEmpty ? "Key \(key.position + 1)" : key.label) exited with status \(result.exitCode)."
                }
            } catch {
                let wasExpectedStop = stoppingManagedActions.remove(key.id) != nil
                if !wasExpectedStop { report(executionFailure: error) }
            }
            runningKeyIDs.remove(key.id)
            if behavior != .runOnce { clearActiveAction(key.id) }
        }
        return true
    }

    /// A press that lost the race with an identical one in flight is not a
    /// failure the user needs to dismiss an alert for.
    private func report(executionFailure error: Error) {
        if error is CancellationError { return }
        if let failure = error as? ActionExecutionError, case .alreadyRunning = failure { return }
        executionError = error.localizedDescription
    }

    var sortedActiveActions: [ActiveActionStatus] {
        activeActions.values.sorted { $0.startedAt < $1.startedAt }
    }

    func stopActiveAction(_ keyID: UUID) {
        guard activeActions[keyID] != nil else { return }
        stoppingManagedActions.insert(keyID)
        actionTimers[keyID]?.cancel()
        actionTimers[keyID] = nil
        executor.cancel(keyID: keyID)
    }

    func stopAllActiveActions() {
        for keyID in activeActions.keys { stopActiveAction(keyID) }
    }

    private func setActiveAction(_ status: ActiveActionStatus) {
        activeActions[status.id] = status
        runtime.updateActiveKeyIDs(Set(activeActions.keys))
    }

    private func clearActiveAction(_ keyID: UUID) {
        actionTimers[keyID]?.cancel()
        actionTimers[keyID] = nil
        activeActions[keyID] = nil
        runtime.updateActiveKeyIDs(Set(activeActions.keys))
    }

    // MARK: - Key references (macros)

    /// Hosts the control socket that lets one key's action press other keys,
    /// installs the `streamdock` Python module, and points the executor at
    /// the bundled `streamdock` CLI so actions find both on PATH/PYTHONPATH.
    private func setUpControlServer() {
        let supportURL = ConfigurationStore.applicationSupportURL
        let pythonDirectory = supportURL.appendingPathComponent("python", isDirectory: true)
        do {
            try PythonBridge.install(into: pythonDirectory)
            executor.pythonModuleDirectory = pythonDirectory.path
        } catch {
            // Python macros unavailable; shell macros still work.
        }
        if let executableURL = Bundle.main.executableURL {
            let toolDirectory = executableURL.deletingLastPathComponent()
            let cli = toolDirectory.appendingPathComponent("streamdock")
            if FileManager.default.isExecutableFile(atPath: cli.path) {
                executor.toolDirectory = toolDirectory.path
            }
        }
        let socketURL = supportURL.appendingPathComponent("control.sock")
        let server = ControlServer { [weak self] request in
            guard let self else { return .failure("StreamDock is shutting down") }
            guard DeckSession.current().permits(.ipc) else { return .failure("Denied") }
            return await self.handleControlRequest(request, origin: .ipc)
        }
        do {
            try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
            try server.start(socketPath: socketURL.path)
            executor.controlSocketPath = socketURL.path
            controlServer = server
        } catch {
            // Without the socket, actions simply see no STREAMDOCK_SOCKET.
        }
    }

    private func handleControlRequest(_ request: ControlRequest, origin: PressOrigin) -> ControlResponse {
        guard DeckSession.current().permits(origin) else { return .failure("Denied") }
        switch request.command {
        case ControlCommand.status:
            return ControlResponse(ok: true, detail: deviceStatus)
        case ControlCommand.list:
            let keys = configuration.pages.flatMap { page in
                page.keys
                    .sorted { $0.position < $1.position }
                    .map { ControlKeyInfo(position: $0.position, label: $0.label, page: page.name) }
            }
            return ControlResponse(ok: true, detail: "\(keys.count) keys", keys: keys)
        case ControlCommand.switchPage:
            guard let target = request.page, !target.isEmpty else {
                return .failure("switch-page requires a page name, next, or prev")
            }
            return switchPageViaRuntime(target)
        case ControlCommand.press:
            return handleControlPress(request, origin: origin)
        default:
            return .failure("unknown command: \(request.command)")
        }
    }

    // MARK: - Phone controls

    var webServerURL: String? {
        guard configuration.settings.webServerEnabled,
              (1...65535).contains(configuration.settings.webServerPort) else { return nil }
        let host = WebControlServer.localIPv4Addresses().first ?? ProcessInfo.processInfo.hostName
        return "http://\(host):\(configuration.settings.webServerPort)/"
    }

    private func configureWebControlServer() {
        webControlServer?.stop()
        webControlServer = nil
        guard configuration.settings.webServerEnabled else {
            webServerStatus = "Phone controls disabled"
            return
        }
        let port = configuration.settings.webServerPort
        guard (1...65535).contains(port) else {
            webServerStatus = "Invalid web server port"
            return
        }
        let server = WebControlServer(
            stateProvider: { [weak self] in
                guard let self, DeckSession.current().permits(.web) else {
                    return WebDeckState(activePage: "", pages: [], profile: nil)
                }
                return await self.makeWebDeckState()
            },
            actionHandler: { [weak self] request in
                guard let self else { return .failure("StreamDock is shutting down") }
                guard DeckSession.current().permits(.web) else { return .failure("Denied") }
                return await self.handleControlRequest(request, origin: .web)
            }
        )
        do {
            try server.start(port: port)
            webControlServer = server
            webServerStatus = "Available on your local network"
        } catch {
            webServerStatus = error.localizedDescription
        }
    }

    private func makeWebDeckState() -> WebDeckState {
        guard DeckSession.current().permits(.web), let profile = savedConfiguration.settings.profile else {
            return WebDeckState(activePage: "", pages: [], profile: nil)
        }
        let activePage = runtime.activePageName ?? savedConfiguration.pages.first?.name ?? ""
        let activeIDs = Set(activeActions.keys)
        let pages = savedConfiguration.pages.map { page in
            WebDeckPage(
                name: page.name,
                keys: page.keys
                    .filter { profile.displayPositions.contains($0.position) }
                    .sorted { $0.position < $1.position }
                    .map { key in
                        WebDeckKey(
                            position: key.position,
                            label: key.label,
                            icon: key.icon,
                            color: activeIDs.contains(key.id) ? (key.activeColor ?? key.color) : key.color,
                            isActive: activeIDs.contains(key.id),
                            hasAction: key.trigger != .none && key.trigger.kind != .native && key.trigger.kind != .shortcut
                        )
                    }
            )
        }
        return WebDeckState(activePage: activePage, pages: pages, profile: profile)
    }

    private func handleControlPress(_ request: ControlRequest, origin: PressOrigin) -> ControlResponse {
        guard let reference = request.key, !reference.isEmpty else {
            return .failure("press requires a key position or label")
        }
        guard let match = ControlKeyResolver.resolve(
            reference: reference,
            page: request.page,
            activePage: runtime.activePageName,
            in: savedConfiguration
        ) else {
            let scope = request.page.map { " on page \"\($0)\"" } ?? ""
            return .failure("no key matching \"\(reference)\"\(scope)")
        }
        if origin == .web, savedConfiguration.settings.profile?.displayPositions.contains(match.key.position) != true {
            return .failure("Denied")
        }
        let name = match.key.label.isEmpty ? "key \(match.key.position)" : match.key.label
        guard DeckSession.current().permits(origin, key: match.key) else { return .failure("Denied") }
        switch match.key.trigger {
        case .native, .shortcut:
            return .failure("Physical only")
        case .none:
            return ControlResponse(ok: true, detail: "\(name) has no action")
        case let .switchPage(target):
            return switchPageViaRuntime(target)
        case .sleepDeck:
            runtime.sleepDeck()
            return ControlResponse(ok: true, detail: "deck sleeping")
        case .launchApplication, .shellCommand, .inlineScript, .scriptFile, .caffeinate:
            // Same fire-and-forget path as a hardware press, but the chain
            // depth carries over from the requesting action.
            let pressed = runAction(match.key, pageName: match.page.name, origin: origin, depth: request.depth ?? 0)
            return ControlResponse(
                ok: true,
                detail: pressed ? "pressed \(name) on \(match.page.name)" : "\(name) is still running"
            )
        }
    }

    private func switchPageViaRuntime(_ target: String) -> ControlResponse {
        guard runtime.switchPage(target) else {
            return .failure("unknown page: \(target)")
        }
        return ControlResponse(ok: true, detail: "switched to page \(runtime.activePageName ?? target)")
    }

    private func configureEnvironmentFile() {
        let base = configuration.settings.resourceRoot.map {
            URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath, isDirectory: true)
        } ?? configurationURL.deletingLastPathComponent()
        executor.configureEnvironmentFile(
            path: configuration.settings.environmentFile,
            baseDirectory: base
        )
    }

    func present(_ error: Error) {
        executionError = error.localizedDescription
    }

    func disableLegacyAgent() {
        guard isLive else { return }
        let path = NSString(
            string: "~/Library/LaunchAgents/com.streamdock.run.plist"
        ).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else {
            legacyAgentInstalled = false
            return
        }
        let process = Process()
        process.environment = childEnvironment(ProcessInfo.processInfo.environment)
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["unload", "-w", path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            try FileManager.default.removeItem(atPath: path)
            legacyAgentInstalled = false
            deviceStatus = "Legacy runner disabled · connecting native runtime"
        } catch {
            present(error)
        }
    }

    // MARK: - Secrets

    func loadSecrets() {
        guard isLive else { return }
        do {
            secrets = try secretsStore.load()
            secretsError = nil
        } catch {
            secrets = []
            secretsError = error.localizedDescription
        }
        pushSecretsToExecutor()
    }

    func addSecret() {
        secrets.append(SecretItem())
    }

    func deleteSecret(_ id: UUID) {
        secrets.removeAll { $0.id == id }
    }

    /// Encrypts the current secrets to disk and makes them live for the running
    /// deck. Rows with blank names are dropped and duplicates collapse.
    func commitSecrets() {
        guard isLive else { return }
        do {
            secrets = secretsStore.normalized(secrets)
            try secretsStore.save(secrets)
            secretsError = nil
            pushSecretsToExecutor()
        } catch {
            secretsError = error.localizedDescription
        }
    }

    func importSecrets(from url: URL) {
        guard isLive else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            secretsError = "Could not read \(url.lastPathComponent)."
            return
        }
        let imported = SecretsStore.parseEnvFile(text)
        guard !imported.isEmpty else {
            secretsError = "No KEY=VALUE lines found in \(url.lastPathComponent)."
            return
        }
        // Existing rows keep their position; an imported key updates the matching
        // row in place, otherwise it is appended. `normalized` drops blanks and
        // collapses any remaining duplicates.
        var merged = secrets
        for item in imported {
            if let index = merged.firstIndex(where: { $0.name == item.name }) {
                merged[index].value = item.value
            } else {
                merged.append(item)
            }
        }
        secrets = secretsStore.normalized(merged)
        secretsError = nil
    }

    func exportSecrets(to url: URL) {
        guard isLive else { return }
        let text = secretsStore.envFileText(for: secrets)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            secretsError = nil
        } catch {
            secretsError = error.localizedDescription
        }
    }

    private func pushSecretsToExecutor() {
        var environment: [String: String] = [:]
        for secret in secretsStore.normalized(secrets) {
            environment[secret.name] = secret.value
        }
        executor.setSecrets(environment)
    }
}
