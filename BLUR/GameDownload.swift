import Foundation
import CryptoKit

enum GameDownload {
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
        case invalid, missing, http(Int), transfer(String, String)
        var errorDescription: String? {
            switch self {
            case .transfer(let name, let message): "Не удалось скачать \(name).\n\(message)"
            case .invalid: "Файлы игры повреждены или имеют неверный формат."
            case .missing: "Файлы игры пока недоступны на GitHub."
            case .http(let code): "Ошибка GitHub (HTTP \(code))."
            }
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    struct Catalog: Decodable, Sendable {
        let tag, manifestHash: String
        let files: [String: String]
    }

    struct Status: Sendable {
        let title, file, details: String
        let fraction: Double
        var speed: String = ""
    }
    typealias Report = @MainActor @Sendable (Status) -> Void

    struct Meter {
        private var samples = [(time: Double, bytes: Int)]()
        mutating func sample(_ bytes: Int, at time: Double) -> Double? {
            samples.append((time, bytes))
            while samples.count > 2 && time - samples[1].time >= 3 { samples.removeFirst() }
            guard let first = samples.first, time - first.time >= 0.3 else { return nil }
            return Double(max(0, bytes - first.bytes)) / (time - first.time)
        }
    }

    static func amount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
    }
    static func rate(_ value: Double?) -> String {
        guard let value else { return "Замер скорости…" }
        if value < 1_000_000 { return String(format: "%.0f КБ/с", value / 1000) }
        return String(format: "%.1f МБ/с", value / 1_000_000)
    }

    struct Transfer: Sendable {
        let title: String
        let completed, total: Int
        let maximum: Int

        func status(_ name: String, received: Int, speed: Double?) -> Status {
            let bytes = completed + min(received, maximum)
            let details = total > 0 ? "\(amount(bytes)) из \(amount(total))" : amount(bytes)
            return Status(title: title, file: name, details: details,
                          fraction: total > 0 ? Double(bytes) / Double(total) : 0,
                          speed: rate(speed))
        }
    }

    // Keep the temporary file on disk. Deliver progress even when the network stops sending data.
    static func download(_ url: URL, transfer: Transfer, progress: @escaping Report) async throws -> Data {
        let name = url.lastPathComponent
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let task = URLSession.shared.downloadTask(with: request) { file, response, error in
            do {
                if let error { throw error }
                guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw Failure.invalid }
                if http.statusCode == 404 { throw Failure.missing }
                guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
                guard let file, let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= transfer.maximum else { throw Failure.invalid }
                continuation.yield(try Data(contentsOf: file, options: .mappedIfSafe))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        try Task.checkCancellation()
        await progress(transfer.status(name, received: 0, speed: nil))
        task.resume()
        let monitor = Task {
            let clock = ContinuousClock()
            let start = clock.now
            var meter = Meter()
            while !Task.isCancelled {
                let elapsed = start.duration(to: clock.now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let received = Int(task.countOfBytesReceived)
                if received > transfer.maximum { task.cancel(); break }
                let rate = meter.sample(received, at: seconds)
                await progress(transfer.status(name, received: received, speed: rate))
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
        }
        defer {
            task.cancel()
            monitor.cancel()
        }
        do {
            for try await data in stream {
                monitor.cancel()
                await monitor.value
                try Task.checkCancellation()
                return data
            }
            throw CancellationError()
        } catch {
            monitor.cancel()
            await monitor.value
            throw error
        }
    }

    private static func fetch(_ url: URL, transfer: Transfer, progress: @escaping Report) async throws -> Data {
        for attempt in 1...3 {
            do {
                return try await download(url, transfer: transfer, progress: progress)
            } catch {
                try Task.checkCancellation()
                let retry: Bool
                switch error {
                case Failure.http(let code): retry = code == 429 || (500...599).contains(code)
                case is URLError: retry = true
                default: retry = false
                }
                guard retry, attempt < 3 else {
                    throw Failure.transfer(url.lastPathComponent, error.localizedDescription)
                }
                await progress(Status(title: "Повторная загрузка", file: url.lastPathComponent,
                                      details: "Попытка \(attempt + 1) из 3",
                                      fraction: Double(transfer.completed) / Double(max(transfer.total, 1))))
                try await Task.sleep(for: .seconds(2 * attempt))
            }
        }
        throw Failure.invalid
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

    static func unpack(_ data: Data, part: Part, into staging: URL, selecting selected: Set<String>? = nil) throws {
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
            if let selected, !selected.contains(record.path) {
                position += record.length
                continue
            }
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

    static func matches(_ file: URL, _ hash: String) throws -> Bool {
        guard let input = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? input.close() }
        var state = SHA256()
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            state.update(data: block)
        }
        return state.finalize().map { String(format: "%02x", $0) }.joined() == hash
    }

    static func changed(_ catalog: Catalog, in folder: URL, progress: Report) async throws -> Set<String> {
        var changed = Set<String>()
        let count = catalog.files.count
        var last = ContinuousClock.now
        for (i, path) in catalog.files.keys.sorted().enumerated() {
            try Task.checkCancellation()
            if i == 0 || last.duration(to: .now) > .milliseconds(200) {
                await progress(Status(title: "Проверка файлов", file: path,
                                      details: "\(i + 1) из \(count)", fraction: Double(i) / Double(count)))
                last = .now
            }
            if try !matches(folder.appendingPathComponent(path), catalog.files[path]!) {
                changed.insert(path)
            }
        }
        return changed
    }

    static func install(quick: Bool = false, progress: @escaping Report) async throws -> Int {
        let index = URL(string: "https://raw.githubusercontent.com/kokoshneyne05/blur-game-files/main/catalog.json")!
        let meta = Transfer(title: "Проверка версии", completed: 0, total: 0, maximum: 16 * 1024 * 1024)
        let info = try await fetch(index, transfer: meta, progress: progress)
        let catalog = try JSONDecoder().decode(Catalog.self, from: info)
        guard catalog.tag.range(of: #"^game-v[0-9]+$"#, options: .regularExpression) != nil else { throw Failure.invalid }
        // Only a completed installation or full verification records a trusted catalog.
        let receipt = home.appendingPathComponent("verified-catalog")
        let signature = Data(digest(info).utf8)
        if quick, available, (try? Data(contentsOf: receipt)) == signature,
           ["index.html", "menu.html", "play.html"].allSatisfy({ FileManager.default.isReadableFile(atPath: installed.appendingPathComponent($0).path) }) {
            return 0
        }
        let base = URL(string: "https://github.com/kokoshneyne05/blur-game-files/releases/download/\(catalog.tag)/")!
        let raw = try await fetch(base.appendingPathComponent("manifest.json"), transfer: meta, progress: progress)
        let hash = digest(raw)
        guard hash == catalog.manifestHash else { throw Failure.invalid }
        let manifest = try JSONDecoder().decode(Manifest.self, from: raw)
        try validate(manifest)
        guard Set(manifest.parts.flatMap { $0.records.map(\.path) }) == Set(catalog.files.keys) else { throw Failure.invalid }
        let fm = FileManager.default
        var root = home
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let repair = available
        if fm.fileExists(atPath: receipt.path) { try fm.removeItem(at: receipt) }
        let needed = repair ? try await changed(catalog, in: installed, progress: progress) : Set(catalog.files.keys)
        if needed.isEmpty { try signature.write(to: receipt, options: .atomic); return 0 }
        let staging = root.appendingPathComponent(repair ? "repair" : "partial", isDirectory: true)
        let marker = root.appendingPathComponent(repair ? "repair-progress" : "progress")
        let identity = repair ? hash + digest(Data(needed.sorted().joined(separator: "\0").utf8)) : hash
        let saved = (try? String(contentsOf: marker, encoding: .utf8))?.components(separatedBy: " ") ?? []
        let parts = manifest.parts.indices.filter { i in manifest.parts[i].records.contains { needed.contains($0.path) } }
        let checkpoint = saved.count == 2 && saved[0] == identity && fm.fileExists(atPath: staging.path) ? Int(saved[1]) ?? 0 : 0
        let start = (0...parts.count).contains(checkpoint) ? checkpoint : 0
        if start == 0 {
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        }
        let total = parts.reduce(0) { $0 + manifest.parts[$1].size }
        var done = parts.prefix(start).reduce(0) { $0 + manifest.parts[$1].size }
        for (n, index) in parts.enumerated().dropFirst(start) {
            try Task.checkCancellation()
            let part = manifest.parts[index]
            let name = String(format: "part-%04d.z", index)
            let transfer = Transfer(title: "Часть \(n + 1) из \(parts.count)", completed: done, total: total, maximum: part.size)
            let data = try await fetch(base.appendingPathComponent(name), transfer: transfer, progress: progress)
            done += part.size
            await progress(Status(title: "Распаковка", file: part.records.first { needed.contains($0.path) }?.path ?? name,
                                  details: "\(amount(done)) из \(amount(total))", fraction: Double(done) / Double(total)))
            try unpack(data, part: part, into: staging, selecting: needed)
            try "\(identity) \(n + 1)".write(to: marker, atomically: true, encoding: .utf8)
        }
        let check = Catalog(tag: catalog.tag, manifestHash: hash, files: catalog.files.filter { needed.contains($0.key) })
        guard try await changed(check, in: staging, progress: progress).isEmpty else {
            try? fm.removeItem(at: marker)
            throw Failure.invalid
        }
        try Task.checkCancellation()
        if repair {
            for path in needed.sorted() {
                let target = installed.appendingPathComponent(path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let file = staging.appendingPathComponent(path)
                if fm.fileExists(atPath: target.path) {
                    _ = try fm.replaceItemAt(target, withItemAt: file)
                } else {
                    try fm.moveItem(at: file, to: target)
                }
            }
            try? fm.removeItem(at: staging)
        } else {
            guard let first = try Library.entries(in: staging).first else { throw LaunchError.noHTML }
            try Library.validate(staging, first)
            try fm.moveItem(at: staging, to: installed)
        }
        try? fm.removeItem(at: marker)
        try signature.write(to: receipt, options: .atomic)
        return needed.count
    }
}
