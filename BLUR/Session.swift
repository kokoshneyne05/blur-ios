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
    var onlineURL: String? = nil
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
        try Listener(root: folder.root, preferred: preferred, owner: folder, onlineOrigin: onlineOrigin, failure: reportFailure)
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
