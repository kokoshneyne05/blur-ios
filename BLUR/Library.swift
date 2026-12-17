import Foundation

enum LaunchError: LocalizedError {
    case access, noHTML, invalid, busy, server, load, terminated, resource
    var errorDescription: String? {
        switch self {
        case .access: "Папка недоступна или разрешение на чтение утрачено. Выберите папку заново."
        case .noHTML: "В папке и её подпапках не найден HTML-файл."
        case .invalid: "Стартовый HTML-файл отсутствует, недоступен или повреждён."
        case .busy: "Порт игры занят. Повторите запуск или используйте другой порт. На другом порту прежние сохранения могут быть недоступны."
        case .server: "Не удалось запустить локальный сервер."
        case .load: "Страница игры не загрузилась. Проверьте стартовый файл и ресурсы."
        case .terminated: "iOS завершила процесс игры. Можно запустить её снова."
        case .resource: "Не удалось прочитать игровой ресурс. Проверьте комплектность файлов игры."
        }
    }
}

enum Library {
    private static func rank(_ name: String) -> Int? {
        let lower = name.lowercased()
        if lower == "index.html" { return 0 }
        if lower == "index.htm" { return 1 }
        return lower.hasSuffix(".html") || lower.hasSuffix(".htm") ? 2 : nil
    }

    // Only keep the best group. Never read the contents of game assets while searching.
    static func entries(in root: URL) throws -> [String] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var pending: [(URL, String)] = [(root, "")]
        var best = 3
        var hits: [String] = []
        var unreadable = false
        while let (folder, prefix) = pending.popLast() {
            try Task.checkCancellation()
            let items: [URL]
            do {
                items = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
            } catch {
                if prefix.isEmpty { throw LaunchError.access }
                unreadable = true
                continue
            }
            for item in items {
                try Task.checkCancellation()
                guard let values = try? item.resourceValues(forKeys: keys),
                      values.isSymbolicLink != true else { continue }
                let name = item.lastPathComponent
                if values.isDirectory == true {
                    pending.append((item, prefix + name + "/"))
                } else if values.isRegularFile == true, let priority = rank(name), priority <= best {
                    if priority < best { hits.removeAll(); best = priority }
                    hits.append(prefix + name)
                }
            }
            if prefix.isEmpty && !hits.isEmpty { break }
        }
        guard !hits.isEmpty else { throw unreadable ? LaunchError.access : LaunchError.noHTML }
        return hits.sorted()
    }

    static func validate(_ root: URL, _ file: String) throws {
        guard FileManager.default.isReadableFile(atPath: root.path) else { throw LaunchError.access }
        guard blur_valid_html(root.path, file) else { throw LaunchError.invalid }
    }

    static func address(_ port: UInt16, _ file: String) throws -> URL {
        var url = URLComponents()
        url.scheme = "http"
        url.host = "127.0.0.1"
        url.port = Int(port)
        url.path = "/" + file
        guard let result = url.url else { throw LaunchError.invalid }
        return result
    }
}


struct OnlineEndpoint: Sendable {
    static var bundled: OnlineEndpoint? {
        let backup = Bundle.main.url(forResource: "BLURRaceServer", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        guard let address = backup ?? (Bundle.main.object(forInfoDictionaryKey: "BLURRaceServer") as? String),
              let endpoint = OnlineEndpoint(address),
              endpoint.origin == "wss://blur-private-online.kiskavgorod.workers.dev",
              endpoint.url.path.range(of: #"^/match/[A-Za-z0-9_-]{32,100}$"#, options: .regularExpression) != nil
        else { return nil }
        return endpoint
    }

    let url: URL
    let origin: String

    init?(_ raw: String) {
        guard raw.utf8.count <= 512,
              var c = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme?.lowercased() == "wss", let host = c.host?.lowercased(),
              host.utf8.count <= 253,
              host.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$"#, options: .regularExpression) != nil,
              c.user == nil, c.password == nil, c.fragment == nil, c.query == nil,
              (1...65535).contains(c.port ?? 443) else { return nil }
        c.scheme = "wss"
        c.host = host
        if c.port == 443 { c.port = nil }
        if c.path.isEmpty { c.path = "/" }
        guard let u = c.url else { return nil }
        url = u
        origin = "wss://" + host + (c.port.map { ":\($0)" } ?? "")
    }
}
