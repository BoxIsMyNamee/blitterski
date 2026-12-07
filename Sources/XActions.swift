import UIKit
import WebKit

enum XAction {
    case like(Bool)      // true = like, false = unlike
    case repost(Bool)    // true = retweet, false = undo
    case reply(String)
    case post(String)
}

/// Performs write actions on X by driving x.com in a second hidden webview, using the
/// real page's buttons. That sidesteps request signing entirely, at the cost of being
/// tied to X's markup (data-testid attributes), which have been stable for years.
@MainActor
final class XActionRunner: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let webView: WKWebView
    private let lock = AsyncLock()
    private var navCont: CheckedContinuation<Void, Never>?
    private var navToken = UUID()

    override init() {
        let conf = WKWebViewConfiguration()
        conf.userContentController.addUserScript(
            WKUserScript(source: Self.detailHook, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: CGRect(x: -2000, y: 0, width: 1000, height: 1200), configuration: conf)
        webView.customUserAgent = xUserAgent
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        super.init()
        webView.navigationDelegate = self
        conf.userContentController.add(WeakHandler(self), name: "xdetail")

        // The hidden webview never needs to download images, videos, or custom fonts.
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "xactions-block-media",
            encodedContentRuleList: Self.blockMediaRules
        ) { [weak self] list, _ in
            guard let list else { return }
            Task { @MainActor [weak self] in
                self?.webView.configuration.userContentController.add(list)
            }
        }
    }

    private static let blockMediaRules = """
    [
      {
        "trigger": {
          "url-filter": ".*",
          "resource-type": ["image", "media", "font"]
        },
        "action": { "type": "block" }
      }
    ]
    """

    // MARK: Replies (TweetDetail capture)

    private var detailTargetID: String?
    private var detailCont: CheckedContinuation<(parents: [Post], replies: [Post])?, Never>?
    private var detailToken = UUID()

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: XActionRunner?
        init(_ t: XActionRunner) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            guard let d = m.body as? [String: Any],
                  let url = d["url"] as? String,
                  let body = d["body"] as? String else { return }
            Task { @MainActor in self.target?.handleDetail(url: url, body: body) }
        }
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {}

    private func handleDetail(url: String, body: String) {
        guard let targetID = detailTargetID, detailCont != nil else { return }
        if url.contains("focalTweetId") && !url.contains(targetID) { return }
        guard body.contains("threaded_conversation_with_injections_v2") else { return }
        let parsed = XTimelineParser.parseThread(Data(body.utf8), focalID: targetID)
        finishDetail(parsed)
    }

    private func finishDetail(_ result: (parents: [Post], replies: [Post])?) {
        guard let cont = detailCont else { return }
        detailCont = nil
        detailTargetID = nil
        cont.resume(returning: result)
    }

    private func waitForDetail(focalID: String, timeout: Double, trigger: () -> Void) async -> (parents: [Post], replies: [Post])? {
        if Task.isCancelled { return nil }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(parents: [Post], replies: [Post])?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.detailTargetID = focalID
                self.detailToken = token
                self.detailCont = cont
                trigger()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard let self, self.detailToken == token else { return }
                    self.finishDetail(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.detailToken == token else { return }
                self.finishDetail(nil)
            }
        }
    }

    private static let detailHook = """
    (function(){
      const post = (url, body) => window.webkit.messageHandlers.xdetail.postMessage({url: url, body: body});
      const wanted = u => /\\/graphql\\/[^/]+\\/TweetDetail/.test(u || '');
      const of = window.fetch;
      window.fetch = async function(...args) {
        const res = await of.apply(this, args);
        try {
          const u = (typeof args[0] === 'string') ? args[0] : (args[0] && args[0].url);
          if (wanted(u)) res.clone().text().then(t => post(u, t));
        } catch (e) {}
        return res;
      };
      const oo = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u) {
        this.__u = u;
        this.addEventListener('load', () => { try { if (wanted(this.__u)) post(this.__u, this.responseText); } catch (e) {} });
        return oo.apply(this, arguments);
      };
    })();
    """

    /// Loads the tweet's page and returns the parents and replies X's own JS fetched for it.
    func thread(statusURL: URL) async throws -> (parents: [Post], replies: [Post]) {
        await lock.acquire()
        defer { lock.release() }
        try Task.checkCancellation()
        attach()
        await XSession.ensureCookies()
        try Task.checkCancellation()

        let id = statusURL.lastPathComponent
        let currentHost = webView.url?.host?.lowercased() ?? ""
        let currentPath = webView.url?.path ?? ""
        let onX = currentHost.hasSuffix("x.com") && !currentPath.lowercased().contains("/login")

        // Fast path: when x.com is already booted in the hidden webview, drive its client-side
        // router via pushState + popstate so TweetDetail fires without reloading the whole SPA.
        if onX && currentPath != statusURL.path {
            let spaPath = statusURL.path
            let spaResult = await waitForDetail(focalID: id, timeout: 2.2) {
                self.webView.evaluateJavaScript(
                    "history.pushState(null, '', \(Self.jsString(spaPath))); window.dispatchEvent(new PopStateEvent('popstate'));",
                    completionHandler: nil
                )
            }
            if let spaResult { return spaResult }
            try Task.checkCancellation()
        }

        // Fallback / cold load: load the URL directly and return the instant TweetDetail arrives.
        let loadResult = await waitForDetail(focalID: id, timeout: 14.0) {
            self.webView.load(URLRequest(url: statusURL))
        }
        try Task.checkCancellation()
        if let loadResult { return loadResult }
        if (webView.url?.path.lowercased() ?? "").contains("/login") {
            throw XError.notLoggedIn
        }
        throw XError.timeout
    }

    func replies(statusURL: URL) async throws -> [Post] {
        try await thread(statusURL: statusURL).replies
    }

    private static func jsString(_ s: String) -> String {
        let esc = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "'\(esc)'"
    }

    private func attach() {
        guard webView.superview == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.addSubview(webView)
    }

    func run(_ action: XAction, statusURL: URL?) async throws {
        await lock.acquire()
        defer { lock.release() }
        attach()
        await XSession.ensureCookies()

        let op: String
        var text = ""
        var target = statusURL
        switch action {
        case .like(let on): op = on ? "like" : "unlike"
        case .repost(let on): op = on ? "retweet" : "unretweet"
        case .reply(let t): op = "reply"; text = t
        case .post(let t): op = "post"; text = t; target = URL(string: "https://x.com/compose/post")
        }
        guard let target else { throw XError.badResponse }

        // Tweet id for finding the right article on the status page.
        let id = statusURL?.lastPathComponent ?? ""

        // If the hidden webview is already on this status page (e.g. from loading replies),
        // run the action immediately without reloading the page.
        let samePage = (target.path != "/compose/post") && (webView.url?.path == target.path)
        if !samePage {
            await load(target)
        }
        var result = try await webView.callAsyncJavaScript(
            Self.script,
            arguments: ["op": op, "id": id, "text": text],
            in: nil, contentWorld: .page)
        var s = (result as? String) ?? "no-result"
        if samePage && s != "ok" && s != "already" {
            await load(target)
            result = try await webView.callAsyncJavaScript(
                Self.script,
                arguments: ["op": op, "id": id, "text": text],
                in: nil, contentWorld: .page)
            s = (result as? String) ?? "no-result"
        }
        guard s == "ok" || s == "already" else { throw XError.actionFailed(s) }
    }

    // MARK: Navigation

    private func load(_ url: URL) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            navCont = c
            let token = UUID()
            navToken = token
            webView.load(URLRequest(url: url))
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if self.navToken == token { self.finishNav() }
            }
        }
    }

    private func finishNav() {
        navCont?.resume()
        navCont = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishNav() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishNav() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finishNav() }

    // MARK: Page script (function body: has `op`, `id`, `text`)

    private static let script = """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const waitFor = async (fn, ms) => {
      const t = Date.now();
      while (Date.now() - t < (ms || 15000)) { const v = fn(); if (v) return v; await sleep(250); }
      return null;
    };
    const clickEl = el => { el.scrollIntoView({block: 'center'}); el.click(); };
    const typeInto = async (t) => {
      const box = await waitFor(() => document.querySelector('[data-testid="tweetTextarea_0"]'));
      if (!box) return false;
      box.focus();
      await sleep(300);
      document.execCommand('insertText', false, t);
      await sleep(400);
      return true;
    };
    const submit = async () => {
      const btn = await waitFor(() => {
        const b = document.querySelector('[data-testid="tweetButton"]') || document.querySelector('[data-testid="tweetButtonInline"]');
        return (b && b.getAttribute('aria-disabled') !== 'true') ? b : null;
      });
      if (!btn) return 'submit-not-found';
      btn.click();
      await sleep(1500);
      return 'ok';
    };

    if (op === 'post') {
      if (!(await typeInto(text))) return 'editor-not-found';
      return await submit();
    }

    const art = await waitFor(() => {
      const t = document.querySelector('a[href*="/status/' + id + '"] time');
      return t ? t.closest('article') : null;
    });
    if (!art) return 'tweet-not-found';

    if (op === 'like' || op === 'unlike') {
      const b = art.querySelector('[data-testid="' + op + '"]');
      if (!b) return 'already';
      clickEl(b); await sleep(800); return 'ok';
    }
    if (op === 'retweet' || op === 'unretweet') {
      const b = art.querySelector('[data-testid="' + op + '"]');
      if (!b) return 'already';
      clickEl(b);
      const c = await waitFor(() => document.querySelector('[data-testid="' + op + 'Confirm"]'));
      if (!c) return 'confirm-not-found';
      c.click(); await sleep(800); return 'ok';
    }
    if (op === 'reply') {
      const b = art.querySelector('[data-testid="reply"]');
      if (!b) return 'reply-button-not-found';
      clickEl(b);
      if (!(await typeInto(text))) return 'editor-not-found';
      return await submit();
    }
    return 'unknown-op';
    """
}
