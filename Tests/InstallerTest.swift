import Foundation
import CryptoKit

@main
struct DownloadTest {
    static func main() async throws {
        let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let manifest = try JSONDecoder().decode(GameDownload.Manifest.self,
                                                 from: Data(contentsOf: base.appendingPathComponent("release/manifest.json")))
        try GameDownload.validate(manifest)
        let staging = base.appendingPathComponent("staging")
        for (index, part) in manifest.parts.enumerated() {
            let input = base.appendingPathComponent(String(format: "release/part-%04d.z", index))
            let data = try Data(contentsOf: input)
            try GameDownload.unpack(data, part: part, into: staging)
            // Replay the part to simulate termination before checkpointing.
            try GameDownload.unpack(data, part: part, into: staging)
            do {
                try GameDownload.unpack(Data(data.reversed()), part: part, into: staging)
                fatalError("Corruption accepted")
            } catch GameDownload.Failure.invalid {}
        }
        let catalog = try JSONDecoder().decode(GameDownload.Catalog.self, from: Data(contentsOf: base.appendingPathComponent("catalog.json")))
        let report: GameDownload.Report = { _ in }
        let fresh = try await GameDownload.changed(catalog, in: staging, progress: report)
        precondition(fresh.isEmpty)
        let target = staging.appendingPathComponent("test.bin")
        try Data(repeating: 0, count: 65536).write(to: target)
        try FileManager.default.removeItem(at: staging.appendingPathComponent("index.html"))
        let damaged = try await GameDownload.changed(catalog, in: staging, progress: report)
        precondition(damaged == ["index.html", "test.bin"])
        let repair = base.appendingPathComponent("repair")
        for (index, part) in manifest.parts.enumerated() where part.records.contains(where: { damaged.contains($0.path) }) {
            let input = base.appendingPathComponent(String(format: "release/part-%04d.z", index))
            try GameDownload.unpack(Data(contentsOf: input), part: part, into: repair, selecting: damaged)
        }
        let repairedNames = try FileManager.default.contentsOfDirectory(atPath: repair.path)
        precondition(Set(repairedNames) == damaged)
        for name in damaged {
            let destination = staging.appendingPathComponent(name)
            let file = repair.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: file)
            } else {
                try FileManager.default.moveItem(at: file, to: destination)
            }
        }
        let final = try await GameDownload.changed(catalog, in: staging, progress: report)
        precondition(final.isEmpty)
        var meter = GameDownload.Meter()
        precondition(meter.sample(0, at: 0) == nil)
        precondition(meter.sample(500000, at: 0.5) == 1_000_000)
        precondition(meter.sample(500000, at: 4) == 0)
        print("Selective repair and download rate checks passed")
        let suite = "BLUR-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let selected = Selection(bookmark: Data([1]), file: "index.html", port: 12345)
        let a = SavedGame(id: UUID(), title: "Game", selection: selected, folderKey: nil)
        let b = SavedGame(id: UUID(), title: "Game", selection: selected, folderKey: nil)
        try GameShelf.write([a,b], to: defaults)
        let left = try GameShelf.without(a.id, in: [a,b], defaults: defaults)
        precondition(left.map(\.id) == [b.id] && GameShelf.read(from: defaults).first?.id == b.id)
        precondition(FileManager.default.fileExists(atPath: target.path))
        _ = try GameShelf.without(b.id, in: left, defaults: defaults)
        precondition(GameShelf.read(from: defaults).isEmpty)
        let copy = base.appendingPathComponent("to-delete")
        try FileManager.default.copyItem(at: staging, to: copy)
        precondition(GameShelf.overlaps(copy, copy))
        precondition(GameShelf.overlaps(copy.appendingPathComponent("assets"), copy))
        precondition(!GameShelf.overlaps(copy, staging))
        try GameShelf.removeDirectory(copy)
        precondition(!FileManager.default.fileExists(atPath: copy.path))
        precondition(FileManager.default.fileExists(atPath: target.path))
        print("Shelf persistence, list-only and coordinated folder removal passed")
        try await checkOverlay(in: base.appendingPathComponent("managed"), report: report)
        let unsafe = GameDownload.Record(path: "../escape", offset: 0, length: 1)
        let bad = GameDownload.Part(sha256: "", size: 1, records: [unsafe])
        do {
            try GameDownload.validate(.init(version: 1, parts: [bad]))
            fatalError("Unsafe path accepted")
        } catch GameDownload.Failure.invalid {}
    }
}


private actor OverlayFixture {
    var requests: [URL] = []
    let payloads: [String: Data]

    init(_ payloads: [String: Data]) { self.payloads = payloads }

    func fetch(_ url: URL, transfer: GameDownload.Transfer) throws -> Data {
        guard url.scheme == "https", url.host == "blur.abdm.dpdns.org",
              url.path.hasPrefix("/updates/"), let data = payloads[url.path], data.count <= transfer.maximum
        else { throw GameDownload.Failure.invalid }
        requests.append(url)
        return data
    }

    var requestCount: Int { requests.count }
}

private func checkOverlay(in home: URL, report: @escaping GameDownload.Report) async throws {
    let a = Data("export const version = 1;".utf8)
    let b = Data("export const version = 2;".utf8)
    let extra = Data("/* website override only */".utf8)
    let fetches = OverlayFixture(["/updates/live-one/engine/example.js": a, "/updates/live-one/test.css": extra,
                                  "/updates/live-two/engine/example.js": b, "/updates/bad/engine/example.js": a])
    let fetch: @Sendable (URL, GameDownload.Transfer) async throws -> Data = { url, transfer in
        try await fetches.fetch(url, transfer: transfer)
    }
    func manifest(_ release: String, _ files: [(String, Data)]) throws -> Data {
        let entries = files.map { path, data -> [String: Any] in
            ["path": path, "size": data.count,
             "hash": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()]
        }
        return try JSONSerialization.data(withJSONObject: ["schema": 1, "release": release, "files": entries],
                                          options: [.sortedKeys])
    }
    precondition(GameDownload.base.host == "raw.githubusercontent.com")
    precondition(GameDownload.overlayIndex.absoluteString == "https://blur.abdm.dpdns.org/game-updates.json")
    let previous = try manifest("live-one", [("engine/example.js", a), ("test.css", extra)])
    let current = try manifest("live-two", [("engine/example.js", b)])
    let initial = try await GameDownload.stageOverlay(previous, at: home, progress: report, download: fetch)
    precondition(initial == 2)
    let before = GameDownload.activeOverlay(at: home)!
    let first = try Data(contentsOf: before.appendingPathComponent("engine/example.js"))
    precondition(first == a)
    let same = try await GameDownload.stageOverlay(previous, at: home, progress: report, download: fetch)
    precondition(same == 0 && GameDownload.activeOverlay(at: home) == before)
    let switched = try await GameDownload.stageOverlay(current, at: home, progress: report, download: fetch)
    let active = GameDownload.activeOverlay(at: home)!
    let second = try Data(contentsOf: active.appendingPathComponent("engine/example.js"))
    precondition(switched == 1 && active != before && second == b)
    precondition(!FileManager.default.fileExists(atPath: active.appendingPathComponent("test.css").path))
    precondition(FileManager.default.fileExists(atPath: before.appendingPathComponent("test.css").path))
    let corrupted = try manifest("bad", [("engine/example.js", Data("export const version = 3;".utf8))])
    do {
        _ = try await GameDownload.stageOverlay(corrupted, at: home, progress: report, download: fetch)
        fatalError("Changed bytes accepted")
    } catch GameDownload.Failure.invalid {}
    for bad in [
        try manifest("bad", [("../escape.js", a)]),
        try manifest("bad", [("engine/example.js", a), ("ENGINE/EXAMPLE.JS", b)]),
        try manifest("bad", [("native.dylib", b)]),
        try manifest("bad", [("bad.js", Data(count: 4 * 1024 * 1024 + 1))])
    ] {
        do {
            _ = try await GameDownload.stageOverlay(bad, at: home, progress: report, download: fetch)
            fatalError("Malformed manifest accepted")
        } catch GameDownload.Failure.invalid {}
    }
    let count = await fetches.requestCount
    precondition(count == 4 && GameDownload.activeOverlay(at: home) == active)
    print("Pinned file sources; overlay first download, no-op, new version, stale override removal and corruption rollback passed")
}
