import Combine
import Darwin
import Foundation
import os

public struct ShortcutEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let ambiguous: Bool

    static func parse(_ data: Data) -> [Self]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var rows = [(UUID, String)]()
        var ids = Set<UUID>()
        var counts = [String: Int]()
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.hasSuffix(")"), let delimiter = line.range(of: " (", options: .backwards),
                  let id = UUID(uuidString: String(line[delimiter.upperBound...].dropLast())),
                  ids.insert(id).inserted else { return nil }
            let name = line[..<delimiter.lowerBound].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            rows.append((id, name))
            counts[name, default: 0] += 1
        }
        return rows.map { Self(id: $0, name: $1, ambiguous: counts[$1] != 1) }
    }
}

enum ShortcutCommand: Equatable {
    case list
    case run(UUID)

    func process() -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        switch self {
        case .list:
            child.arguments = ["list", "--show-identifiers"]
            child.standardOutput = Pipe()
        case let .run(id):
            child.arguments = ["run", id.uuidString]
            child.standardOutput = FileHandle.nullDevice
        }
        return child
    }

    @MainActor
    func launch(localTrial: Bool = false, session: (() -> DeckSession)? = nil,
                spawn: (Process) throws -> Void = { try $0.run() },
                completion: @escaping ShortcutLibrary.Completion) {
        launchIfAllowed({
            let state = session?() ?? DeckSession.current(localTrial: localTrial)
            return state == (localTrial ? .trialConsole : .unlocked)
        }, spawn: spawn, completion: completion)
    }

    @MainActor
    func launchIfAllowed(_ allowed: () -> Bool,
                         spawn: (Process) throws -> Void = { try $0.run() },
                         completion: @escaping ShortcutLibrary.Completion) {
        let child = process()
        let reader = (child.standardOutput as? Pipe)?.fileHandleForReading
        if let reader, fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == -1 {
            return completion(nil)
        }
        guard allowed() else { return completion(nil) }
        do { try spawn(child) } catch { return completion(nil) }
        Task.detached {
            let result = Self.collect(child, reader)
            await completion(result)
        }
    }

    // Drain concurrently with CLI execution. Never wait for EOF from an inherited
    // pipe indefinitely or retain an unbounded library listing.
    private static func collect(_ child: Process, _ reader: FileHandle?) -> Data? {
        defer { try? reader?.close() }
        let deadline = ContinuousClock.now + .seconds(30)
        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 16384)
        var eof = reader == nil
        while ContinuousClock.now < deadline {
            if let reader, !eof {
                let count = read(reader.fileDescriptor, &bytes, bytes.count)
                if count > 0 {
                    guard output.count + count <= 4 * 1024 * 1024 else { break }
                    output.append(contentsOf: bytes.prefix(count))
                    continue
                }
                if count == 0 { eof = true }
                else if errno != EAGAIN && errno != EINTR { break }
            }
            if eof && !child.isRunning {
                return child.terminationReason == .exit && child.terminationStatus == 0 ? output : nil
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        return nil
    }
}

@MainActor
public final class ShortcutLibrary: ObservableObject {
    typealias EditorLaunch = @MainActor (ShortcutCommand, () -> Bool, @escaping Completion) -> Void

    // A refresh has no run capability, even if press() is called by mistake.
    static func editorCatalog(console: @escaping () -> Bool, launch: @escaping EditorLaunch) -> ShortcutLibrary {
        ShortcutLibrary { command, finish in
            guard command == .list, console() else { return finish(nil) }
            launch(.list, console, finish)
        }
    }

    public static let shared = ShortcutLibrary()
    public static let localTrial = ShortcutLibrary { command, finish in
        command.launch(localTrial: true, completion: finish)
    }

    public static func samplePreview() -> ShortcutLibrary {
        ShortcutLibrary { command, finish in
            guard command == .list else { return finish(nil) }
            let samples = """
                Start Focus Session (2502AA0F-95F5-4D35-9D17-C12721C7F943)
                Desk Lighting (3BED2DC4-BF1E-4E91-B51A-3443CDD0391D)
                Open Daily Notes (534210CC-C3B0-4319-B026-A126BFFBE1D0)
                """
            finish(Data(samples.utf8))
        }
    }
    typealias Completion = @MainActor @Sendable (Data?) -> Void
    typealias Launch = @MainActor (ShortcutCommand, @escaping Completion) -> Void
    private let launch: Launch
    @Published public private(set) var entries: [ShortcutEntry]?
    // Invalidate pending physical presses across busy transitions and applied layout changes.
    let revision = OSAllocatedUnfairLock(initialState: 0)
    @Published public private(set) var busy = false {
        didSet { revision.withLock { $0 &+= 1 } }
    }
    @Published public private(set) var isLoading = false
    @Published public private(set) var failed = false
    private var listGeneration = UUID()

    init(launch: @escaping Launch = { $0.launch(completion: $1) }) {
        self.launch = launch
    }

    public func available(_ id: UUID?) -> ShortcutEntry? {
        entries?.first { $0.id == id && !$0.ambiguous }
    }

    func reserveSelection(_ id: UUID?) -> UUID? {
        guard !busy, let entry = available(id) else { return nil }
        busy = true
        return entry.id
    }

    func releaseSelection() { busy = false }

    func invalidateEditorEntries() {
        listGeneration = UUID()
        revision.withLock { $0 &+= 1 }
        entries = nil
        failed = false
    }

    public func loadIfNeeded() {
        guard entries == nil else { return }
        refresh()
    }

    public func prepareSavedBindings(in layout: DeckConfiguration) {
        if layout.pages.contains(where: { page in
            page.keys.contains { if case .shortcut(.some) = $0.trigger { return true }; return false }
        }) {
            loadIfNeeded()
        }
    }

    public func refresh() {
        guard !busy else { return }
        busy = true
        isLoading = true
        failed = false
        entries = nil
        let generation = listGeneration
        launch(.list) { [self] data in
            defer { isLoading = false; busy = false }
            guard listGeneration == generation else { return }
            entries = data.flatMap(ShortcutEntry.parse)
            failed = entries == nil
        }
    }

    func press(_ id: UUID?, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let selected = reserveSelection(id) else { return completion(false) }
        launch(.run(selected)) { [self] data in
            busy = false
            completion(data != nil)
        }
    }
}

// Local startup and Save use this store. Decoding alone never grants a binding.
public struct ShortcutBindings {
    public typealias Records = [String: String]
    private let readRecords: () -> Records
    private let writeRecords: (Records) -> Void

    public init(layout: URL, defaults: UserDefaults = .standard) {
        let domain = "ShortcutBindings.v1." + layout.standardizedFileURL.path
        self.init(read: { defaults.dictionary(forKey: domain) as? Records ?? [:] },
                  write: { defaults.set($0, forKey: domain) })
    }

    init(read: @escaping () -> Records, write: @escaping (Records) -> Void) {
        readRecords = read
        writeRecords = write
    }

    private func index(_ token: UUID, _ page: UUID, _ key: KeyConfiguration) -> String {
        "\(token.uuidString)/\(page.uuidString)/\(key.id.uuidString)/\(key.position)"
    }

    public func restore(_ layout: DeckConfiguration) -> DeckConfiguration {
        let records = readRecords()
        var result = layout
        for (p, page) in layout.pages.enumerated() {
            for (k, key) in page.keys.enumerated() where key.trigger.kind == .shortcut {
                let id = key.shortcutToken.flatMap { records[index($0, page.id, key)] }
                    .flatMap { UUID(uuidString: $0) }
                result.pages[p].keys[k].trigger = .shortcut(id)
            }
        }
        return result
    }

    public func save(_ draft: DeckConfiguration,
                     persist: (DeckConfiguration) throws -> Void) rethrows -> DeckConfiguration {
        var result = draft.upgraded()
        var records = Records()
        let previous = readRecords()
        for (p, page) in draft.pages.enumerated() {
            for (k, key) in page.keys.enumerated() {
                guard case let .shortcut(id?) = key.trigger else {
                    result.pages[p].keys[k].shortcutToken = nil
                    continue
                }
                // Never adopt a token supplied by a foreign layout for a new selection.
                let token = key.shortcutToken.flatMap {
                    previous[index($0, page.id, key)] == id.uuidString ? $0 : nil
                } ?? UUID()
                result.pages[p].keys[k].shortcutToken = token
                records[index(token, page.id, key)] = id.uuidString
            }
        }
        try persist(result)
        writeRecords(records)
        return result
    }
}
