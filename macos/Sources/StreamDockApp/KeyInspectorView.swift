import AppKit
import StreamDockCore
@preconcurrency import SwiftUI
import UniformTypeIdentifiers

struct KeyInspectorView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if model.profile != nil, let binding = model.bindingForSelectedKey() {
                InspectorForm(key: binding)
            } else if let position = model.selectedPosition, let button = model.profile?.control(at: position),
                      model.selectedPage != nil {
                Form {
                    Section("\(button.title) · On Press") {
                        Picker("Action", selection: Binding<KeyTrigger.Kind?>(
                            get: { nil },
                            set: { kind in
                                guard let kind else { return }
                                model.selectedKey = KeyConfiguration(position: position, trigger: .blank(kind))
                            }
                        )) {
                            Text("Default · \(button.defaultTitle)").tag(KeyTrigger.Kind?.none)
                            ForEach(KeyTrigger.Kind.allCases.filter { model.isEditor ? $0.availableInEditor : !model.isLocalTrial || $0.supportsLocalTrial }) { kind in
                                Text(kind.displayName).tag(Optional(kind))
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                ContentUnavailableView(
                    "Select a Key",
                    systemImage: "square.grid.3x2",
                    description: Text("Choose a button on the deck to configure it.")
                )
            }
        }
    }
}

private struct InspectorForm: View {
    @EnvironmentObject private var model: AppModel
    @Binding var key: KeyConfiguration

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let button = model.profile?.control(at: key.position) {
                    Section(button.title) {
                        Button("Restore Default · \(button.defaultTitle)") { model.selectedKey = nil }
                    }
                } else {
                    Section("Appearance") {
                        TextField("Label", text: $key.label)
                        if key.trigger == .native(.mute) {
                            LabeledContent("Icon", value: "Follows mute state")
                        } else {
                            Picker("Icon", selection: $key.icon) {
                                Text(key.trigger.kind == .shortcut ? "Automatic" : "None").tag(String?.none)
                                ForEach(KeyIcon.symbols.sorted(by: { $0.key < $1.key }), id: \.key) { entry in
                                    Label(entry.key.capitalized, systemImage: entry.value)
                                        .tag(Optional(entry.key))
                                }
                            }
                        }
                        ColorRow(colorHex: $key.color)
                        if key.trigger.executionOptions?.behavior != .runOnce {
                            ColorRow(label: "Active Color", colorHex: activeColor)
                        }
                    }
                }

                Section("On Press") {
                    Picker("Action", selection: triggerKind) {
                        ForEach(KeyTrigger.Kind.allCases.filter { model.isEditor ? $0.availableInEditor : !model.isLocalTrial || $0.supportsLocalTrial }) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    if model.isEditor && !key.trigger.kind.availableInEditor {
                        Text("This action is unavailable. Choose a built-in action or Run Shortcut.")
                    } else {
                        ActionEditor(key: $key)
                    }
                }

                if model.profile?.control(at: key.position) == nil {
                    Section {
                        Button("Delete Key", systemImage: "trash", role: .destructive) {
                            model.deleteSelectedKey()
                        }
                        .help("Remove this key from the deck")
                        .accessibilityIdentifier("inspector-delete-key")
                    }
                }
            }
            .formStyle(.grouped)

            if !model.isLocalTrial && !model.isEditor {
                Divider()
                executionPanel
            }
        }
    }

    private var triggerKind: Binding<KeyTrigger.Kind> {
        Binding(
            get: { key.trigger.kind },
            set: { key.allowWhenLocked = false; key.trigger = .blank($0) }
        )
    }

    private var activeColor: Binding<String> {
        Binding(
            get: { key.activeColor ?? "#287a45" },
            set: { key.activeColor = $0 }
        )
    }

    @ViewBuilder
    private var executionPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(model.isSelectedKeyRunning ? "Running…" : "Test Run", systemImage: "play.fill") {
                    model.runSelectedAction()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.isSelectedKeyRunning || !isExecutable)
                if model.isSelectedKeyRunning {
                    Button("Stop", systemImage: "stop.fill") { model.stopSelectedAction() }
                        .keyboardShortcut(".", modifiers: .command)
                }
                Spacer()
                if let result = model.executionResult {
                    Text("Exit \(result.exitCode) · \(result.duration, format: .number.precision(.fractionLength(2)))s")
                        .foregroundStyle(result.succeeded ? .green : .red)
                }
            }
            if let result = model.executionResult,
               !result.standardOutput.isEmpty || !result.standardError.isEmpty {
                ScrollView {
                    Text(result.standardOutput + result.standardError)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 160)
                .padding(8)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(.white)
            }
        }
        .padding(12)
    }

    private var isExecutable: Bool {
        switch key.trigger {
        case .launchApplication, .shellCommand, .inlineScript, .scriptFile, .caffeinate: true
        default: false
        }
    }
}

/// A color picker paired with a monospaced hex field, both backed by the
/// key's `#rrggbb` color string.
private struct ColorRow: View {
    var label = "Color"
    @Binding var colorHex: String
    @State private var draft = ""
    @FocusState private var hexFieldFocused: Bool

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                ColorPicker("Color", selection: pickerColor, supportsOpacity: false)
                    .labelsHidden()
                TextField("Hex color", text: $draft, prompt: Text("#rrggbb"))
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .focused($hexFieldFocused)
                    .onSubmit(commitDraft)
                    .frame(width: 90)
            }
        }
        .onAppear { draft = colorHex }
        .onChange(of: colorHex) { _, newValue in draft = newValue }
        .onChange(of: hexFieldFocused) { _, focused in
            if !focused { commitDraft() }
        }
    }

    /// SwiftUI `Color` view of the stored hex string; writes back as
    /// canonical lowercase `#rrggbb`.
    private var pickerColor: Binding<Color> {
        Binding(
            get: {
                MainActor.assumeIsolated {
                    guard let components = ColorHex.parse(colorHex) else {
                        return Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 1)
                    }
                    return Color(
                        .sRGB,
                        red: components.red,
                        green: components.green,
                        blue: components.blue,
                        opacity: 1
                    )
                }
            },
            set: { newColor in
                MainActor.assumeIsolated {
                    guard let converted = NSColor(newColor).usingColorSpace(.sRGB) else { return }
                    colorHex = ColorHex.format(
                        red: converted.redComponent,
                        green: converted.greenComponent,
                        blue: converted.blueComponent
                    )
                }
            }
        )
    }

    /// Applies the typed hex value if valid (normalizing it); otherwise
    /// restores the field to the stored value without touching the key.
    private func commitDraft() {
        if let components = ColorHex.parse(draft) {
            colorHex = ColorHex.format(
                red: components.red,
                green: components.green,
                blue: components.blue
            )
        }
        draft = colorHex
    }
}

private struct ActionEditor: View {
    @EnvironmentObject private var model: AppModel
    @Binding var key: KeyConfiguration

    var body: some View {
        switch key.trigger {
        case let .shortcut(id):
            ShortcutPicker(key: $key, selection: id, library: model.isEditor ? model.editorCatalog : (model.trialReady ? .localTrial : .shared),
                           canRefresh: model.isEditor || model.isLive || model.trialReady, isTrial: model.trialReady,
                           isEditor: model.isEditor, shortcutsEnabled: model.connectionPolicy?.lockedShortcuts == true)
        case let .native(action):
            Picker("Deck action", selection: Binding(
                get: { action },
                set: { key.allowWhenLocked = false; key.trigger = .native($0) }
            )) {
                ForEach(NativeAction.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if !model.isLocalTrial && !model.isEditor { Toggle("Allow when locked", isOn: $key.allowWhenLocked) }
        case .none:
            Text(model.profile?.control(at: key.position) == nil ? "This key only displays its face." : "Default paging is disabled.")
                .foregroundStyle(.secondary)
        case .sleepDeck:
            Text("Turns off the deck displays until the next key press.")
                .foregroundStyle(.secondary)
        case .launchApplication:
            TextField("Application", text: applicationName)
            HStack {
                Text(applicationPath.wrappedValue.isEmpty ? "Choose an .app bundle" : applicationPath.wrappedValue)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Choose…", action: chooseApplication)
            }
        case .shellCommand:
            Picker("Shell", selection: commandLanguage) {
                ForEach(ScriptLanguage.allCases.filter { $0 != .python && $0 != .appleScript }) { language in
                    Text(language.displayName).tag(language)
                }
            }
            SourceEditorView(text: commandSource, language: commandEffectiveLanguage)
                .frame(minHeight: 190)
            ExecutionOptionsEditor(options: commandOptions)
        case .inlineScript:
            Picker("Language", selection: scriptLanguage) {
                ForEach(ScriptLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
            LabeledContent("Detected") { Text(scriptEffectiveLanguage.displayName) }
            SourceEditorView(text: scriptSource, language: scriptEffectiveLanguage)
                .frame(minHeight: 230)
            ExecutionOptionsEditor(options: scriptOptions)
        case .scriptFile:
            HStack {
                TextField("Script Path", text: filePath)
                Button("Choose…", action: chooseScript)
            }
            Picker("Language", selection: fileLanguage) {
                ForEach(ScriptLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
            TextField("Arguments (one per line)", text: fileArgumentsText, axis: .vertical)
                .lineLimit(2...5)
                .font(.system(.body, design: .monospaced))
            ExecutionOptionsEditor(options: fileOptions)
        case .caffeinate:
            Toggle("Prevent idle system sleep", isOn: caffeinateIdleSleep)
            Toggle("Prevent display sleep", isOn: caffeinateDisplaySleep)
            Text("StreamDock runs macOS /usr/bin/caffeinate directly and stops it when this button is toggled off.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ExecutionOptionsEditor(options: caffeinateOptions)
        case .switchPage:
            TextField("Page name, next, or prev", text: pageTarget)
        }
    }

    private var applicationName: Binding<String> {
        binding(
            get: { if case let .launchApplication(value) = key.trigger { value.name } else { "" } },
            set: {
                guard case var .launchApplication(value) = key.trigger else { return }
                value.name = $0; key.trigger = .launchApplication(value)
            }
        )
    }

    private var applicationPath: Binding<String> {
        binding(
            get: { if case let .launchApplication(value) = key.trigger { value.path ?? "" } else { "" } },
            set: {
                guard case var .launchApplication(value) = key.trigger else { return }
                value.path = $0.isEmpty ? nil : $0; key.trigger = .launchApplication(value)
            }
        )
    }

    private var commandSource: Binding<String> {
        binding(
            get: { if case let .shellCommand(value) = key.trigger { value.source } else { "" } },
            set: {
                guard case var .shellCommand(value) = key.trigger else { return }
                value.source = $0; key.trigger = .shellCommand(value)
            }
        )
    }

    private var commandLanguage: Binding<ScriptLanguage> {
        binding(
            get: { if case let .shellCommand(value) = key.trigger { value.shell } else { .automatic } },
            set: {
                guard case var .shellCommand(value) = key.trigger else { return }
                value.shell = $0; key.trigger = .shellCommand(value)
            }
        )
    }

    private var commandEffectiveLanguage: ScriptLanguage {
        LanguageDetector.effective(requested: commandLanguage.wrappedValue, source: commandSource.wrappedValue)
    }

    private var commandOptions: Binding<ExecutionOptions> {
        binding(
            get: { if case let .shellCommand(value) = key.trigger { value.options } else { .init() } },
            set: {
                guard case var .shellCommand(value) = key.trigger else { return }
                value.options = $0; key.trigger = .shellCommand(value)
            }
        )
    }

    private var scriptSource: Binding<String> {
        binding(
            get: { if case let .inlineScript(value) = key.trigger { value.source } else { "" } },
            set: {
                guard case var .inlineScript(value) = key.trigger else { return }
                value.source = $0; key.trigger = .inlineScript(value)
            }
        )
    }

    private var scriptLanguage: Binding<ScriptLanguage> {
        binding(
            get: { if case let .inlineScript(value) = key.trigger { value.language } else { .automatic } },
            set: {
                guard case var .inlineScript(value) = key.trigger else { return }
                value.language = $0; key.trigger = .inlineScript(value)
            }
        )
    }

    private var scriptEffectiveLanguage: ScriptLanguage {
        LanguageDetector.effective(requested: scriptLanguage.wrappedValue, source: scriptSource.wrappedValue)
    }

    private var scriptOptions: Binding<ExecutionOptions> {
        binding(
            get: { if case let .inlineScript(value) = key.trigger { value.options } else { .init() } },
            set: {
                guard case var .inlineScript(value) = key.trigger else { return }
                value.options = $0; key.trigger = .inlineScript(value)
            }
        )
    }

    private var filePath: Binding<String> {
        binding(
            get: { if case let .scriptFile(value) = key.trigger { value.path } else { "" } },
            set: {
                guard case var .scriptFile(value) = key.trigger else { return }
                value.path = $0; key.trigger = .scriptFile(value)
            }
        )
    }

    private var fileLanguage: Binding<ScriptLanguage> {
        binding(
            get: { if case let .scriptFile(value) = key.trigger { value.language } else { .automatic } },
            set: {
                guard case var .scriptFile(value) = key.trigger else { return }
                value.language = $0; key.trigger = .scriptFile(value)
            }
        )
    }

    private var fileArgumentsText: Binding<String> {
        binding(
            get: { if case let .scriptFile(value) = key.trigger { value.arguments.joined(separator: "\n") } else { "" } },
            set: {
                guard case var .scriptFile(value) = key.trigger else { return }
                value.arguments = $0.split(separator: "\n").map(String.init)
                key.trigger = .scriptFile(value)
            }
        )
    }

    private var fileOptions: Binding<ExecutionOptions> {
        binding(
            get: { if case let .scriptFile(value) = key.trigger { value.options } else { .init() } },
            set: {
                guard case var .scriptFile(value) = key.trigger else { return }
                value.options = $0; key.trigger = .scriptFile(value)
            }
        )
    }

    private var caffeinateIdleSleep: Binding<Bool> {
        binding(
            get: { if case let .caffeinate(value) = key.trigger { value.preventIdleSystemSleep } else { true } },
            set: {
                guard case var .caffeinate(value) = key.trigger else { return }
                value.preventIdleSystemSleep = $0; key.trigger = .caffeinate(value)
            }
        )
    }

    private var caffeinateDisplaySleep: Binding<Bool> {
        binding(
            get: { if case let .caffeinate(value) = key.trigger { value.preventDisplaySleep } else { false } },
            set: {
                guard case var .caffeinate(value) = key.trigger else { return }
                value.preventDisplaySleep = $0; key.trigger = .caffeinate(value)
            }
        )
    }

    private var caffeinateOptions: Binding<ExecutionOptions> {
        binding(
            get: { if case let .caffeinate(value) = key.trigger { value.options } else { .init(behavior: .toggle) } },
            set: {
                guard case var .caffeinate(value) = key.trigger else { return }
                value.options = $0; key.trigger = .caffeinate(value)
            }
        )
    }

    private var pageTarget: Binding<String> {
        binding(
            get: { if case let .switchPage(value) = key.trigger { value } else { "next" } },
            set: { key.trigger = .switchPage($0) }
        )
    }

    private func binding<Value: Sendable>(
        get: @escaping @MainActor @Sendable () -> Value,
        set: @escaping @MainActor @Sendable (Value) -> Void
    ) -> Binding<Value> {
        Binding(
            get: { MainActor.assumeIsolated { get() } },
            set: { value in MainActor.assumeIsolated { set(value) } }
        )
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let applicationBundle = UTType(filenameExtension: "app") {
            panel.allowedContentTypes = [applicationBundle]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var reference = ApplicationReference(name: url.deletingPathExtension().lastPathComponent, path: url.path)
        reference.bundleIdentifier = Bundle(url: url)?.bundleIdentifier
        key.trigger = .launchApplication(reference)
    }

    private func chooseScript() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Script"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              case var .scriptFile(value) = key.trigger else { return }
        value.path = url.path
        key.trigger = .scriptFile(value)
    }
}

private struct ExecutionOptionsEditor: View {
    @Binding var options: ExecutionOptions

    var body: some View {
        Picker("Behavior", selection: $options.behavior) {
            ForEach(ExecutionBehavior.allCases) { behavior in
                Text(behavior.displayName).tag(behavior)
            }
        }
        if options.behavior == .timed {
            Stepper(value: $options.durationSeconds, in: 1...86400, step: 60) {
                LabeledContent("Duration") {
                    Text(formattedDuration(options.durationSeconds))
                        .monospacedDigit()
                }
            }
        }
        DisclosureGroup("Execution Environment") {
            TextField(
                "Working directory (defaults to home)",
                text: Binding(
                    get: { options.workingDirectory ?? "" },
                    set: { options.workingDirectory = $0.isEmpty ? nil : $0 }
                )
            )
            Toggle("Allow concurrent runs", isOn: $options.allowConcurrent)
                .disabled(options.behavior != .runOnce)
            Text("Commands inherit the login-shell environment and run in your home folder unless overridden here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func formattedDuration(_ seconds: Double) -> String {
        let value = max(1, Int(seconds.rounded()))
        if value % 3600 == 0 { return "\(value / 3600)h" }
        if value >= 3600 { return "\(value / 3600)h \((value % 3600) / 60)m" }
        if value >= 60 { return "\(value / 60)m" }
        return "\(value)s"
    }
}

private struct ShortcutPicker: View {
    @Binding var key: KeyConfiguration
    let selection: UUID?
    @ObservedObject var library: ShortcutLibrary
    let canRefresh: Bool
    var isTrial = false
    var isEditor = false
    var shortcutsEnabled = false
    var isPreview = false

    var body: some View {
        Button(isPreview ? "Load Sample Shortcuts" : "Refresh Shortcuts") {
            guard canRefresh else { return }
            library.refresh()
        }
        .disabled(!canRefresh || library.busy)
        .onAppear {
            if canRefresh && isTrial && !isPreview { library.loadIfNeeded() }
        }
        if library.failed {
            Text(isTrial || isEditor ? "Couldn’t load Shortcuts. Check console login." : "Couldn’t load Shortcuts. Check that the session is unlocked.")
        } else if let entries = library.entries {
            if entries.isEmpty { Text("No shortcuts found.") }
            if entries.contains(where: \.ambiguous) {
                Text("Duplicate names are unavailable. Rename in Shortcuts and refresh.")
            }
            Picker("Shortcut", selection: Binding<UUID?>(
                get: { library.available(selection)?.id },
                set: { key.trigger = .shortcut($0) }
            )) {
                Text("Choose a shortcut").tag(UUID?.none)
                ForEach(entries.filter { !$0.ambiguous }) { entry in
                    Text(verbatim: entry.name).tag(Optional(entry.id))
                }
            }
            if selection != nil && library.available(selection) == nil {
                Text("Selection missing or ambiguous.")
            }
        } else if library.isLoading {
            ProgressView("Loading Shortcuts…")
        } else if isEditor {
            Text("Unavailable until you refresh Shortcuts.")
        }
        if isEditor && selection == nil {
            Text("No local assignment. Select a Shortcut and save.")
        }
        if selection != nil {
            Button("Clear Selection") { key.trigger = .shortcut(nil) }
        }
        Text(pickerHelp).font(.caption)
    }

    private var pickerHelp: String {
        if isPreview { return "Sample choices are temporary and are never run." }
        if isEditor {
            let state = shortcutsEnabled ? "Physical Shortcuts enabled without unlock confirmation." : "Allow physical Shortcuts in Settings → Deck."
            return state + " Only locally selected, saved assignments can run. Refresh if a Shortcut is missing or has changed."
        }
        let policy = isTrial ? "Physical presses can run Shortcuts while locked." : "Physical presses only while unlocked."
        return policy + " Selection changes won’t apply on this Mac until you save. Refresh after reopening to enable shortcuts. Shortcuts can run scripts and change after selection."
    }
}

struct ShortcutPreviewView: View {
    @StateObject private var library = ShortcutLibrary.samplePreview()
    @State private var key = KeyConfiguration(position: 0, trigger: .shortcut(nil))
    @State private var simulatedName: String?

    private var selection: UUID? {
        if case let .shortcut(id) = key.trigger { return id }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Text("Shortcut Picker Preview").font(.title2.bold())
                Text("Try assigning a sample Shortcut. This preview does not read your Shortcuts, use the dock, or save changes.")
                    .foregroundStyle(.secondary)
            }
            Section("Run Shortcut") {
                ShortcutPicker(key: $key, selection: selection, library: library,
                               canRefresh: true, isPreview: true)
                Button("Simulate Press", systemImage: "play.circle") {
                    simulatedName = library.available(selection)?.name
                }
                .disabled(library.available(selection) == nil)
                if let simulatedName {
                    Text("Would run: \(simulatedName). Nothing was executed.")
                        .accessibilityIdentifier("shortcut-preview-result")
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: selection) { _, _ in simulatedName = nil }
    }
}
