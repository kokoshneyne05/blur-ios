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
        fail(.terminated)
    }

    @objc private func localFailure(_ notification: Notification) {
        guard let port = notification.userInfo?["port"] as? UInt16, port == session?.port,
              let status = notification.userInfo?["status"] as? Int32 else { return }
        if status == 404 {
            if loading { firstMissingScript = true }
        } else { fail(status == 503 ? .server : .resource) }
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
