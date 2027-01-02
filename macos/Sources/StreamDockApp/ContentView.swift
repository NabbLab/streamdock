import StreamDockCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    @State private var confirmShortcuts = false
    @State private var confirmLockedUse = false
    @State private var choosingLayout = false
    @State private var layoutPreview: LayoutImport.Preview?

    var body: some View {
        VStack(spacing: 0) {
            if model.legacyAgentInstalled {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text("The legacy Python runner is installed and may compete for the device.")
                    Spacer()
                    Button("Disable Legacy Runner") { model.disableLegacyAgent() }
                }
                .padding(10)
                .background(.yellow.opacity(0.12))
                Divider()
            }
            if model.isEditor {
                if model.connectionPolicy == .localShortcuts {
                    Label("Physical controls and Shortcuts enabled even while locked", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if model.connectionPolicy == .localBuiltIns {
                    Label("Physical controls enabled even while locked", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if !model.connectionRequested {
                    Button("Connect with locked controls and Shortcuts…") { confirmShortcuts = true }
                        .disabled(model.editorLoadFailed || model.isDirty || model.profile == nil)
                        .alert("Allow Shortcuts while locked?", isPresented: $confirmShortcuts) {
                            Button("Allow for This Connection", role: .destructive) {
                                model.toggleConnection(policy: .localShortcuts)
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Anyone at the dock can use built-in controls and run assigned Shortcuts, even while locked or when lock status is unknown. Shortcuts can run scripts, launch apps, access the network and change after selection. Disconnect to revoke access.")
                        }
                    Button("Connect with locked controls…") { confirmLockedUse = true }
                        .disabled(model.editorLoadFailed || model.isDirty || model.profile == nil)
                        .alert("Allow physical controls while locked?", isPresented: $confirmLockedUse) {
                            Button("Allow for This Connection") { model.toggleConnection(policy: .localBuiltIns) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Anyone at the deck can change pages, sleep or wake the deck, and change volume or mute even when this Mac is locked or lock status is unavailable. Disconnect to revoke access.")
                        }
                }
            }
            HStack(spacing: 12) {
                DeviceStatusPill(status: model.deviceStatus)
                if model.isEditor {
                    Button(model.connectionRequested ? "Disconnect" : "Connect") {
                        model.toggleConnection()
                    }
                    .disabled(!model.connectionRequested && (model.editorLoadFailed || model.isDirty || model.profile == nil))
                    .help("Save changes before connecting. Only navigation, sleep and audio controls are available.")
                }
                Spacer()
                Toggle("Button press indicator", isOn: $model.configuration.settings.pressFlash)
                    .help("Briefly outline LCD key presses in green on all pages")
                    .disabled(model.isHardwareDiagnostic)
                Label(model.isDirty ? "Unsaved changes" : "No unsaved changes",
                      systemImage: model.isDirty ? "circle.fill" : "checkmark.circle")
                    .foregroundStyle(model.isDirty ? Color.orange : Color.secondary)
                    .fixedSize()
                Button("Discard Changes") { model.discardChanges() }
                    .disabled(!model.isDirty)
                Button("Save") { model.save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s")
                    .disabled(!model.isDirty || model.isHardwareDiagnostic || model.editorLoadFailed)
            }
            .padding(10)
            Divider()
            NavigationSplitView {
                PageSidebar()
                    .navigationSplitViewColumnWidth(min: 180, ideal: 220)
            } content: {
                DeckEditorView()
                    .navigationSplitViewColumnWidth(min: 430, ideal: 560)
            } detail: {
                KeyInspectorView()
                    .navigationSplitViewColumnWidth(min: 330, ideal: 430)
            }
        }
        .toolbar {
            if model.isEditor {
                Button("Import Layout…", systemImage: "square.and.arrow.down") { choosingLayout = true }
                    .disabled(!model.canImportLayout)
                    .help("Disconnect and save or discard edits before importing a layout.")
            }
            if !model.isLocalTrial && !model.isEditor {
                Button("Secrets", systemImage: "key.horizontal") {
                    model.isShowingSecrets = true
                }
                .help("Manage encrypted environment secrets")
            }
        }
        .fileImporter(isPresented: $choosingLayout, allowedContentTypes: [.yaml]) { result in
            do {
                layoutPreview = try model.previewLayout(result.get())
            } catch CocoaError.userCancelled {
                return
            } catch let error as LayoutImport.ImportError {
                model.executionError = error.localizedDescription
            } catch {
                model.executionError = "StreamDock couldn’t open the selected layout."
            }
        }
        .sheet(item: $layoutPreview) { preview in
            LayoutImportSheet(preview: preview) {
                layoutPreview = nil
            } confirm: {
                layoutPreview = nil
                model.importLayout(preview)
            }
        }
        .sheet(isPresented: $model.isShowingSecrets) {
            if !model.isLocalTrial && !model.isEditor { SecretsView().environmentObject(model) }
        }
        .onAppear {
            // UI tests synthesize real mouse drags, which miss when the saved
            // window frame is on a secondary display; center on the primary.
            guard ProcessInfo.processInfo.environment["STREAMDOCK_UI_TESTING"] == "1",
                  let screen = NSScreen.screens.first else { return }
            DispatchQueue.main.async {
                guard let window = NSApp.windows.first(where: \.isVisible) else { return }
                let size = window.frame.size
                window.setFrame(
                    CGRect(
                        x: screen.frame.midX - size.width / 2,
                        y: screen.frame.midY - size.height / 2,
                        width: size.width,
                        height: size.height
                    ),
                    display: true
                )
            }
        }
        .alert(
            "StreamDock",
            isPresented: Binding(
                get: { model.executionError != nil },
                set: { if !$0 { model.executionError = nil } }
            )
        ) {
            Button("OK") { model.executionError = nil }
        } message: {
            Text(model.executionError ?? "Unknown error")
        }
    }
}

private struct LayoutImportSheet: View {
    let preview: LayoutImport.Preview
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        let pages = preview.configuration.pages
        let buttons = pages.reduce(0) { $0 + $1.keys.count }
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Layout Import").font(.title2).bold().accessibilityAddTraits(.isHeader)
            Text(preview.fileName).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            LabeledContent("Device", value: preview.configuration.settings.profile?.name ?? "Unsupported model")
            LabeledContent("Pages", value: "\(pages.count)")
            LabeledContent("Configured buttons", value: "\(buttons)")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(pages) { page in Text(page.name).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: pages.count > 4 ? 95 : CGFloat(pages.count * 22))
            if preview.shortcutCount > 0 {
                Text("Shortcut buttons to reassign: \(preview.shortcutCount)")
            }
            if preview.omittedActionCount > 0 {
                Text("Unsupported actions removed: \(preview.omittedActionCount)")
            }
            if preview.omittedImageCount > 0 {
                Text("External button images not imported: \(preview.omittedImageCount)")
            }
            Text(preview.replacesExisting
                 ? "This replaces the editor layout and saves a backup. The original file is unchanged."
                 : "The original file is unchanged.")
            Text("StreamDock stays offline. Importing does not authorize actions or Shortcuts.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                if preview.replacesExisting {
                    Button("Back Up and Replace", action: confirm).buttonStyle(.borderedProminent)
                } else {
                    Button("Import Layout", action: confirm).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

/// Compact connection indicator: a colored dot plus the runtime's status line,
/// colored by whether the deck is connected, sleeping, or searching.
struct DeviceStatusPill: View {
    let status: String

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 8, height: 8)
            Text(status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .help(status)
    }

    private var tint: Color {
        let lowered = status.lowercased()
        if lowered.hasPrefix("connected") { return .green }
        if lowered.contains("asleep") { return .blue }
        if lowered.contains("not connected") || lowered.contains("retry")
            || lowered.contains("starting") { return .orange }
        if lowered.contains("stopped") || lowered.contains("error") { return .red }
        return .secondary
    }
}

private struct PageSidebar: View {
    @EnvironmentObject private var model: AppModel
    @State private var renaming: DeckPage?
    @State private var deleting: DeckPage?

    var body: some View {
        VStack(spacing: 0) {
            List(model.configuration.pages, selection: $model.selectedPageID) { page in
                Label(page.name, systemImage: "square.grid.3x2")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .tag(page.id)
                    .contextMenu {
                        Button("Rename Page…") { renaming = page }
                        Button("Delete Page…", role: .destructive) { deleting = page }
                            .disabled(model.configuration.pages.count <= 1)
                    }
            }
            HStack {
                Button(action: model.addPage) { Image(systemName: "plus") }
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(10)
        }
        .sheet(item: $renaming) { page in
            RenamePageDialog(pageID: page.id, name: page.name)
        }
        .alert("Delete page?", isPresented: Binding(get: { deleting != nil }, set: {
            if !$0 { deleting = nil }
        }), presenting: deleting) { page in
            Button("Delete Page", role: .destructive) { model.deletePage(id: page.id) }
            Button("Cancel", role: .cancel) {}
        } message: { page in
            Text("This removes “\(page.name)” and its assignments when you save. Buttons that go to this page will no longer find it.")
        }
    }
}

private struct DeckEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openSettings) private var openSettings

    private var header: some View {
        HStack {
            Text(model.selectedPage?.name ?? "")
                .font(.title2.weight(.semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !model.isHardwareDiagnostic {
                Picker("Device Model", selection: $model.configuration.settings.deviceModel) {
                    if model.profile == nil {
                        Text("Unsupported · Choose a model").tag(model.configuration.settings.deviceModel)
                    }
                    ForEach(DeviceProfile.supported) { Text($0.name).tag($0.id) }
                }
                .fixedSize(horizontal: true, vertical: false)
                .onChange(of: model.configuration.settings.deviceModel) { model.selectedPosition = nil }
            } else if let profile = model.profile {
                Text("\((profile.displayPositions.count + profile.columns - 1) / profile.columns) × \(profile.columns)")
                    .foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                header
                if let profile = model.profile {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: profile.columns), spacing: 14) {
                        ForEach(profile.displayPositions, id: \.self) { position in
                            DeckKeySlot(position: position)
                        }
                    }
                    .padding(20)
                    .background(
                        RoundedRectangle(cornerRadius: 22)
                            .fill(Color(nsColor: .black).opacity(0.55))
                            .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    )
                    if !profile.controls.isEmpty { BottomButtonRow(profile: profile) }
                    if profile.supportsColor || profile.supportsReset || profile.supportsLEDBrightness {
                        Divider()
                        if model.isLocalTrial {
                            LightingEditor(profile: profile, settings: $model.configuration.settings, compact: true)
                                .disabled(model.isHardwareDiagnostic)
                        } else if !model.isHardwareDiagnostic {
                            Button("Lighting Settings…", systemImage: "lightbulb") {
                                model.settingsPane = .deck
                                openSettings()
                            }
                        }
                    }
                } else {
                    Text("Choose a supported device model and save to connect. Your layout is preserved.")
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 56)
            .padding(.bottom, 12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct RenamePageDialog: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let pageID: UUID
    @State var name: String
    @FocusState private var focused: Bool

    var body: some View {
        let error = model.configuration.renameError(pageID: pageID, to: name)
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Page").font(.headline)
            TextField("Page name", text: $name)
                .focused($focused)
                .onAppear { focused = true }
            if let error { Text(error).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") {
                    model.configuration.renamePage(id: pageID, to: name)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(error != nil)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

private struct BottomButtonRow: View {
    let profile: DeviceProfile
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(profile.controls, id: \.position) { button in
                let selected = model.selectedPosition == button.position
                let assignment = assignmentLabel(for: button)
                Button {
                    model.select(position: button.position)
                } label: {
                    VStack(spacing: 6) {
                        Text(button.title).font(.caption.weight(.semibold))
                        Image(systemName: button.symbol)
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 46, height: 46)
                            .background {
                                Circle().fill(selected ? Color.accentColor.opacity(0.16)
                                              : Color(nsColor: .controlBackgroundColor))
                            }
                            .overlay {
                                Circle().strokeBorder(selected ? Color.accentColor
                                                      : Color.primary.opacity(0.25),
                                                      lineWidth: selected ? 2.5 : 1)
                            }
                        Text(assignment)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2, reservesSpace: true)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(button.title) hardware button")
                .accessibilityValue(assignment)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("deck-slot-\(button.position)")
            }
        }
        .frame(maxWidth: 390)
    }

    private func assignmentLabel(for button: DeviceProfile.Control) -> String {
        guard let key = model.key(at: button.position) else { return button.assignment }
        switch key.trigger {
        case let .native(action): return action.title
        case .switchPage("prev"): return "Previous Page"
        case .switchPage("first"): return "First Page"
        case .switchPage("next"): return "Next Page"
        case let .switchPage(target) where !target.isEmpty: return "Go to \(target)"
        default: return key.trigger.kind.displayName
        }
    }

}

/// One slot in the deck editor grid. Tap selects the slot; occupied key faces
/// can be dragged onto any other slot to move the key (or swap with the key
/// already there). The slot highlights while a drag hovers over it.
private struct DeckKeySlot: View {
    @EnvironmentObject private var model: AppModel
    let position: Int
    @State private var isDropTargeted = false
    @State private var isHovering = false

    var body: some View {
        slotButton(for: model.key(at: position))
            .buttonStyle(.plain)
            .accessibilityIdentifier("deck-slot-\(position)")
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(
                        model.selectedPosition == position ? Color.accentColor : .clear,
                        lineWidth: 3
                    )
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.accentColor.opacity(0.2))
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(
                            Color.accentColor,
                            style: StrokeStyle(lineWidth: 3, dash: [7, 5])
                        )
                }
            }
            .overlay(alignment: .topTrailing) {
                if isHovering, !isDropTargeted, let key = model.key(at: position) {
                    Button {
                        model.deleteKey(at: position)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                    .padding(5)
                    .help("Delete this key")
                    .accessibilityLabel(
                        "Delete \(key.label.isEmpty ? "key \(position + 1)" : key.label)"
                    )
                    .accessibilityIdentifier("delete-key-\(position)")
                }
            }
            .onHover { isHovering = $0 }
            .shadow(
                color: model.selectedPosition == position
                    ? Color.accentColor.opacity(0.35) : .clear,
                radius: 6
            )
            .scaleEffect(isDropTargeted ? 1.05 : 1)
            .animation(.easeOut(duration: 0.12), value: isDropTargeted)
            .dropDestination(for: String.self) { items, _ in
                guard let payload = items.first, let source = Int(payload) else { return false }
                model.moveKey(from: source, to: position)
                return true
            } isTargeted: { targeting in
                isDropTargeted = targeting
            }
    }

    /// The tappable key face; occupied faces also act as drag sources carrying
    /// their slot index as the payload.
    @ViewBuilder
    private func slotButton(for key: KeyConfiguration?) -> some View {
        let button = Button {
            model.select(position: position)
        } label: {
            KeyFaceView(
                key: key,
                position: position,
                isActive: key.map { model.activeActions[$0.id] != nil } ?? false
            )
        }
        if key != nil {
            button.draggable(String(position))
        } else {
            button
        }
    }
}

struct KeyFaceView: View {
    let key: KeyConfiguration?
    let position: Int
    var isActive = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13)
                .fill(
                    LinearGradient(
                        colors: [faceColor.opacity(0.96), faceColor.opacity(0.62)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: .black.opacity(0.25), radius: 5, y: 3)
            if let key {
                VStack(spacing: 6) {
                    if let symbol = KeyIcon.editorSymbol(for: key) {
                        Image(systemName: symbol)
                            .font(.system(size: 25, weight: symbol == "minus" ? .light : .medium))
                            .frame(height: 30)
                    }
                    let lines = KeyLabelLayout.lines(for: key.label.isEmpty ? "Key \(position + 1)" : key.label)
                    VStack(spacing: 0) {
                        ForEach(lines.indices, id: \.self) { index in
                            Text(lines[index])
                                .font(.system(size: KeyLabelLayout.fontSize, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(8)
            } else {
                Text("\(position + 1)")
                    .foregroundStyle(.white.opacity(0.28))
            }
            if isActive {
                RoundedRectangle(cornerRadius: 13)
                    .strokeBorder(.green, lineWidth: 4)
                Circle()
                    .fill(.green)
                    .frame(width: 10, height: 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(8)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    private var accessibilityDescription: String {
        guard let key else { return "Unassigned key \(position + 1)" }
        return key.label.isEmpty ? "Key \(position + 1)" : key.label
    }

    private var faceColor: Color {
        guard let key else { return Color(hex: "#20242b") }
        return Color(hex: isActive ? (key.activeColor ?? key.color) : key.color)
    }
}

private extension Color {
    init(hex: String) {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let number = UInt64(value, radix: 16) ?? 0x2c3e50
        self.init(
            red: Double((number >> 16) & 0xff) / 255,
            green: Double((number >> 8) & 0xff) / 255,
            blue: Double(number & 0xff) / 255
        )
    }
}

struct LightingEditor: View {
    let profile: DeviceProfile
    @Binding var settings: DeckSettings
    var compact = false
    private var lighting: DeckLighting { settings.lighting }
    private enum Mode { case unchanged, deviceDefault, off, solid }

    private var supportsCurrentMode: Bool {
        switch lighting {
        case .unchanged: true
        case .deviceDefault: profile.supportsReset
        case .off, .solid: profile.supportsColor
        }
    }

    private var mode: Binding<Mode> {
        Binding(get: {
            guard supportsCurrentMode else { return .unchanged }
            switch lighting {
            case .unchanged: return .unchanged
            case .deviceDefault: return .deviceDefault
            case .off: return .off
            case .solid: return .solid
            }
        }, set: { value in
            switch value {
            case .unchanged: settings.lighting = .unchanged
            case .deviceDefault: settings.lighting = .deviceDefault
            case .off: settings.lighting = .off
            case .solid: settings.selectSolidLighting()
            }
        })
    }

    var body: some View {
        if compact {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { controls }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { controls }
            }
        } else {
            controls
        }
    }

    @ViewBuilder private var controls: some View {
        Group {
            if profile.supportsColor || profile.supportsReset {
                HStack {
                    Picker(compact ? "Device lighting" : "Effect", selection: mode) {
                        if !supportsCurrentMode {
                            Text("Saved mode unavailable").tag(Mode.unchanged)
                        } else if lighting == .unchanged {
                            Text("Not Set").tag(Mode.unchanged)
                        }
                        if profile.supportsReset { Text("Device Default").tag(Mode.deviceDefault) }
                        if profile.supportsColor {
                            Text("Off").tag(Mode.off)
                            Text("Solid").tag(Mode.solid)
                        }
                    }
                    if profile.supportsColor, case let .solid(rgb) = lighting {
                        ColorPicker(compact ? "RGB" : "Color", selection: Binding(get: {
                            Color(.sRGB, red: Double(rgb.red) / 255, green: Double(rgb.green) / 255,
                                  blue: Double(rgb.blue) / 255)
                        }, set: { color in
                            guard case .solid = lighting, let converted = NSColor(color).usingColorSpace(.sRGB) else { return }
                            func byte(_ value: CGFloat) -> UInt8 {
                                UInt8((min(1, max(0, value)) * 255).rounded())
                            }
                            settings.lighting = .solid(DeckRGB(byte(converted.redComponent), byte(converted.greenComponent),
                                                               byte(converted.blueComponent)))
                        }), supportsOpacity: false)
                    }
                }
            }
            if profile.supportsLEDBrightness {
                HStack(spacing: 10) {
                    let percent = settings.effectiveLEDBrightness
                    Text("LED brightness").accessibilityHidden(true)
                    Slider(value: Binding(get: { Double(settings.effectiveLEDBrightness) },
                                          set: { settings.ledBrightness = Int($0.rounded()) }),
                           in: 0...100)
                        .labelsHidden()
                        .frame(width: 136)
                        .accessibilityLabel("LED brightness")
                        .accessibilityValue("\(percent)%")
                    Text("\(percent)%")
                        .monospacedDigit()
                        .frame(minWidth: 34, alignment: .trailing)
                        .accessibilityHidden(true)
                }
                .disabled(!supportsCurrentMode || lighting == .unchanged || lighting == .off)
            }
        }
    }
}
