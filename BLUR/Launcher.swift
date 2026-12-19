import UIKit
import WebKit
import OSLog

private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached(priority: .userInitiated, operation: work)
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: { task.cancel() }
}

@MainActor
final class Launcher: UIViewController, WKNavigationDelegate {
    private var active = false
    private var loading = false
    private var playing = false
    private var pendingFailure: (LaunchError, (() -> Void)?)?
    private var operation: Task<Void, Never>?
    private var onlineTicket: RaceOnline.Ticket?
    private var session: Session?
    private var web: WKWebView?
    private var retryAction: (() -> Void)?
    private var games: [SavedGame] = []
    private var currentGame: UUID?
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
        installHome()
        NotificationCenter.default.addObserver(self, selector: #selector(localFailure(_:)),
                                               name: .blurFailure, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        showPending()
    }

    private func launchInstalled() {
        do { open(try Folder(GameDownload.installed), "index.html") }
        catch { fail(.access) }
    }

    private func chooseMode(_ folder: Folder, _ file: String, gameID: UUID? = nil,
                            preferred: UInt16? = nil, message: String? = nil) {
        guard RaceOnline.offersOnline(root: folder.root, file: file) else {
            open(folder, file, gameID: gameID, preferred: preferred, online: false); return
        }
        let cached = onlineTicket?.usable() == true
        let box = UIAlertController(title: "Как открыть BLUR?",
            message: message ?? (cached ? "Вход в онлайн уже подтверждён." : "Для онлайна введите тот же пароль, что и в веб-лаунчере."),
            preferredStyle: .alert)
        if !cached {
            box.addTextField { field in
                field.placeholder = "Пароль онлайна"
                field.isSecureTextEntry = true
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
                field.spellCheckingType = .no
            }
        }
        box.addAction(UIAlertAction(title: "Играть онлайн", style: .default) { [weak self, weak box] _ in
            let password = box?.textFields?.first?.text
            box?.textFields?.first?.text = nil
            self?.open(folder, file, gameID: gameID, preferred: preferred, online: true, password: password)
        })
        box.addAction(UIAlertAction(title: "Играть офлайн", style: .default) { [weak self, weak box] _ in
            box?.textFields?.first?.text = nil
            self?.open(folder, file, gameID: gameID, preferred: preferred, online: false)
        })
        box.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        // A fast local validation can return before UIAlertController finishes dismissing.
        let show = { [weak self] in
            guard let self, self.presentedViewController == nil else { return }
            self.present(box, animated: true)
        }
        if let closing = presentedViewController, closing.isBeingDismissed,
           let transition = closing.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { _ in show() }
        } else if let last = presentedViewController as? UIAlertController {
            last.dismiss(animated: false, completion: show)
        } else { show() }
    }

    private func open(_ folder: Folder, _ file: String, gameID: UUID? = nil, preferred: UInt16? = nil,
                      online: Bool? = nil, password: String? = nil) {
        let eligible = RaceOnline.offersOnline(root: folder.root, file: file)
        if online == nil && eligible {
            chooseMode(folder, file, gameID: gameID, preferred: preferred); return
        }
        operation?.cancel()
        let existing = games.first { $0.selection.file == file &&
            ($0.folderKey == folder.portKey || $0.selection.bookmark == folder.bookmark) }
        let id = gameID ?? existing?.id ?? UUID()
        let port = preferred ?? existing?.selection.port ?? 0
        let wantsOnline = online == true && eligible
        let reserved = Set<UInt16>(games.compactMap { $0.id == id ? nil : $0.selection.port })
        // A retry never retains a password. Ask again for online; offline stays offline.
        let reopen: (UInt16) -> Void = { [weak self] newPort in
            if wantsOnline { self?.chooseMode(folder, file, gameID: id, preferred: newPort) }
            else { self?.open(folder, file, gameID: id, preferred: newPort, online: false) }
        }
        retryAction = { reopen(port) }
        operation = Task { [weak self] in
            do {
                try await background { try Library.validate(folder.root, file) }
                try Task.checkCancellation()
                guard let self else { return }
                clearGame()
                let listener = try await background {
                    try Session.start(folder, preferred: port, excluding: reserved,
                                      onlineOrigin: wantsOnline ? RaceOnline.origin : nil)
                }
                try Task.checkCancellation()
                var ticket: RaceOnline.Ticket?
                if wantsOnline {
                    if let existing = onlineTicket, existing.usable() { ticket = existing }
                    else {
                        guard let password, !password.isEmpty else { throw RaceOnline.Failure.wrongPassword }
                        ticket = try await RaceOnline.login(password: password, port: listener.port)
                        try Task.checkCancellation()
                        onlineTicket = ticket
                    }
                }
                try await load(Session(folder, file, listener: listener), gameID: id, ticket: ticket)
            } catch let error as RaceOnline.Failure {
                guard !Task.isCancelled else { return }
                self?.onlineTicket = nil
                self?.chooseMode(folder, file, gameID: id, preferred: port, message: error.localizedDescription)
            } catch {
                if !Task.isCancelled {
                    self?.fail(error as? LaunchError ?? .load, alternate: { reopen(0) })
                }
            }
        }
    }

    private func load(_ next: Session, gameID: UUID, ticket: RaceOnline.Ticket?) async throws {
        let url = try Library.address(next.port, next.file)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.add(DiagnosticBridge(self), name: DiagnosticBridge.name)
        config.userContentController.addUserScript(WKUserScript(
            source: DiagnosticBridge.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if let ticket {
            let script = ticket.script(port: next.port)
            guard !script.isEmpty else { throw RaceOnline.Failure.invalidSession }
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
        if ticket != nil {
            record("Сервер гонок · " + RaceOnline.origin)
        } else if next.folder.root == GameDownload.installed {
            record("Игра запущена офлайн")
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
            refreshHome()
        } catch { fail(.access); return }
        loading = false
        playing = true
        updateIdle()
        retryAction = { [weak self] in self?.downloadGame() }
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
        let redacted = value.replacingOccurrences(of: #"v1_[0-9a-z]{8,10}_[0-9a-f]{24}_[0-9a-f]{64}"#,
                                                   with: "[пропуск]", options: .regularExpression)
        let line = String(redacted.prefix(510))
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
                if !current.ready { self.downloadGame() }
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
        onlineTicket = nil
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

    private func alert(_ message: String, retry: (() -> Void)?, alternate: (() -> Void)? = nil,
                       alternateTitle: String = "Другой порт") {
        let box = UIAlertController(title: "BLUR", message: message, preferredStyle: .alert)
        if let retry { box.addAction(UIAlertAction(title: "Повторить", style: .default) { _ in retry() }) }
        if let alternate { box.addAction(UIAlertAction(title: alternateTitle, style: .default) { _ in alternate() }) }
        box.addAction(UIAlertAction(title: "Отмена", style: .cancel) { [weak self] _ in
            self?.showHome()
        })
        present(box, animated: true)
    }

    private let downloadButton = UIButton(configuration: .tinted())
    private var downloading = false

    private let verifyButton = UIButton(configuration: .tinted())

    @objc private func verifyFiles() { runTransfer(launch: false) }
    @objc private func downloadGame() { runTransfer(launch: true) }

    private func runTransfer(launch: Bool) {
        guard !downloading, presentedViewController == nil else { return }
        if web != nil { clearGame() }
        let box = UIAlertController(title: GameDownload.available ? "Проверка обновлений" : "Скачать BLUR",
                                    message: "Подключение к GitHub…", preferredStyle: .alert)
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
                let count = try await GameDownload.install(quick: launch) { [weak box] status in
                    let percent = Int(status.fraction * 100)
                    box?.title = status.title
                    box?.message = [status.file, status.speed, status.details + (percent > 0 ? " · \(percent)%" : "")]
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                }
                try Task.checkCancellation()
                refreshHome()
                box.dismiss(animated: false) { [weak self] in
                    guard let self else { return }
                    if launch { launchInstalled(); return }
                    let summary = count == 0 ? "Все файлы в порядке." : "Обновлено файлов — \(count)."
                    let result = UIAlertController(title: "Проверка завершена", message: summary, preferredStyle: .alert)
                    result.addAction(UIAlertAction(title: "Открыть BLUR", style: .default) { [weak self] _ in self?.downloadGame() })
                    result.addAction(UIAlertAction(title: "Закрыть", style: .cancel))
                    present(result, animated: true)
                }
            } catch {
                guard !Task.isCancelled else { return }
                box.dismiss(animated: false) { [weak self] in
                    guard let self else { return }
                    let fm = FileManager.default
                    let playable = launch && GameDownload.available
                        && !fm.fileExists(atPath: GameDownload.home.appendingPathComponent("repair-target").path)
                        && ["index.html", "menu.html", "play.html"].allSatisfy {
                            fm.isReadableFile(atPath: GameDownload.installed.appendingPathComponent($0).path)
                        }
                    alert(error.localizedDescription, retry: { [weak self] in self?.runTransfer(launch: launch) },
                          alternate: playable ? { [weak self] in self?.launchInstalled() } : nil,
                          alternateTitle: "Открыть без обновления")
                }
            }
        }
    }

    private func installHome() {
        let photo = UIImageView(image: UIImage(named: "Backdrop"))
        photo.contentMode = .scaleAspectFill
        photo.clipsToBounds = true
        photo.frame = view.bounds
        photo.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(photo)
        let shade = UIView(frame: view.bounds)
        shade.backgroundColor = UIColor(red: 0.01, green: 0.04, blue: 0.09, alpha: 0.34)
        shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(shade)

        let mint = UIColor(red: 0.37, green: 1, blue: 0.78, alpha: 1)
        let ink = UIColor(red: 0.025, green: 0.066, blue: 0.095, alpha: 1)
        func style(_ button: UIButton, _ title: String, _ symbol: String, primary: Bool = false) {
            var config = UIButton.Configuration.filled()
            config.title = title
            config.image = UIImage(systemName: symbol)
            config.imagePadding = 10
            config.baseForegroundColor = primary ? ink : .white
            config.baseBackgroundColor = primary ? mint : ink.withAlphaComponent(0.91)
            config.cornerStyle = .capsule
            config.background.strokeWidth = 1
            config.background.strokeColor = primary ? mint : UIColor.white.withAlphaComponent(0.32)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { input in
                var output = input
                output.font = UIFont.systemFont(ofSize: primary ? 20 : 16, weight: primary ? .bold : .semibold)
                return output
            }
            button.configuration = config
            button.layer.shadowColor = UIColor.black.cgColor
            button.layer.shadowOpacity = 0.32
            button.layer.shadowRadius = 9
            button.layer.shadowOffset = CGSize(width: 0, height: 4)
        }
        style(downloadButton, "Скачать BLUR", "arrow.down.circle.fill", primary: true)
        style(verifyButton, "Проверить и обновить", "arrow.triangle.2.circlepath")
        verifyButton.accessibilityHint = "Проверит файлы BLUR и скачает обновления"
        downloadButton.addTarget(self, action: #selector(downloadGame), for: .touchUpInside)
        verifyButton.addTarget(self, action: #selector(verifyFiles), for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [downloadButton, verifyButton])
        actions.axis = .vertical
        actions.spacing = 12
        actions.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(actions)

        let telegram = UIButton(type: .system)
        style(telegram, "Telegram  @Blur2027", "paperplane.fill")
        telegram.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 18, bottom: 8, trailing: 18)
        telegram.addAction(UIAction { _ in
            UIApplication.shared.open(URL(string: "https://t.me/Blur2027")!)
        }, for: .touchUpInside)
        telegram.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(telegram)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            telegram.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            telegram.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            telegram.heightAnchor.constraint(equalToConstant: 44),
            actions.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            actions.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            actions.widthAnchor.constraint(equalToConstant: 296),
            downloadButton.heightAnchor.constraint(equalToConstant: 60),
            verifyButton.heightAnchor.constraint(equalToConstant: 50)
        ])
        refreshHome()
    }

    private func refreshHome() {
        let ready = GameDownload.available
        downloadButton.configuration?.title = ready ? "Открыть BLUR" : "Скачать BLUR"
        downloadButton.configuration?.image = UIImage(systemName: ready ? "play.fill" : "arrow.down.circle.fill")
        verifyButton.isHidden = !ready
    }

    private func installBackButton() {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "house.fill")
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.82)
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.confirmExit() })
        button.accessibilityLabel = "Вернуться в лаунчер"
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
        let prompt = UIAlertController(title: "Вернуться в лаунчер?",
            message: "Текущая игра закроется. Несохранённый прогресс может потеряться.",
            preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: "Продолжить игру", style: .cancel))
        prompt.addAction(UIAlertAction(title: "В лаунчер", style: .default) { [weak self] _ in self?.showHome() })
        present(prompt, animated: true)
    }

    private func showHome() {
        operation?.cancel()
        pendingFailure = nil
        retryAction = nil
        clearGame()
        refreshHome()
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
