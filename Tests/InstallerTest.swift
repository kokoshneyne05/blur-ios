import Foundation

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
        let unsafe = GameDownload.Record(path: "../escape", offset: 0, length: 1)
        let bad = GameDownload.Part(sha256: "", size: 1, records: [unsafe])
        do {
            try GameDownload.validate(.init(version: 1, parts: [bad]))
            fatalError("Unsafe path accepted")
        } catch GameDownload.Failure.invalid {}
    }
}
