import AppKit
import WebKit

// The web view behind the live design canvas (juancode-wq6i.12). The page is
// `apps/design-canvas`, built by `scripts/build-canvas.sh` and served by the sidecar; it joins the
// doc's live room itself. The app only tells it where to look and who is editing.

/// What an agent's last call touched, outlined on the canvas under its name.
struct DesignCanvasTouch: Equatable {
    var ids: [String]
    var who: String
    var at: Double
}

/// The page's address: the only place the web view may go or take messages from.
struct DesignCanvasPage: Equatable {
    let base: URL
    static let path = "/designs/canvas/"

    func url(doc: String, frame: String) -> URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = Self.path
        c.queryItems = [URLQueryItem(name: "path", value: doc), URLQueryItem(name: "frame", value: frame)]
        // URLSearchParams reads a bare "+" as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    func allows(_ url: URL?, mainFrame: Bool) -> Bool {
        guard mainFrame, let url else { return false }
        return isOrigin(url.scheme, url.host, url.port) && url.path(percentEncoded: false) == Self.path
    }

    /// WebKit reports a default port as 0 in a security origin, and leaves it out of a URL.
    func isOrigin(_ scheme: String?, _ host: String?, _ port: Int?) -> Bool {
        scheme == base.scheme && host == base.host && (port ?? 0) == (base.port ?? 0)
    }
}

final class DesignCanvasWebView: WKWebView {
    /// The canvas has something Esc lets go of: a selection, a text edit, a tool.
    fileprivate(set) var busy = false

    /// The canvas holding the keyboard in `window`, if one does.
    static func focused(in window: NSWindow?) -> DesignCanvasWebView? {
        var view = window?.firstResponder as? NSView
        while let current = view {
            if let canvas = current as? DesignCanvasWebView { return canvas }
            view = current.superview
        }
        return nil
    }

    func call(_ script: String, _ arguments: [String: Any] = [:], then done: (@MainActor () -> Void)? = nil) {
        callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { _ in done?() }
    }
    func show(frame: String) { call("window.designCanvas?.show(frame)", ["frame": frame]) }
    func fit() { call("window.designCanvas?.fit()") }
    func touch(_ t: DesignCanvasTouch) { call("window.designCanvas?.touch(touch)", ["touch": ["ids": t.ids, "who": t.who]]) }
}

@MainActor
final class DesignCanvasHost: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private static let channel = "designCanvas"
    private static let maxCrashes = 3

    let page: DesignCanvasPage
    let web: DesignCanvasWebView
    /// Why the page is not up, or nil once it is.
    var onProblem: (String?) -> Void = { _ in }
    private let url: URL
    private var refused: String?
    private var crashes = 0
    private var closed = false

    init(page: DesignCanvasPage, doc: String, frame: String) {
        self.page = page
        url = page.url(doc: doc, frame: frame)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = DesignCanvasWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(self, name: Self.channel)
        web.navigationDelegate = self
        web.underPageBackgroundColor = NSColor(white: 0.12, alpha: 1)
        web.isInspectable = true
        load()
    }

    private func load() { if !closed { web.load(URLRequest(url: url)) } }

    /// Ends the web view and its process, once the edit in progress is on its way to the sidecar.
    func close() {
        guard !closed else { return }
        closed = true
        onProblem = { _ in }
        let end = { @MainActor [self] in
            guard web.navigationDelegate != nil else { return }
            web.navigationDelegate = nil
            web.configuration.userContentController.removeScriptMessageHandler(forName: Self.channel)
            web.stopLoading()
        }
        web.call("return window.designCanvas?.leave()", then: end)
        // A page that hangs or never loaded does not answer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: end)
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        page.allows(action.request.url, mainFrame: action.targetFrame?.isMainFrame == true) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if let status = (response.response as? HTTPURLResponse)?.statusCode, status != 200 {
            refused = "The sidecar did not serve the canvas page (HTTP \(status))."
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        refused = nil
        onProblem(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        onProblem(refused ?? "Waiting for the sidecar: \(error.localizedDescription)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.load() }
    }

    /// Its page comes back at the same place: it keeps its camera in the session storage.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        web.busy = false
        crashes += 1
        guard crashes <= Self.maxCrashes else {
            return onProblem("The canvas stopped \(crashes) times, most likely out of memory. Switch to Pictures for this design.")
        }
        web.reload()
    }

    // MARK: Messages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, page.isOrigin(origin.protocol, origin.host, origin.port),
              let body = message.body as? [String: Any], let busy = body["busy"] as? Bool else { return }
        web.busy = busy
    }
}
