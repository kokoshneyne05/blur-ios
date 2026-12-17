import UIKit
import WebKit
import UniformTypeIdentifiers
import OSLog

private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached(priority: .userInitiated, operation: work)
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: { task.cancel() }
}

@MainActor
final class Launcher: UIViewController, UIDocumentPickerDelegate, WKNavigationDelegate, UITableViewDataSource, UITableViewDelegate {
    static let shortcut = "com.personal.blurlauncher.choose"
    var pickOnLaunch = false
    private var started = false
    private var active = false
    private var loading = false
    private var playing = false
    private var pendingFailure: (LaunchError, (() -> Void)?)?
    private var operation: Task<Void, Never>?
    private var session: Session?
    private var web: WKWebView?
    private var retryAction: (() -> Void)?
    private var games: [SavedGame] = []
    private var currentGame: UUID?
    private let shelf = UIView()
    private let table = UITableView(frame: .zero, style: .plain)
    private let empty = UILabel()
    private var backButton: UIButton?
    private var firstMissingScript = false
    private var diagnostics: [String] = []
    private var diagnosticStart = Date()
    private let diagnosticButton = UIButton(type: .system)

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        games = GameShelf.read()
        installShelf()
        NotificationCenter.default.addObserver(self, selector: #selector(localFailure(_:)),
                                               name: .blurFailure, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !started {
            started = true
            if pickOnLaunch { choose() }
        } else {
            showPending()
        }
    }

    func choose() {
        guard !removingGame else { return }
        guard started, viewIfLoaded?.window != nil else { pickOnLaunch = true; return }
        if presentedViewController is UIDocumentPickerViewController { return }
        operation?.cancel()
        pendingFailure = nil
        if presentedViewController != nil {
            dismiss(animated: false) { [weak self] in self?.choose() }
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.modalPresentationStyle = .fullScreen
        present(picker, animated: false)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        afterPicker(controller) { [weak self] in self?.resumePrevious() }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        afterPicker(controller) { [weak self] in
            guard let url = urls.first else { self?.resumePrevious(); return }
            self?.scan(url)
        }
    }

    private func afterPicker(_ picker: UIViewController, _ completion: @escaping @MainActor @Sendable () -> Void) {
        if let transition = picker.transitionCoordinator, transition.isAnimated,
           transition.animate(alongsideTransition: nil, completion: { _ in completion() }) { return }
        if picker.presentingViewController != nil {
            picker.dismiss(animated: false, completion: completion)
        } else { completion() }
    }

    private func resumePrevious() {
        if let currentGame, playing {
            retryAction = { [weak self] in self?.restore(currentGame) }
            showPending()
        } else {
            showShelf()
        }
    }

    private func restore(_ id: UUID) {
        guard let game = games.first(where: { $0.id == id }) else { showShelf(); return }
        let selection = game.selection
        operation?.cancel()
        retryAction = { [weak self] in self?.restore(id) }
        operation = Task { [weak self] in
            do {
                let folder = try await background { try Folder.restore(selection) }
                try Task.checkCancellation()
                self?.open(folder, selection.file, gameID: id, preferred: selection.port)
            } catch { if !Task.isCancelled { self?.fail(.access) } }
        }
    }

    private func scan(_ url: URL) {
        operation?.cancel()
        retryAction = { [weak self] in self?.scan(url) }
        operation = Task { [weak self] in
            do {
                let (folder, paths) = try await background {
                    let folder = try Folder(url)
                    return (folder, try Library.entries(in: folder.root))
                }
                try Task.checkCancellation()
                guard let self else { return }
                if paths.count == 1 { open(folder, paths[0]); return }
                let list = UIAlertController(title: "Выберите стартовый файл", message: nil, preferredStyle: .alert)
                for path in paths {
                    list.addAction(UIAlertAction(title: path, style: .default) { [weak self] _ in
                        self?.open(folder, path)
                    })
                }
                list.addAction(UIAlertAction(title: "Отмена", style: .cancel) { [weak self] _ in self?.resumePrevious() })
                present(list, animated: true)
            } catch { if !Task.isCancelled { self?.fail(error as? LaunchError ?? .access) } }
        }
    }

    private func open(_ folder: Folder, _ file: String, gameID: UUID? = nil, preferred: UInt16? = nil) {
        operation?.cancel()
        let existing = games.first { $0.selection.file == file &&
            ($0.folderKey == folder.portKey || $0.selection.bookmark == folder.bookmark) }
        let id = gameID ?? existing?.id ?? UUID()
        let port = preferred ?? existing?.selection.port ?? 0
        let gameDirectory = folder.root.appendingPathComponent(file).deletingLastPathComponent()
        let endpoint = FileManager.default.fileExists(atPath: gameDirectory.appendingPathComponent("play.html").path)
            ? OnlineEndpoint.bundled : nil
        let reserved = Set<UInt16>(games.compactMap { $0.id == id ? nil : $0.selection.port })
        retryAction = { [weak self] in self?.open(folder, file, gameID: id, preferred: port) }
        operation = Task { [weak self] in
            do {
                try await background { try Library.validate(folder.root, file) }
                try Task.checkCancellation()
                guard let self else { return }
                clearGame()
                let listener = try await background { try Session.start(folder, preferred: port, excluding: reserved, onlineOrigin: endpoint?.origin) }
                try Task.checkCancellation()
                try await load(Session(folder, file, listener: listener), gameID: id, endpoint: endpoint)
            } catch {
                if !Task.isCancelled {
                    self?.fail(error as? LaunchError ?? .load, alternate: { [weak self] in
                        self?.open(folder, file, gameID: id, preferred: 0)
                    })
                }
            }
        }
    }

    private func load(_ next: Session, gameID: UUID, endpoint: OnlineEndpoint?) async throws {
        let url = try Library.address(next.port, next.file)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.add(DiagnosticBridge(self), name: DiagnosticBridge.name)
        config.userContentController.addUserScript(WKUserScript(
            source: DiagnosticBridge.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if let endpoint {
            let encoded = try JSONEncoder().encode(endpoint.url.absoluteString)
            let literal = String(decoding: encoded, as: UTF8.self)
            let script = """
            (() => {
                if (location.origin !== "http://127.0.0.1:\(next.port)") return;
                const target = \(literal);
                Object.defineProperty(window, "GC_BLUR_NET", {get: () => false, set: () => {}});
                const NativeSocket = window.WebSocket;
                class GameSocket extends NativeSocket {
                    constructor(_url, protocols) {
                        super(target, protocols);
                        const report = info => {
                            try { window.webkit.messageHandlers.blurDiagnostic.postMessage({
                                type: "network", target: new URL(target).hostname, info
                            }); } catch {}
                        };
                        this.addEventListener("open", () => report("Соединение установлено"));
                        this.addEventListener("error", () => report("Не удалось подключиться по WebSocket"));
                        this.addEventListener("close", event => {
                            if (!event.wasClean) report("Соединение прервано · " + event.code);
                        });
                    }
                }
                Object.defineProperty(window, "WebSocket", {value: GameSocket, writable: false, configurable: false});
                const page = new URL(location.href);
                page.searchParams.set("netsrv", target);
                history.replaceState(history.state, "", page.href);
                for (const [storage, key] of [[sessionStorage,"blur.net"],[localStorage,"blur.net.resume"]]) {
                    try {
                        const old = JSON.parse(storage.getItem(key) || "null");
                        if (old && old.url !== target) storage.removeItem(key);
                    } catch (_) {}
                }
            })();
            """
            config.userContentController.addUserScript(WKUserScript(
                source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        let header = "blur_session=\(next.listener.token); Path=/; HttpOnly; SameSite=Lax"
        guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie":header], for: url).first,
              cookie.isHTTPOnly else { throw LaunchError.server }
        await config.websiteDataStore.httpCookieStore.setCookie(cookie)
        try Task.checkCancellation()
        guard next.ready else { throw LaunchError.server }
        session = next
        currentGame = gameID
        let browser = WKWebView(frame: view.bounds, configuration: config)
        browser.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        browser.isOpaque = false
        browser.backgroundColor = .black
        browser.underPageBackgroundColor = .black
        browser.scrollView.backgroundColor = .black
        browser.scrollView.contentInsetAdjustmentBehavior = .never
        browser.scrollView.isScrollEnabled = false
        browser.scrollView.bounces = false
        browser.allowsBackForwardNavigationGestures = false
        browser.navigationDelegate = self
        web = browser
        view.addSubview(browser)
        installBackButton()
        diagnostics.removeAll(keepingCapacity: true)
        diagnosticStart = Date()
        installDiagnosticButton()
        if let endpoint {
            record("Сервер гонок · " + endpoint.origin)
        } else if next.folder.root == GameDownload.installed {
            record("Сервер гонок не настроен в этой сборке")
        }
        firstMissingScript = false
        loading = true
        updateIdle()
        guard browser.load(URLRequest(url: url, timeoutInterval: 45)) != nil else { throw LaunchError.load }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let session else { return .cancel }
        if url.scheme == "http", url.host == "127.0.0.1", url.port == Int(session.port) { return .allow }
        if action.targetFrame?.isMainFrame == false && ["about","blob","data"].contains(url.scheme ?? "") {
            return .allow
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            fail(http.statusCode == 404 ? .invalid : .load)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web, let session, let id = currentGame else { return }
        var revised = games
        let selection = Selection(bookmark: session.folder.bookmark, file: session.file, port: session.port)
        if let index = revised.firstIndex(where: { $0.id == id }) {
            revised[index].selection = selection
            revised[index].folderKey = session.folder.portKey
        } else {
            let base = session.folder.root.lastPathComponent
            let title = revised.contains(where: { $0.title == base }) ? base + " · " + session.file : base
            revised.append(SavedGame(id: id, title: title, selection: selection, folderKey: session.folder.portKey))
        }
        do {
            try GameShelf.write(revised)
            games = revised
            refreshShelf()
        } catch { fail(.access); return }
        loading = false
        playing = true
        updateIdle()
        retryAction = { [weak self] in self?.restore(id) }
        if firstMissingScript { firstMissingScript = false; fail(.resource) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, error)
    }

    private func navigationFailed(_ browser: WKWebView, _ error: Error) {
        guard browser === web, (error as? URLError)?.code != .cancelled else { return }
        record("WebKit · код \((error as NSError).code)")
        log.error("Navigation failed: \((error as NSError).code)")
        fail(.load)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        playing = false
        fail(.terminated)
    }

    @objc private func localFailure(_ notification: Notification) {
        guard let port = notification.userInfo?["port"] as? UInt16, port == session?.port,
              let status = notification.userInfo?["status"] as? Int32 else { return }
        record("Локальный сервер · HTTP \(status)")
        if status == 404 {
            if loading { firstMissingScript = true }
        } else { fail(status == 503 ? .server : .resource) }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        if web != nil { record("iOS: мало доступной памяти") }
    }

    fileprivate func receiveDiagnostic(_ item: [String: String]) {
        let categories = ["network": "Сервер гонок", "csp": "Заблокировано политикой", "resource": "Ресурс не загрузился",
                          "promise": "Асинхронная ошибка", "js": "Ошибка игры", "http": "HTTP из WebKit",
                          "json": "Не удалось разобрать JSON", "context": "Перед ошибкой"]
        guard let type = item["type"], let label = categories[type], session != nil else { return }
        record(([label] + [item["target"], item["info"]].compactMap { $0 }.filter { !$0.isEmpty })
            .joined(separator: " · "))
    }

    private func record(_ value: String) {
        guard diagnostics.count < 90 else { return }
        let line = String(value.prefix(510))
            .components(separatedBy: CharacterSet.controlCharacters).joined(separator: " ")
        guard !line.isEmpty, !diagnostics.contains(where: { $0.hasSuffix("  " + line) }) else { return }
        diagnostics.append(String(format: "%5.1f с", max(0, Date().timeIntervalSince(diagnosticStart))) + "  " + line)
        diagnosticButton.configuration?.title = "Лог \(diagnostics.count)"
    }

    private func installDiagnosticButton() {
        diagnosticButton.removeFromSuperview()
        guard let backButton else { return }
        var style = UIButton.Configuration.filled()
        style.title = "Лог"
        style.image = UIImage(systemName: "list.bullet.rectangle")
        style.imagePadding = 5
        style.buttonSize = .small
        style.baseBackgroundColor = UIColor.black.withAlphaComponent(0.82)
        style.baseForegroundColor = .white
        diagnosticButton.configuration = style
        diagnosticButton.accessibilityLabel = "Диагностика гонки"
        diagnosticButton.removeTarget(self, action: #selector(showDiagnostics), for: .touchUpInside)
        diagnosticButton.addTarget(self, action: #selector(showDiagnostics), for: .touchUpInside)
        diagnosticButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(diagnosticButton)
        NSLayoutConstraint.activate([
            diagnosticButton.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            diagnosticButton.trailingAnchor.constraint(equalTo: backButton.leadingAnchor, constant: -8),
            diagnosticButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 38)
        ])
    }

    @objc private func showDiagnostics() {
        guard presentedViewController == nil else { return }
        let panel = UIViewController()
        panel.title = "Диагностика BLUR"
        panel.view.backgroundColor = .systemBackground
        let box = UITextView()
        box.isEditable = false
        box.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let body = diagnostics.isEmpty
            ? "Пока нет ошибок. Закрой журнал, повтори ошибку и открой журнал снова."
            : diagnostics.joined(separator: "\n")
        box.text = body + "\n\nЗаписи хранятся только в этой сессии. Ничего не отправляется автоматически."
        box.translatesAutoresizingMaskIntoConstraints = false
        panel.view.addSubview(box)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: panel.view.safeAreaLayoutGuide.topAnchor, constant: 8),
            box.leadingAnchor.constraint(equalTo: panel.view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            box.trailingAnchor.constraint(equalTo: panel.view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            box.bottomAnchor.constraint(equalTo: panel.view.safeAreaLayoutGuide.bottomAnchor)
        ])
        panel.navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Закрыть", primaryAction: UIAction { [weak panel] _ in panel?.dismiss(animated: true) })
        if !diagnostics.isEmpty {
            panel.navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: "Копировать", primaryAction: UIAction { [weak panel] _ in
                    UIPasteboard.general.setItems([["public.utf8-plain-text": body]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                    panel?.navigationItem.leftBarButtonItem?.title = "Скопировано"
                })
        }
        let nav = UINavigationController(rootViewController: panel)
        nav.modalPresentationStyle = .fullScreen
        present(nav, animated: true)
    }

    private func updateIdle() {
        UIApplication.shared.isIdleTimerDisabled = active && (playing || loading || downloading)
    }

    func deactivate() { active = false; updateIdle() }

    func activate() {
        active = true
        updateIdle()
        showPending()
        guard let current = session, playing, presentedViewController == nil else { return }
        Task { [weak self, weak current] in
            guard let folder = current?.folder, let file = current?.file else { return }
            do {
                try await background { try Library.validate(folder.root, file) }
                guard let self, let current, self.session === current else { return }
                if !current.ready, let id = self.currentGame { self.restore(id) }
            } catch {
                if let current, self?.session === current { self?.fail(error as? LaunchError ?? .access) }
            }
        }
    }

    private func clearGame() {
        web?.navigationDelegate = nil
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
        backButton?.removeFromSuperview()
        backButton = nil
        diagnosticButton.removeFromSuperview()
        currentGame = nil
        session = nil
        playing = false
        loading = false
        updateIdle()
    }

    func stop() {
        operation?.cancel()
        retryAction = nil
        clearGame()
    }

    private func fail(_ error: LaunchError, alternate: (() -> Void)? = nil) {
        log.error("Launcher: \(error.localizedDescription, privacy: .public)")
        loading = false
        updateIdle()
        guard active && presentedViewController == nil else { pendingFailure = (error, alternate); return }
        alert(error.localizedDescription, retry: retryAction, alternate: error == .busy ? alternate : nil)
    }

    private func showPending() {
        guard let (error, alternate) = pendingFailure, active, presentedViewController == nil else { return }
        pendingFailure = nil
        fail(error, alternate: alternate)
    }

    private func alert(_ message: String, retry: (() -> Void)?, alternate: (() -> Void)? = nil) {
        let box = UIAlertController(title: "BLUR", message: message, preferredStyle: .alert)
        if let retry { box.addAction(UIAlertAction(title: "Повторить", style: .default) { _ in retry() }) }
        if let alternate { box.addAction(UIAlertAction(title: "Другой порт", style: .default) { _ in alternate() }) }
        box.addAction(UIAlertAction(title: "Выбрать другую папку", style: .default) { [weak self] _ in self?.choose() })
        box.addAction(UIAlertAction(title: "Отмена", style: .cancel) { [weak self] _ in
            self?.showShelf()
        })
        present(box, animated: true)
    }

    private let downloadButton = UIButton(configuration: .tinted())
    private var downloading = false

    private let verifyButton = UIButton(configuration: .tinted())

    @objc private func verifyFiles() { runTransfer() }

    @objc private func downloadGame() {
        if GameDownload.available { scan(GameDownload.installed); return }
        runTransfer()
    }

    private func runTransfer() {
        guard !downloading, presentedViewController == nil else { return }
        let repair = GameDownload.available
        let box = UIAlertController(title: "Скачать BLUR", message: "Подключение к GitHub…", preferredStyle: .alert)
        box.addAction(UIAlertAction(title: "Приостановить", style: .cancel) { [weak self] _ in
            self?.operation?.cancel()
        })
        operation?.cancel()
        downloading = true
        updateIdle()
        present(box, animated: false)
        operation = Task { [weak self, weak box] in
            guard let self, let box else { return }
            defer { downloading = false; updateIdle() }
            do {
                let count = try await GameDownload.install { [weak box] status in
                    let percent = Int(status.fraction * 100)
                    box?.title = status.title
                    box?.message = [status.file, status.speed, status.details + (percent > 0 ? " · \(percent)%" : "")]
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                }
                try Task.checkCancellation()
                downloadButton.configuration?.title = "Открыть BLUR"
                verifyButton.isHidden = false
                box.dismiss(animated: false) { [weak self] in
                    guard let self else { return }
                    if !repair { scan(GameDownload.installed); return }
                    let summary = count == 0 ? "Все файлы в порядке." : "Обновлено файлов — \(count)."
                    let result = UIAlertController(title: "Проверка завершена", message: summary, preferredStyle: .alert)
                    result.addAction(UIAlertAction(title: "Открыть BLUR", style: .default) { [weak self] _ in self?.downloadGame() })
                    result.addAction(UIAlertAction(title: "Закрыть", style: .cancel))
                    present(result, animated: true)
                }
            } catch {
                guard !Task.isCancelled else { return }
                box.dismiss(animated: false) { [weak self] in
                    self?.alert(error.localizedDescription, retry: { [weak self] in self?.runTransfer() })
                }
            }
        }
    }

    private func installShelf() {
        shelf.backgroundColor = UIColor(red: 0.045, green: 0.055, blue: 0.075, alpha: 1)
        shelf.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shelf)
        let area = shelf.safeAreaLayoutGuide
        let title = UILabel()
        title.text = "Библиотека игр"
        title.font = .preferredFont(forTextStyle: .largeTitle)
        title.textColor = .white
        title.adjustsFontForContentSizeCategory = true
        var addStyle = UIButton.Configuration.filled()
        addStyle.title = "Добавить игру"
        addStyle.image = UIImage(systemName: "plus")
        addStyle.imagePadding = 7
        let add = UIButton(configuration: addStyle, primaryAction: UIAction { [weak self] _ in self?.choose() })
        downloadButton.configuration?.title = GameDownload.available ? "Открыть BLUR" : "Скачать BLUR"
        downloadButton.addTarget(self, action: #selector(downloadGame), for: .touchUpInside)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        verifyButton.configuration?.title = "Проверить"
        verifyButton.accessibilityLabel = "Проверить и обновить файлы BLUR"
        verifyButton.isHidden = !GameDownload.available
        verifyButton.addTarget(self, action: #selector(verifyFiles), for: .touchUpInside)
        title.text = "BLUR"
        title.minimumScaleFactor = 0.6
        let header = UIStackView(arrangedSubviews: [title, UIView(), verifyButton, downloadButton, add])
        header.alignment = .center
        header.spacing = 12

        table.backgroundColor = .clear
        table.separatorColor = UIColor.white.withAlphaComponent(0.13)
        table.dataSource = self
        table.delegate = self
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 62
        empty.text = "Скачай BLUR или добавь папку с HTML-игрой"
        empty.textAlignment = .center
        empty.textColor = .lightGray
        empty.font = .preferredFont(forTextStyle: .body)
        empty.numberOfLines = 0

        for child in [header as UIView, table, empty] {
            child.translatesAutoresizingMaskIntoConstraints = false
            shelf.addSubview(child)
        }
        NSLayoutConstraint.activate([
            shelf.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            shelf.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            shelf.topAnchor.constraint(equalTo: view.topAnchor),
            shelf.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            header.topAnchor.constraint(equalTo: area.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -20),
            table.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            table.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: table.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: table.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: table.widthAnchor, multiplier: 0.9)
        ])
        refreshShelf()
    }

    private var removingGame = false

    private func askRemoval(_ game: SavedGame) {
        guard !removingGame, !downloading, web == nil, presentedViewController == nil else { return }
        operation?.cancel()
        retryAction = nil
        pendingFailure = nil
        let prompt = UIAlertController(title: "Удалить «\(game.title)»?",
            message: "Если убрать игру только из списка, её файлы останутся на месте.",
            preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: "Только из списка", style: .default) { [weak self] _ in
            self?.removeGame(game, files: nil)
        })
        prompt.addAction(UIAlertAction(title: "Удалить с файлами", style: .destructive) { [weak self] _ in
            self?.confirmFiles(game)
        })
        prompt.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        present(prompt, animated: true)
    }

    private func confirmFiles(_ game: SavedGame) {
        let snapshot = games
        operation = Task { [weak self] in
            do {
                let folder = try await background { try GameShelf.deletionTarget(game, among: snapshot) }
                guard let self, !Task.isCancelled, presentedViewController == nil else { return }
                let local = folder.root == GameDownload.installed
                let message = local
                    ? "Файлы BLUR будут удалены с устройства. Для повторной установки понадобится скачать игру заново."
                    : "Будет удалена вся папка со всеми файлами и подпапками, включая посторонние файлы. Если она в облаке, изменения затронут и другие устройства.\n\n\(folder.root.path)"
                let box = UIAlertController(title: "Удалить файлы «\(game.title)»?", message: message, preferredStyle: .alert)
                box.addAction(UIAlertAction(title: local ? "Удалить игру" : "Удалить всю папку", style: .destructive) { [weak self] _ in
                    self?.removeGame(game, files: folder)
                })
                box.addAction(UIAlertAction(title: "Отмена", style: .cancel))
                present(box, animated: true)
            } catch {
                if !Task.isCancelled { self?.removalFailed(error) }
            }
        }
    }

    private func removeGame(_ game: SavedGame, files: Folder?) {
        guard !removingGame, games.contains(where: { $0.id == game.id }) else { return }
        removingGame = true
        shelf.isUserInteractionEnabled = false
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.center = view.center
        view.addSubview(spinner)
        spinner.startAnimating()
        Task {
            defer {
                spinner.removeFromSuperview()
                removingGame = false
                shelf.isUserInteractionEnabled = true
                refreshShelf()
            }
            do {
                if let files { try await background { try GameShelf.erase(files) } }
                games = try GameShelf.without(game.id, in: games)
            } catch { removalFailed(error) }
        }
    }

    private func removalFailed(_ error: Error) {
        let box = UIAlertController(title: "Игра осталась в списке", message: error.localizedDescription, preferredStyle: .alert)
        box.addAction(UIAlertAction(title: "Закрыть", style: .default))
        present(box, animated: true)
    }

    private func refreshShelf() {
        downloadButton.configuration?.title = GameDownload.available ? "Открыть BLUR" : "Скачать BLUR"
        verifyButton.isHidden = !GameDownload.available
        empty.isHidden = !games.isEmpty
        table.reloadData()
    }

    private func installBackButton() {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "square.grid.2x2")
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.82)
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.confirmExit() })
        button.accessibilityLabel = "Вернуться к списку игр"
        button.translatesAutoresizingMaskIntoConstraints = false
        backButton = button
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -10),
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    private func confirmExit() {
        let prompt = UIAlertController(title: "Вернуться к играм?",
            message: "Текущая игра закроется. Несохранённый прогресс может потеряться.",
            preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: "Продолжить игру", style: .cancel))
        prompt.addAction(UIAlertAction(title: "К списку игр", style: .default) { [weak self] _ in self?.showShelf() })
        present(prompt, animated: true)
    }

    private func showShelf() {
        operation?.cancel()
        pendingFailure = nil
        retryAction = nil
        clearGame()
        refreshShelf()
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { games.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let game = games[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "game")
            ?? UITableViewCell(style: .default, reuseIdentifier: "game")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = game.title
        content.secondaryText = game.selection.file
        content.textProperties.color = .white
        content.secondaryTextProperties.color = .lightGray
        content.image = UIImage(systemName: "gamecontroller.fill")
        content.imageProperties.tintColor = .systemCyan
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        var trash = UIButton.Configuration.plain()
        trash.image = UIImage(systemName: "trash")
        trash.baseForegroundColor = .systemRed
        let remove = UIButton(configuration: trash, primaryAction: UIAction { [weak self] _ in
            self?.askRemoval(game)
        })
        remove.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        remove.accessibilityLabel = "Удалить \(game.title)"
        cell.accessoryView = remove
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard games.indices.contains(indexPath.row) else { return }
        operation?.cancel()
        restore(games[indexPath.row].id)
    }
}

private final class DiagnosticBridge: NSObject, WKScriptMessageHandler {
    static let name = "blurDiagnostic"
    weak var owner: Launcher?
    init(_ owner: Launcher) { self.owner = owner }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == Self.name, message.frameInfo.isMainFrame,
              let data = message.body as? [String: String] else { return }
        owner?.receiveDiagnostic(data)
    }

    // Observe browser errors; rethrow JSON parse failures unchanged. No request interception.
    // URLs contain only path (local) or host (external); no queries or fragments.
    static let script = #"""
    (() => {
      let count = 0;
      const seen = new Set();
      const url = raw => {
        if (!raw) return "";
        if (["inline", "eval", "wasm-eval"].includes(raw)) return raw;
        try {
          const u = new URL(raw, location.href);
          if (!["http:", "https:", "ws:", "wss:"].includes(u.protocol)) return u.protocol;
          return u.origin === location.origin ? u.pathname : u.hostname;
        } catch { return ""; }
      };
      const kind = error => {
        const name = error && error.name;
        return typeof name === "string" && /^[A-Za-z][A-Za-z0-9]{0,40}$/.test(name) ? name : "Error";
      };
      const post = (type, target, info) => {
        const item = { type, target: String(target || "").slice(0, 240), info: String(info || "").slice(0, 230) };
        const key = JSON.stringify(item);
        if (count >= 90 || seen.has(key)) return;
        seen.add(key);
        count++;
        try { window.webkit.messageHandlers.blurDiagnostic.postMessage(item); } catch {}
      };
      const details = (error, fallback, line, column) => {
        let message = typeof (error && error.message) === "string" ? error.message : (fallback || "");
        const html = /(?:doctype|unexpected token\s*['"]?<|not valid json.*<)/i.test(message);
        const importBinding = kind(error) === "SyntaxError"
          ? /^(?:SyntaxError:\s*)?Importing binding name (["'`])([$_\p{ID_Start}][$\u200C\u200D\p{ID_Continue}]{0,79})\1 is not found\.?$/u.exec(message)
          : null;
        message = importBinding
          ? "Importing binding name " + importBinding[2] + " is not found."
          : String(message).slice(0, 800)
            .replace(/(?:https?|wss?):\/\/[^\s"'<>]+/gi, "[URL]")
            .replace(/(["'`])[\s\S]*?\1/g, "[…]")
            .replace(/[\r\n\t]/g, " ").slice(0, 135);
        let locationHint = line ? " · " + line + (column ? ":" + column : "") : "";
        if (!locationHint && typeof (error && error.stack) === "string") {
          const frame = /(?:@|\()?((?:https?|wss?):\/\/[^\s)]+?):(\d+):(\d+)/.exec(error.stack.slice(0, 3000));
          if (frame) locationHint = " · " + url(frame[1]) + ":" + frame[2] + ":" + frame[3];
        }
        return kind(error) + (html ? " · похоже на HTML вместо JSON/JS" : "")
          + (message ? " · " + message : "") + locationHint;
      };
      const context = () => {
        try {
          const recent = performance.getEntriesByType("resource")
            .filter(e => ["fetch", "xmlhttprequest", "script"].includes(e.initiatorType))
            .slice(-5);
          for (const e of recent) post("context", url(e.name),
            e.initiatorType + (e.responseStatus ? " · HTTP " + e.responseStatus : ""));
        } catch {}
      };
      const originalParse = JSON.parse;
      JSON.parse = function (text, reviver) {
        try { return Reflect.apply(originalParse, this, arguments); }
        catch (error) {
          try {
            if (kind(error) === "SyntaxError") {
              post("json", "", details(error));
              context();
            }
          } catch {}
          throw error;
        }
      };
      addEventListener("securitypolicyviolation", e => {
        post("csp", url(e.blockedURI), e.effectiveDirective);
      });
      addEventListener("error", e => {
        if (e.target && e.target !== window) {
          post("resource", url(e.target.currentSrc || e.target.src || e.target.href), "");
          return;
        }
        post("js", url(e.filename), details(e.error, e.message, e.lineno, e.colno));
        if (kind(e.error) === "SyntaxError") context();
      }, true);
      addEventListener("unhandledrejection", e => {
        post("promise", "", details(e.reason));
        if (kind(e.reason) === "SyntaxError") context();
      });
      if (typeof PerformanceObserver === "function") try {
        new PerformanceObserver(list => {
          for (const e of list.getEntries()) if (e.responseStatus >= 400) {
            post("http", url(e.name), e.responseStatus);
          }
        }).observe({ type: "resource", buffered: true });
      } catch {}
    })();
    """#
}
