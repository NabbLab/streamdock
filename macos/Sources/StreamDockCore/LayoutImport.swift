import Darwin
import Foundation
import Yams

public enum LayoutImport {
    public enum ImportError: LocalizedError {
        case invalidLayout, unavailableFile, tooLarge, currentLayout, destinationChanged, saveFailed

        public var errorDescription: String? {
            switch self {
            case .invalidLayout: "Choose a valid StreamDock layout in YAML format."
            case .unavailableFile: "StreamDock couldn’t read a local layout file."
            case .tooLarge: "StreamDock can import layout files up to 1 MB."
            case .currentLayout: "That file is already the editor’s saved layout."
            case .destinationChanged: "The saved layout changed after the preview opened. Choose the file again."
            case .saveFailed: "StreamDock couldn’t back up or save the layout. The existing layout wasn’t replaced."
            }
        }
    }

    public struct Preview: Identifiable {
        public let id = UUID()
        public let fileName: String
        public let configuration: DeckConfiguration
        public let shortcutCount: Int
        public let omittedActionCount: Int
        public let omittedImageCount: Int
        public var replacesExisting: Bool { previous != nil }
        fileprivate let destination: URL
        fileprivate let previous: FileSnapshot?

        /// Re-read the destination before replacing it. The source is never opened for writing.
        @discardableResult
        public func commit() throws -> URL? {
            try commitWithSnapshot().backup
        }

        public func commitWithSnapshot() throws -> (backup: URL?, bytes: Data) {
            guard try LayoutImport.read(destination, allowMissing: true) == previous else {
                throw ImportError.destinationChanged
            }
            do {
                var backup: URL?
                if let previous {
                    let folder = destination.deletingLastPathComponent().appendingPathComponent(
                        "Layout Backup \(UUID().uuidString)", isDirectory: true
                    )
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    let file = folder.appendingPathComponent("editor.yaml")
                    try previous.bytes.write(to: file, options: .atomic)
                    backup = file
                }
                let bytes = try ConfigurationStore().save(configuration, to: destination)
                return (backup, bytes)
            } catch {
                throw ImportError.saveFailed
            }
        }
    }

    private struct Document: Decodable {
        let version: Int?
        let settings: DeckSettings?
        let pages: [DeckPage]
    }

    fileprivate struct FileSnapshot: Equatable {
        let device: dev_t
        let inode: ino_t
        let bytes: Data
    }

    public static func prepare(source: URL, destination: URL) throws -> Preview {
        guard source.isFileURL, destination.isFileURL,
              ["yaml", "yml"].contains(source.pathExtension.lowercased()) else {
            throw ImportError.invalidLayout
        }
        guard source.standardizedFileURL.resolvingSymlinksInPath() != destination.standardizedFileURL.resolvingSymlinksInPath() else {
            throw ImportError.currentLayout
        }
        guard let input = try read(source, allowMissing: false) else { throw ImportError.unavailableFile }
        let previous = try read(destination, allowMissing: true)
        if let previous, input.device == previous.device, input.inode == previous.inode {
            throw ImportError.currentLayout
        }
        let document = try decode(input.bytes)
        var settings = document.settings ?? .init()
        settings.environmentFile = nil
        settings.resourceRoot = nil
        settings.webServerEnabled = false
        settings.webServerPort = DeckSettings().webServerPort
        var layout = DeckConfiguration(settings: settings, pages: document.pages)
        var shortcuts = 0, omittedActions = 0, omittedImages = 0
        for p in layout.pages.indices {
            for k in layout.pages[p].keys.indices {
                var key = layout.pages[p].keys[k]
                key.allowWhenLocked = false
                key.shortcutToken = nil
                if key.image != nil { omittedImages += 1; key.image = nil }
                switch key.trigger {
                case .shortcut:
                    shortcuts += 1
                    key.trigger = .shortcut(nil)
                case .none, .native, .switchPage, .sleepDeck:
                    break
                case .launchApplication, .shellCommand, .inlineScript, .scriptFile, .caffeinate:
                    omittedActions += 1
                    key.trigger = .none
                }
                layout.pages[p].keys[k] = key
            }
        }
        return Preview(fileName: source.lastPathComponent, configuration: layout, shortcutCount: shortcuts,
                       omittedActionCount: omittedActions, omittedImageCount: omittedImages,
                       destination: destination, previous: previous)
    }

    private static func decode(_ data: Data) throws -> Document {
        do {
            guard let text = String(data: data, encoding: .utf8) else { throw ImportError.invalidLayout }
            let parser = try Parser(yaml: text)
            // Yams resolves aliases to nodes whose anchors are held weakly by the nodes.
            defer { withExtendedLifetime(parser) {} }
            guard let root = try parser.singleRoot(), let rootMap = root.mapping else {
                throw ImportError.invalidLayout
            }
            var remaining = 20_000
            guard validTree(root, depth: 0, remaining: &remaining) else { throw ImportError.invalidLayout }
            let node: Node
            let fields: Set<String>
            if let trial = rootMap["m18LocalTrialV1"] {
                guard rootMap.count == 1 else { throw ImportError.invalidLayout }
                node = trial
                fields = ["settings", "pages"]
            } else {
                node = root
                fields = ["version", "settings", "pages"]
            }
            guard let layoutMap = node.mapping,
                  layoutMap.allSatisfy({ $0.key.string.map(fields.contains) == true }) else {
                throw ImportError.invalidLayout
            }
            let document = try YAMLDecoder().decode(Document.self, from: node)
            let settings = document.settings ?? .init()
            let pageIDs = Set(document.pages.map(\.id))
            let names = Set(document.pages.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            guard (1...DeckConfiguration.currentVersion).contains(document.version ?? 1),
                  (1...100).contains(document.pages.count), pageIDs.count == document.pages.count,
                  names.count == document.pages.count, !names.contains(""),
                  document.pages.allSatisfy({ page in
                      page.name.utf8.count <= 200 && page.keys.count <= 64 &&
                      Set(page.keys.map(\.id)).count == page.keys.count &&
                      Set(page.keys.map(\.position)).count == page.keys.count &&
                      page.keys.allSatisfy { key in
                          if let profile = settings.profile {
                              return profile.displayPositions.contains(key.position) || profile.control(at: key.position) != nil
                          }
                          return (0...255).contains(key.position)
                      }
                  }) else { throw ImportError.invalidLayout }
            return document
        } catch { throw ImportError.invalidLayout }
    }

    private static func validTree(_ node: Node, depth: Int, remaining: inout Int) -> Bool {
        remaining -= 1
        guard depth <= 24, remaining >= 0, node.anchor == nil else { return false }
        switch node {
        case .alias: return false  // Saved layouts do not need aliases or merges.
        case .scalar: return true
        case let .sequence(sequence):
            return sequence.allSatisfy { validTree($0, depth: depth + 1, remaining: &remaining) }
        case let .mapping(mapping):
            var keys = Set<String>()
            return mapping.allSatisfy {
                guard case .scalar = $0.key, $0.key.anchor == nil, let key = $0.key.string, key != "<<",
                      keys.insert(key).inserted else { return false }
                return validTree($0.value, depth: depth + 1, remaining: &remaining)
            }
        }
    }

    private static func read(_ url: URL, allowMissing: Bool) throws -> FileSnapshot? {
        let limit = 1_048_576
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if allowMissing, errno == ENOENT { return nil }
            throw ImportError.unavailableFile
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ImportError.unavailableFile }
        guard info.st_size <= limit else { throw ImportError.tooLarge }
        var bytes = Data()
        do {
            while bytes.count <= limit {
                guard let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)),
                      !chunk.isEmpty else { break }
                bytes.append(chunk)
            }
        } catch { throw ImportError.unavailableFile }
        guard bytes.count <= limit else { throw ImportError.tooLarge }
        return FileSnapshot(device: info.st_dev, inode: info.st_ino, bytes: bytes)
    }
}
