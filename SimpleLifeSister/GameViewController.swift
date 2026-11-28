import UIKit
import WebKit
import SafariServices

final class GameViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private let server = LocalWebServer()
    private var webView: WKWebView!
    private var observers: [NSObjectProtocol] = []
    private var lastTerminationTime: Date?
    private var recentTerminations: Int = 0

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var shouldAutorotate: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        setupWebView()
        registerNotifications()

        server.start { [weak self] port in
            DispatchQueue.main.async {
                guard let self = self,
                      let url = URL(string: "http://127.0.0.1:\(port)/index.html") else { return }
                self.webView.load(URLRequest(url: url))
            }
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        server.stop()
    }

    private func setupWebView() {
        let contentController = WKUserContentController()
        contentController.add(self, name: "iosBridge")

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        config.applicationNameForUserAgent = "SimpleLifeSisterIOS/1.4"

        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.backgroundColor = .black
        wv.isOpaque = true
        wv.scrollView.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.allowsBackForwardNavigationGestures = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        if #available(iOS 16.4, *) {
            wv.isInspectable = true
        }
        view.addSubview(wv)
        self.webView = wv
    }

    private func registerNotifications() {
        let o1 = NotificationCenter.default.addObserver(
            forName: .simpleLifeOpenExternalUrl,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let urlStr = note.object as? String else { return }
            self?.openExternalUrl(urlStr)
        }
        let o2 = NotificationCenter.default.addObserver(
            forName: .simpleLifeOpenSaveFolder,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.openSaveShareSheet()
        }
        let o3 = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.webView?.evaluateJavaScript("window.__iosOnMemoryWarning && window.__iosOnMemoryWarning();", completionHandler: nil)
        }
        observers = [o1, o2, o3]
    }

    private func openExternalUrl(_ urlStr: String) {
        guard let url = URL(string: urlStr),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok {
                let sf = SFSafariViewController(url: url)
                self?.present(sf, animated: true)
            }
        }
    }

    private func openSaveShareSheet() {
        let saveDir = server.saveDirectoryURL
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: saveDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.hasDirectoryPath }

        let items: [Any] = files.isEmpty ? [saveDir] : files
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(activity, animated: true)
    }

    // MARK: - WKScriptMessageHandler
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "openUrl":
            if let urlStr = body["url"] as? String {
                openExternalUrl(urlStr)
            }
        case "openSaveFolder":
            openSaveShareSheet()
        default:
            break
        }
    }

    // MARK: - WKNavigationDelegate
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        if let last = lastTerminationTime, now.timeIntervalSince(last) < 15.0 {
            recentTerminations += 1
        } else {
            recentTerminations = 1
        }
        lastTerminationTime = now

        if recentTerminations <= 2 {
            webView.reload()
            return
        }

        let alert = UIAlertController(
            title: "Memory Warning",
            message: "The WebView restarted due to graphics memory pressure. Reload game?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Reload", style: .default) { _ in
            self.recentTerminations = 0
            webView.reload()
        })
        topPresenter().present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url {
            let host = url.host?.lowercased() ?? ""
            if host != "127.0.0.1" && host != "localhost" && (url.scheme == "http" || url.scheme == "https") {
                openExternalUrl(url.absoluteString)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // MARK: - WKUIDelegate
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            openExternalUrl(url.absoluteString)
        }
        return nil
    }

    private func topPresenter() -> UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        topPresenter().present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        topPresenter().present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        topPresenter().present(alert, animated: true)
    }
}
