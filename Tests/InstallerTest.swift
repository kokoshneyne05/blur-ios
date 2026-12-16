import Foundation

@main
struct DownloadTest {
    static func main() throws {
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
        let unsafe = GameDownload.Record(path: "../escape", offset: 0, length: 1)
        let bad = GameDownload.Part(sha256: "", size: 1, records: [unsafe])
        do {
            try GameDownload.validate(.init(version: 1, parts: [bad]))
            fatalError("Unsafe path accepted")
        } catch GameDownload.Failure.invalid {}
    }
}
