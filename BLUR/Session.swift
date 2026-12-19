import Foundation
import CryptoKit
import OSLog

let log = Logger(subsystem: "com.personal.blurlauncher", category: "Launcher")

struct Selection: Codable, Sendable {
    let bookmark: Data
    let file: String
    let port: UInt16

    static var saved: Selection? {
        guard let data = UserDefaults.standard.data(forKey: "selection") else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: data)
    }

    func save(for folder: Folder) throws {
        let defaults = UserDefaults.standard
        defaults.set(try PropertyListEncoder().encode(self), forKey: "selection")
        defaults.set(Int(port), forKey: folder.portKey)
    }
}

struct SavedGame: Codable, Sendable {
    let id: UUID
    var title: String
    var selection: Selection
    var folderKey: String?
}

enum GameShelf {
    static func read(from defaults: UserDefaults = .standard) -> [SavedGame] {
        if let data = defaults.data(forKey: "game-shelf-v1"),
           let games = try? PropertyListDecoder().decode([SavedGame].self, from: data) {
            return games
        }
        guard let old = Selection.saved else { return [] }
        let games = [SavedGame(id: UUID(), title: "BLUR", selection: old, folderKey: nil)]
        try? write(games, to: defaults)
        return games
    }

    static func write(_ games: [SavedGame], to defaults: UserDefaults = .standard) throws {
        defaults.set(try PropertyListEncoder().encode(games), forKey: "game-shelf-v1")
    }
}

// One scope per open folder, retained by the server until its final client has stopped.
final class Folder: Sendable {
    let root: URL
    let bookmark: Data
    var portKey: String {
        "port." + Data(SHA256.hash(data: Data(root.path.utf8))).base64EncodedString()
    }

    private static let localGame = Data("BLUR-download-v1".utf8)

    init(_ url: URL, reuse: Data? = nil) throws {
        if url == GameDownload.installed {
            root = url
            bookmark = Self.localGame
            return
        }
        guard url.startAccessingSecurityScopedResource() else { throw LaunchError.access }
        do {
            root = url
            bookmark = try reuse ?? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            url.stopAccessingSecurityScopedResource()
            throw LaunchError.access
        }
    }

    static func restore(_ selection: Selection) throws -> Folder {
        if selection.bookmark == localGame { return try Folder(GameDownload.installed) }
        var stale = false
        let url = try URL(resolvingBookmarkData: selection.bookmark, options: [],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if stale { log.info("Refreshing stale game bookmark") }
        return try Folder(url, reuse: stale ? nil : selection.bookmark)
    }

    deinit { if bookmark != Self.localGame { root.stopAccessingSecurityScopedResource() } }
}

extension Notification.Name {
    static let blurFailure = Notification.Name("BLUR.localFailure")
}

// Listener ownership ends before the security scope is released.
final class Session {
    let folder: Folder
    let file: String
    let listener: Listener
    var port: UInt16 { listener.port }
    var ready: Bool { listener.ready }

    init(_ folder: Folder, _ file: String, listener: Listener) {
        self.folder = folder
        self.file = file
        self.listener = listener
    }

    static func start(_ folder: Folder, preferred: UInt16, onlineOrigin: String? = nil) throws -> Listener {
        let overlay = folder.root == GameDownload.installed ? GameDownload.activeOverlay() : nil
        return try Listener(root: folder.root, preferred: preferred, owner: folder, onlineOrigin: onlineOrigin,
                            overlay: overlay, failure: reportFailure)
    }

    static func start(_ folder: Folder, preferred: UInt16, excluding reserved: Set<UInt16>, onlineOrigin: String? = nil) throws -> Listener {
        if preferred != 0 {
            guard !reserved.contains(preferred) else { throw LaunchError.busy }
            return try start(folder, preferred: preferred, onlineOrigin: onlineOrigin)
        }
        for _ in 0..<24 {
            let listener = try start(folder, preferred: 0, onlineOrigin: onlineOrigin)
            if !reserved.contains(listener.port) { return listener }
        }
        throw LaunchError.busy
    }

    private static let reportFailure: BlurFailure = { port, status in
        log.error("Local resource failure, HTTP \(status)")
        Task { @MainActor in
            NotificationCenter.default.post(name: .blurFailure, object: nil,
                                             userInfo: ["port":port, "status":status])
        }
    }
}

extension GameShelf {
    enum RemovalError: LocalizedError {
        case shared, unavailable
        var errorDescription: String? {
            switch self {
            case .shared: "Эта папка используется и другой игрой. Можно удалить только запись из списка."
            case .unavailable: "Не удалось получить доступ к папке. Проверьте разрешения в «Файлах» или удалите только запись из списка."
            }
        }
    }

    static func overlaps(_ first: URL, _ second: URL) -> Bool {
        let a = first.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
        let b = second.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
        return a.starts(with: b) || b.starts(with: a)
    }

    static func deletionTarget(_ game: SavedGame, among games: [SavedGame]) throws -> Folder {
        let folder: Folder
        do { folder = try Folder.restore(game.selection) }
        catch { throw RemovalError.unavailable }
        let url = folder.root
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isVolumeKey])
        guard url.isFileURL, info.isDirectory == true, info.isSymbolicLink != true,
              info.isVolume != true, url.pathComponents.count > 1 else { throw RemovalError.unavailable }
        for other in games where other.id != game.id {
            if game.selection.bookmark == other.selection.bookmark || other.folderKey == folder.portKey {
                throw RemovalError.shared
            }
            if let sibling = try? Folder.restore(other.selection), overlaps(url, sibling.root) {
                throw RemovalError.shared
            }
        }
        return folder
    }

    // Only the confirmed directory is removed. Keep the bookmark's access scope alive throughout.
    static func erase(_ folder: Folder) throws {
        defer { withExtendedLifetime(folder) {} }
        if folder.root == GameDownload.installed {
            try FileManager.default.removeItem(at: folder.root)
            for name in ["partial", "progress", "repair", "repair-progress", "repair-target", "verified-catalog", GameDownload.overlayDirectory] {
                try? FileManager.default.removeItem(at: GameDownload.home.appendingPathComponent(name))
            }
            return
        }
        try removeDirectory(folder.root)
    }

    static func removeDirectory(_ root: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var failure: Error?
        var removed = false
        coordinator.coordinate(writingItemAt: root, options: .forDeleting, error: &coordinationError) { url in
            do {
                try FileManager.default.removeItem(at: url)
                removed = true
            } catch { failure = error }
        }
        if let failure { throw failure }
        if let coordinationError { throw coordinationError }
        guard removed else { throw RemovalError.unavailable }
    }

    static func without(_ id: UUID, in games: [SavedGame], defaults: UserDefaults = .standard) throws -> [SavedGame] {
        let remaining = games.filter { $0.id != id }
        try write(remaining, to: defaults)
        return remaining
    }
}
