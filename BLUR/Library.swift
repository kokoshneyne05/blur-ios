import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LaunchError: LocalizedError {
    case access, noHTML, invalid, busy, server, load, terminated, resource
    var errorDescription: String? {
        switch self {
        case .access: "Папка недоступна или разрешение на чтение утрачено. Проверьте файлы BLUR."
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


/// No password, backend key, or bearer ticket is ever packaged in the app.
enum RaceOnline {
    static let origin = "wss://blur.abdm.dpdns.org"
    static let loginURL = URL(string: "https://blur.abdm.dpdns.org/web/auth")!
    // net/transport.js persists its URL along with room resume state. Give it a stable,
    // NON-secret routing marker, never the rotating bearer or the old server master key.
    static let marker = origin + "/match/native-ios-room-session-routing-marker"
    static func offersOnline(root: URL, file: String) -> Bool {
        let dir = (file as NSString).deletingLastPathComponent
        let play = dir.isEmpty ? "play.html" : (dir as NSString).appendingPathComponent("play.html")
        return blur_valid_html(root.path, play)
    }
    struct Ticket: Decodable, Sendable {
        let ticket: String
        let expiresAt: Int64
        func usable(at now: Date = Date()) -> Bool {
            let time = Int64(now.timeIntervalSince1970 * 1000)
            let fields = ticket.split(separator: "_", omittingEmptySubsequences: false)
            let isHex: (UInt8) -> Bool = { (48...57).contains($0) || (97...102).contains($0) }
            return ticket.utf8.count <= 106 && fields.count == 4 && fields[0] == "v1"
                && (8...10).contains(fields[1].utf8.count)
                && fields[1].utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
                && Int64(fields[1], radix: 36) == expiresAt
                && fields[2].utf8.count == 24 && fields[3].utf8.count == 64
                && fields[2].utf8.allSatisfy(isHex) && fields[3].utf8.allSatisfy(isHex)
                && expiresAt > time && expiresAt <= time + 24 * 60 * 60 * 1000
        }

        func script(port: UInt16) -> String {
            // Fixed host + grammar-validated ASCII ticket; no arbitrary JS literals.
            guard usable() else { return "" }
            return """
            (() => {
                if (location.origin !== "http://127.0.0.1:\(port)") return;
                const marker = "\(RaceOnline.marker)";
                const target = "\(RaceOnline.origin)/web/match/\(ticket)";
                Object.defineProperty(window, "GC_BLUR_NET", {get: () => false, set: () => {}});
                const NativeSocket = window.WebSocket;
                class GameSocket extends NativeSocket {
                    constructor(address, protocols) {
                        const match = address === marker || (address instanceof URL && address.href === marker);
                        const destination = match ? target : address;
                        super(...(protocols === undefined ? [destination] : [destination, protocols]));
                        if (!match) return;
                        const report = info => {
                            try { window.webkit.messageHandlers.blurDiagnostic.postMessage({
                                type: "network", target: "blur.abdm.dpdns.org", info
                            }); } catch {}
                        };
                        this.addEventListener("open", () => report("Соединение установлено"));
                        this.addEventListener("error", () => report("Не удалось подключиться по WebSocket"));
                        this.addEventListener("close", event => {
                            if (!event.wasClean) report("Соединение прервано · " + event.code);
                        });
                    }
                    get url() { const u = super.url; return u === target ? marker : u; }
                }
                Object.defineProperty(window, "WebSocket", {value: GameSocket, writable: false, configurable: false});
                const page = new URL(location.href);
                page.searchParams.set("netsrv", marker);
                history.replaceState(history.state, "", page.href);
                for (const [storage, key] of [[sessionStorage,"blur.net"],[localStorage,"blur.net.resume"]]) {
                    try {
                        const room = JSON.parse(storage.getItem(key) || "null");
                        if (room && room.url !== marker) storage.removeItem(key);
                    } catch (_) {}
                }
            })();
            """
        }
    }

    enum Failure: LocalizedError {
        case wrongPassword, limited, unavailable, invalidSession
        var errorDescription: String? {
            switch self {
            case .wrongPassword: "Неверный пароль онлайна."
            case .limited: "Слишком много попыток. Попробуйте позже."
            case .unavailable: "Не удалось связаться с сервером гонок."
            case .invalidSession: "Сервер не вернул действительный пропуск в онлайн."
            }
        }
    }

    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func loginRequest(password: String, port: UInt16) throws -> URLRequest {
        guard port != 0, !password.isEmpty, password.utf8.count <= 100 else { throw Failure.wrongPassword }
        var request = URLRequest(url: loginURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("http://127.0.0.1:\(port)", forHTTPHeaderField: "Origin")
        request.httpBody = try JSONEncoder().encode(["password": password])
        return request
    }

    static func parse(_ data: Data, _ response: URLResponse, now: Date = Date()) throws -> Ticket {
        guard let http = response as? HTTPURLResponse, http.url == loginURL else { throw Failure.unavailable }
        switch http.statusCode {
        case 401, 403: throw Failure.wrongPassword
        case 429: throw Failure.limited
        case 200: break
        default: throw Failure.unavailable
        }
        guard data.count <= 4096,
              let value = try? JSONDecoder().decode(Ticket.self, from: data), value.usable(at: now) else { throw Failure.invalidSession }
        return value
    }

    static func login(password: String, port: UInt16, configuration: URLSessionConfiguration = .ephemeral) async throws -> Ticket {
        let request = try loginRequest(password: password, port: port)
        let config = configuration
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            return try parse(data, response)
        } catch let error as Failure { throw error }
        catch { try Task.checkCancellation(); throw Failure.unavailable }
    }
}
