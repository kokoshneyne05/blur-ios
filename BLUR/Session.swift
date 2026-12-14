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

// One scope per open folder, retained by the server until its final client has stopped.
final class Folder: Sendable {
    let root: URL
    let bookmark: Data
    var portKey: String {
        "port." + Data(SHA256.hash(data: Data(root.path.utf8))).base64EncodedString()
    }

    init(_ url: URL, reuse: Data? = nil) throws {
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
        var stale = false
        let url = try URL(resolvingBookmarkData: selection.bookmark, options: [],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if stale { log.info("Refreshing stale game bookmark") }
        return try Folder(url, reuse: stale ? nil : selection.bookmark)
    }

    deinit { root.stopAccessingSecurityScopedResource() }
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

    static func start(_ folder: Folder, preferred: UInt16) throws -> Listener {
        try Listener(root: folder.root, preferred: preferred, owner: folder, failure: reportFailure)
    }

    private static let reportFailure: BlurFailure = { port, status, path, alert in
        // Copy the server-owned string synchronously before the C worker returns.
        let relative = path.flatMap { String(validatingUTF8: $0) }.map { String($0.prefix(240)) } ?? ""
        Task { @MainActor in
            NotificationCenter.default.post(name: .blurFailure, object: nil,
                     userInfo: ["port":port, "status":status, "path":relative, "alert":alert])
        }
    }
}
