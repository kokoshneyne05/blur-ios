import Foundation
import CryptoKit

enum GameDownload {
    private static let limit = 32 * 1024 * 1024
    private static let metadataLimit = 2 * 1024 * 1024
    private static let overlayMetadataLimit = 128 * 1024
    // Exact pinned catalog and data source used by the Elena web launcher.
    static let base = URL(string: "https://raw.githubusercontent.com/kokoshneyne05/blur-game-files/542f77981c181717ce45b528e3ffd163f2e8ea1d/")!
    static let catalogHash = "37811216ae2b21ae8993840613c3e47962be76d0ef987171fdde9a66d530cc37"
    static let release = "game-v2"
    static let updates = URL(string: "https://blur.abdm.dpdns.org/")!
    static let overlayIndex = updates.appendingPathComponent("game-updates.json")
    static let overlayDirectory = "web-overrides"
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
        case invalid, missing, incompatible, http(Int), transfer(String, String)
        var errorDescription: String? {
            switch self {
            case .transfer(let name, let message): "Не удалось скачать \(name).\n\(message)"
            case .invalid: "Файлы игры повреждены или имеют неверный формат."
            case .missing: "Файл игры пока недоступен."
            case .incompatible: "В сохранённой версии не хватает файлов запуска. Папка не изменена."
            case .http(let code): "Сервер файлов вернул HTTP \(code)."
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
                guard let http = response as? HTTPURLResponse, http.url == url, url.scheme == "https" else { throw Failure.invalid }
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
            guard (1...(limit + 65536)).contains(part.size), (1...25000).contains(part.records.count), isHash(part.sha256) else { throw Failure.invalid }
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
        let count = try await installBase(quick: quick, progress: progress)
        // The base is immutable, but the live overlay is always fetched anew on both paths.
        let meta = Transfer(title: "Проверка обновлений", completed: 0, total: 0, maximum: overlayMetadataLimit)
        let index = try await fetch(overlayIndex, transfer: meta, progress: progress)
        let downloaded = try await stageOverlay(index, at: home, progress: progress) { url, transfer in
            try await fetch(url, transfer: transfer, progress: progress)
        }
        return count + downloaded
    }

    private static func installBase(quick: Bool, progress: @escaping Report) async throws -> Int {
        let receipt = home.appendingPathComponent("verified-catalog")
        let repairing = home.appendingPathComponent("repair-target")
        let signature = Data(catalogHash.utf8)
        let fm = FileManager.default
        if available {
            let ready = ["index.html", "menu.html", "play.html"]
                .allSatisfy { fm.isReadableFile(atPath: installed.appendingPathComponent($0).path) }
            let known = (try? Data(contentsOf: receipt)) == signature
            let pending = (try? Data(contentsOf: repairing)) == signature
            if known, quick, ready, !pending { return 0 }
            if !known && !pending {
                // Older builds may have verified a different release (for example v4). Do not
                // reinterpret it as a damaged v2 install or silently overwrite its data.
                guard ready else { throw Failure.incompatible }
                await progress(Status(title: "Проверка обновлений", file: "",
                                      details: "Установленная версия сохранена.", fraction: 0))
                return 0
            }
        }
        let meta = Transfer(title: "Проверка версии", completed: 0, total: 0, maximum: metadataLimit)
        let info = try await fetch(base.appendingPathComponent("catalog.json"), transfer: meta, progress: progress)
        guard digest(info) == catalogHash else { throw Failure.invalid }
        let catalog = try JSONDecoder().decode(Catalog.self, from: info)
        guard catalog.tag == release, isHash(catalog.manifestHash),
              (1...25000).contains(catalog.files.count), catalog.files.values.allSatisfy(isHash),
              catalog.files["index.html"] != nil, catalog.files["menu.html"] != nil, catalog.files["play.html"] != nil
        else { throw Failure.invalid }
        let base = Self.base.appendingPathComponent(catalog.tag, isDirectory: true)
        let raw = try await fetch(base.appendingPathComponent("manifest.json"), transfer: meta, progress: progress)
        let hash = digest(raw)
        guard hash == catalog.manifestHash else { throw Failure.invalid }
        let manifest = try JSONDecoder().decode(Manifest.self, from: raw)
        try validate(manifest)
        guard Set(manifest.parts.flatMap { $0.records.map(\.path) }) == Set(catalog.files.keys) else { throw Failure.invalid }
        var root = home
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let repair = available
        let needed = repair ? try await changed(catalog, in: installed, progress: progress) : Set(catalog.files.keys)
        if needed.isEmpty {
            try signature.write(to: receipt, options: .atomic)
            try? fm.removeItem(at: repairing)
            return 0
        }
        if repair { try signature.write(to: repairing, options: .atomic) }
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
        try? fm.removeItem(at: repairing)
        return needed.count
    }

    private static func isHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    struct Overlay: Decodable, Sendable {
        struct Item: Decodable, Sendable {
            let path, hash: String
            let size: Int
        }
        let schema: Int
        let release: String
        let files: [Item]

        func validate() throws {
            guard schema == 1, (1...200).contains(files.count),
                  release.range(of: #"\A[a-z0-9][a-z0-9-]{0,62}\z"#, options: .regularExpression) != nil else {
                throw Failure.invalid
            }
            var paths = Set<String>(), total = 0
            for file in files {
                guard file.path.utf8.count <= 200,
                      file.path.range(of: #"\A(?:[a-zA-Z0-9_-]+/)*[a-zA-Z0-9_.-]+\.(?:html?|m?js|css|json)\z"#,
                                      options: .regularExpression) != nil,
                      paths.insert(file.path.lowercased()).inserted,
                      (1...(4 * 1024 * 1024)).contains(file.size), GameDownload.isHash(file.hash) else {
                    throw Failure.invalid
                }
                total += file.size
            }
            guard total <= 24 * 1024 * 1024 else { throw Failure.invalid }
        }

        func url(for path: String) -> URL {
            path.split(separator: "/").reduce(updates.appendingPathComponent("updates").appendingPathComponent(release)) {
                $0.appendingPathComponent(String($1))
            }
        }
    }

    private struct ActiveOverlay: Codable, Sendable {
        let manifestHash: String
        let directory: String

        static func validDirectory(_ name: String) -> Bool {
            name.range(of: #"\Asnapshot-[0-9a-f]{32}\z"#, options: .regularExpression) != nil
        }

        static func read(from root: URL) -> ActiveOverlay? {
            guard let data = try? Data(contentsOf: root.appendingPathComponent("active.json")), data.count <= 512,
                  let marker = try? JSONDecoder().decode(ActiveOverlay.self, from: data),
                  GameDownload.isHash(marker.manifestHash), validDirectory(marker.directory) else { return nil }
            let folder = root.appendingPathComponent(marker.directory, isDirectory: true)
            guard let attrs = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  attrs.isDirectory == true, attrs.isSymbolicLink != true else { return nil }
            return marker
        }
    }

    // Only the managed copy gets overlay data; folders the user picked remain read-only.
    static func activeOverlay(at gameHome: URL = home) -> URL? {
        let root = gameHome.appendingPathComponent(overlayDirectory, isDirectory: true)
        return ActiveOverlay.read(from: root).map { root.appendingPathComponent($0.directory, isDirectory: true) }
    }

    private static func content(in folder: URL?, item: Overlay.Item) -> Data? {
        guard let file = folder?.appendingPathComponent(item.path),
              let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attrs.isRegularFile == true, attrs.isSymbolicLink != true, attrs.fileSize == item.size,
              let data = try? Data(contentsOf: file), data.count == item.size, digest(data) == item.hash else { return nil }
        return data
    }

    // Activate a complete verified snapshot with a single atomic marker write. Old snapshots
    // don't modify installed data or the loopback origin that stores player progress.
    static func stageOverlay(_ index: Data, at gameHome: URL, progress: @escaping Report,
                             download: @Sendable (URL, Transfer) async throws -> Data) async throws -> Int {
        guard index.count <= overlayMetadataLimit else { throw Failure.invalid }
        let overlay = try JSONDecoder().decode(Overlay.self, from: index)
        try overlay.validate()
        try Task.checkCancellation()
        let fm = FileManager.default
        let root = gameHome.appendingPathComponent(overlayDirectory, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let prior = ActiveOverlay.read(from: root)
        let source = prior.map { root.appendingPathComponent($0.directory, isDirectory: true) }
        let hash = digest(index)
        if prior?.manifestHash == hash, overlay.files.allSatisfy({ content(in: source, item: $0) != nil }) { return 0 }

        let name = "snapshot-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let dest = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        var committed = false
        defer { if !committed { try? fm.removeItem(at: dest) } }
        let total = overlay.files.reduce(0) { $0 + $1.size }
        var done = 0, count = 0
        for item in overlay.files {
            try Task.checkCancellation()
            let data: Data
            if let cached = content(in: source, item: item) {
                data = cached
            } else {
                data = try await download(overlay.url(for: item.path),
                                          Transfer(title: "Обновление файлов", completed: done, total: total, maximum: item.size))
                guard data.count == item.size, digest(data) == item.hash else { throw Failure.invalid }
                count += 1
            }
            let output = dest.appendingPathComponent(item.path)
            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: output, options: .atomic)
            done += data.count
        }
        try Task.checkCancellation()
        try JSONEncoder().encode(ActiveOverlay(manifestHash: hash, directory: name))
            .write(to: root.appendingPathComponent("active.json"), options: .atomic)
        committed = true
        // At most the current and previous snapshots remain. Failure never removes a known-good set.
        for old in (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        where ActiveOverlay.validDirectory(old) && old != name && old != prior?.directory {
            try? fm.removeItem(at: root.appendingPathComponent(old, isDirectory: true))
        }
        return count
    }
}
