import Foundation
import CryptoKit

enum GameDownload {
    private static let base = URL(string: "https://github.com/kokoshneyne05/blur-game-files/releases/download/game-v1/")!
    private static let limit = 32 * 1024 * 1024
    static var home: URL { URL.applicationSupportDirectory.appendingPathComponent("game-v1", isDirectory: true) }
    static var installed: URL { home.appendingPathComponent("BLUR", isDirectory: true) }
    static var available: Bool { FileManager.default.fileExists(atPath: installed.path) }

    struct Manifest: Decodable, Sendable {
        let version: Int
        let parts: [Part]
    }
    struct Part: Decodable, Sendable {
        let sha256: String
        let size: Int
        let records: [Record]
    }
    struct Record: Decodable, Sendable {
        let path: String
        let offset, length: Int
    }
    enum Failure: LocalizedError {
        case invalid, missing, http(Int)
        var errorDescription: String? {
            switch self {
            case .invalid: "Файлы игры повреждены или имеют неверный формат."
            case .missing: "Файлы игры пока недоступны на GitHub."
            case .http(let code): "Ошибка GitHub (HTTP \(code))."
            }
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func fetch(_ name: String, maximum: Int) async throws -> Data {
        let (file, response) = try await URLSession.shared.download(from: base.appendingPathComponent(name))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw Failure.invalid }
        if http.statusCode == 404 { throw Failure.missing }
        guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= maximum else { throw Failure.invalid }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }

    static func validate(_ manifest: Manifest) throws {
        guard manifest.version == 1, (1...999).contains(manifest.parts.count) else { throw Failure.invalid }
        var ends = [String: Int]()
        var names = Set<String>()
        for part in manifest.parts {
            guard (1...(limit + 65536)).contains(part.size), !part.records.isEmpty else { throw Failure.invalid }
            var remaining = limit
            for record in part.records {
                let name = record.path
                guard !name.contains("\\"), !name.utf8.contains(0),
                      name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
                      (0...remaining).contains(record.length),
                      record.offset == ends[name, default: 0] else { throw Failure.invalid }
                if record.offset == 0 && !names.insert(name.lowercased()).inserted { throw Failure.invalid }
                ends[name] = record.offset + record.length
                remaining -= record.length
            }
        }
    }

    static func unpack(_ data: Data, part: Part, into staging: URL) throws {
        guard data.count == part.size, digest(data) == part.sha256 else { throw Failure.invalid }
        let count = part.records.reduce(0) { $0 + $1.length }
        var bytes = Data(count: max(1, count))
        var size = uLongf(bytes.count)
        let result = bytes.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                uncompress(out.bindMemory(to: Bytef.self).baseAddress, &size,
                           src.bindMemory(to: Bytef.self).baseAddress, uLong(data.count))
            }
        }
        guard result == Z_OK, size == count else { throw Failure.invalid }
        var position = 0
        for record in part.records {
            try Task.checkCancellation()
            let url = staging.appendingPathComponent(record.path)
            let fm = FileManager.default
            if record.offset == 0 {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            guard try file.seekToEnd() >= UInt64(record.offset) else { throw Failure.invalid }
            try file.truncate(atOffset: UInt64(record.offset))
            try file.seek(toOffset: UInt64(record.offset))
            try file.write(contentsOf: bytes[position..<(position + record.length)])
            position += record.length
        }
    }

    static func install(progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> URL {
        if available { return installed }
        let raw = try await fetch("manifest.json", maximum: 16 * 1024 * 1024)
        let manifest = try JSONDecoder().decode(Manifest.self, from: raw)
        try validate(manifest)
        let fm = FileManager.default
        var root = home
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let staging = root.appendingPathComponent("partial", isDirectory: true)
        let marker = root.appendingPathComponent("progress")
        let hash = digest(raw)
        let saved = (try? String(contentsOf: marker, encoding: .utf8))?.components(separatedBy: " ") ?? []
        let start = saved.count == 2 && saved[0] == hash && fm.fileExists(atPath: staging.path) ? Int(saved[1]) ?? 0 : 0
        if start == 0 {
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        }
        let total = manifest.parts.count
        for (index, part) in manifest.parts.enumerated().dropFirst(start) {
            try Task.checkCancellation()
            await progress(index, total)
            let data = try await fetch(String(format: "part-%04d.z", index), maximum: part.size)
            try unpack(data, part: part, into: staging)
            try "\(hash) \(index + 1)".write(to: marker, atomically: true, encoding: .utf8)
        }
        await progress(total, total)
        let entries = try Library.entries(in: staging)
        guard let first = entries.first else { throw LaunchError.noHTML }
        try Library.validate(staging, first)
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: installed)
        try? fm.removeItem(at: marker)
        return installed
    }
}
