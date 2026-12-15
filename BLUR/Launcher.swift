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
final class Launcher: UIViewController, UIDocumentPickerDelegate, WKNavigationDelegate {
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
    private var tryingNewFolder = false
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
        NotificationCenter.default.addObserver(self, selector: #selector(localFailure(_:)),
                                               name: .blurFailure, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !started {
            started = true
            if pickOnLaunch { choose() } else { restore() }
        } else {
            showPending()
        }
    }

    func choose() {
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
        if playing, web != nil {
            retryAction = { [weak self] in self?.restore() }
            showPending()
            return
        }
        if Selection.saved != nil { restore() }
        else {
            let box = UIAlertController(title: "BLUR", message: "Выберите папку с игрой, чтобы запустить BLUR.", preferredStyle: .alert)
            box.addAction(UIAlertAction(title: "Выбрать папку", style: .default) { [weak self] _ in self?.choose() })
            present(box, animated: true)
        }
    }

    private func restore() {
        tryingNewFolder = false
        guard let selection = Selection.saved else { choose(); return }
        operation?.cancel()
        retryAction = { [weak self] in self?.restore() }
        operation = Task { [weak self] in
            do {
                let folder = try await background { try Folder.restore(selection) }
                try Task.checkCancellation()
                self?.open(folder, selection.file, preferred: selection.port)
            } catch { if !Task.isCancelled { self?.fail(.access) } }
        }
    }

    private func scan(_ url: URL) {
        tryingNewFolder = true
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

    private func open(_ folder: Folder, _ file: String, preferred: UInt16? = nil) {
        operation?.cancel()
        let port = preferred ?? UInt16(clamping: UserDefaults.standard.integer(forKey: folder.portKey))
        retryAction = { [weak self] in self?.open(folder, file, preferred: port) }
        operation = Task { [weak self] in
            do {
                try await background { try Library.validate(folder.root, file) }
                try Task.checkCancellation()
                guard let self else { return }
                clearGame()
                let listener = try await background { try Session.start(folder, preferred: port) }
                try Task.checkCancellation()
                try await load(Session(folder, file, listener: listener))
            } catch {
                if !Task.isCancelled {
                    self?.fail(error as? LaunchError ?? .load, alternate: { [weak self] in
                        self?.open(folder, file, preferred: 0)
                    })
                }
            }
        }
    }

    private func load(_ next: Session) async throws {
        let url = try Library.address(next.port, next.file)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.userContentController.add(DiagnosticBridge(self), name: DiagnosticBridge.name)
        config.userContentController.addUserScript(WKUserScript(
            source: DiagnosticBridge.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let header = "blur_session=\(next.listener.token); Path=/; HttpOnly; SameSite=Lax"
        guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie":header], for: url).first,
              cookie.isHTTPOnly else { throw LaunchError.server }
        await config.websiteDataStore.httpCookieStore.setCookie(cookie)
        try Task.checkCancellation()
        guard next.ready else { throw LaunchError.server }
        session = next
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
        diagnostics.removeAll(keepingCapacity: true)
        diagnosticStart = Date()
        installDiagnosticButton()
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
        if let host = url.host, webView === web { record("Переход заблокирован · " + host) }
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
        guard webView === web, let session else { return }
        do {
            try Selection(bookmark: session.folder.bookmark, file: session.file, port: session.port).save(for: session.folder)
        } catch { fail(.access); return }
        loading = false
        tryingNewFolder = false
        playing = true
        updateIdle()
        retryAction = { [weak self] in self?.restore() }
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
        log.error("Navigation failed: \((error as NSError).code)")
        fail(.load)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        playing = false
        record("iOS завершила процесс WebKit")
        fail(.terminated)
    }

    @objc private func localFailure(_ notification: Notification) {
        guard let port = notification.userInfo?["port"] as? UInt16, port == session?.port,
              let status = notification.userInfo?["status"] as? Int32 else { return }
        let path = notification.userInfo?["path"] as? String ?? ""
        if path != "favicon.ico" {
            record("Локальный HTTP \(status)" + (path.isEmpty ? "" : " · /" + path))
        }
        guard notification.userInfo?["alert"] as? Bool == true else { return }
        if status == 404 {
            if loading { firstMissingScript = true }
        } else { fail(status == 503 ? .server : .resource) }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        if web != nil { record("iOS: мало доступной памяти") }
    }

    fileprivate func receiveDiagnostic(_ item: [String: String]) {
        let categories = ["csp": "Заблокировано политикой", "resource": "Ресурс не загрузился",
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
            diagnosticButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 5),
            diagnosticButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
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
            ? "Пока нет ошибок. Закрой журнал, запусти гонку и открой журнал снова."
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
        UIApplication.shared.isIdleTimerDisabled = active && (playing || loading)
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
                if !current.ready { self.restore() }
            } catch {
                if let current, self?.session === current { self?.fail(error as? LaunchError ?? .access) }
            }
        }
    }

    private func clearGame() {
        diagnosticButton.removeFromSuperview()
        web?.navigationDelegate = nil
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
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
            guard let self else { return }
            retryAction = nil
            if playing || tryingNewFolder {
                resumePrevious()
            } else {
                clearGame()
                choose()
            }
        })
        present(box, animated: true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if web == nil && presentedViewController == nil { choose() }
        else { super.touchesEnded(touches, with: event) }
    }
}

@MainActor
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
          if (!["http:", "https:"].includes(u.protocol)) return u.protocol;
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
            .replace(/https?:\/\/[^\s"'<>]+/gi, "[URL]")
            .replace(/(["'`])[\s\S]*?\1/g, "[…]")
            .replace(/[\r\n\t]/g, " ").slice(0, 135);
        let locationHint = line ? " · " + line + (column ? ":" + column : "") : "";
        if (!locationHint && typeof (error && error.stack) === "string") {
          const frame = /(?:@|\()?(https?:\/\/[^\s)]+?):(\d+):(\d+)/.exec(error.stack.slice(0, 3000));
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
