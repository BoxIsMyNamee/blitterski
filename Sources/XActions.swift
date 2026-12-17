import UIKit
import WebKit

enum XAction {
    case like(Bool)      // true = like, false = unlike
    case repost(Bool)    // true = retweet, false = undo
    case reply(String)
    case post(String)
    case notInterested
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

    // MARK: GraphQL captures (TweetDetail, SearchTimeline, UserTweets, UserByScreenName)

    private var detailTargetID: String?
    private var detailCont: CheckedContinuation<(parents: [Post], replies: [Post])?, Never>?
    private var detailToken = UUID()

    private var searchCont: CheckedContinuation<(posts: [Post], users: [UserProfile])?, Never>?
    private var searchToken = UUID()

    private var profileCont: CheckedContinuation<(profile: UserProfile?, posts: [Post])?, Never>?
    private var profileToken = UUID()
    private var capturedProfile: UserProfile?
    private var onProfileCallback: ((UserProfile) -> Void)?

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: XActionRunner?
        init(_ t: XActionRunner) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            guard let d = m.body as? [String: Any],
                  let url = d["url"] as? String,
                  let body = d["body"] as? String else { return }
            Task { @MainActor in self.target?.handleCapture(url: url, body: body) }
        }
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {}

    private func handleCapture(url: String, body: String) {
        if url.contains("/TweetDetail") {
            handleDetail(url: url, body: body)
        } else if url.contains("/Search") {
            handleSearch(body: body)
        } else if url.contains("/UserByScreenName") || url.contains("/UserByRestId") {
            if let u = XTimelineParser.parseUserByScreenName(Data(body.utf8)) {
                capturedProfile = u
                onProfileCallback?(u)
            }
        } else if url.contains("/UserTweets") {
            handleUserTweets(body: body)
        }
    }

    private func handleDetail(url: String, body: String) {
        guard let targetID = detailTargetID, detailCont != nil else { return }
        if url.contains("focalTweetId") && !url.contains(targetID) { return }
        guard body.contains("threaded_conversation_with_injections_v2") else { return }
        let token = detailToken
        let data = Data(body.utf8)
        Task.detached(priority: .userInitiated) { [weak self] in
            let parsed = XTimelineParser.parseThread(data, focalID: targetID)
            await MainActor.run {
                guard let self, self.detailToken == token else { return }
                self.finishDetail(parsed)
            }
        }
    }

    private func finishDetail(_ result: (parents: [Post], replies: [Post])?) {
        guard let cont = detailCont else { return }
        detailCont = nil
        detailTargetID = nil
        cont.resume(returning: result)
    }

    private func handleSearch(body: String) {
        guard searchCont != nil, (body.contains("search_timeline") || body.contains("instructions")) else { return }
        let token = searchToken
        let data = Data(body.utf8)
        Task.detached(priority: .userInitiated) { [weak self] in
            let parsed = XTimelineParser.parseSearch(data)
            await MainActor.run {
                guard let self, self.searchToken == token else { return }
                self.finishSearch(parsed)
            }
        }
    }

    private func finishSearch(_ result: (posts: [Post], users: [UserProfile])?) {
        guard let cont = searchCont else { return }
        searchCont = nil
        cont.resume(returning: result)
    }

    private func handleUserTweets(body: String) {
        guard profileCont != nil, body.contains("instructions") else { return }
        let token = profileToken
        let data = Data(body.utf8)
        Task.detached(priority: .userInitiated) { [weak self] in
            let posts = XTimelineParser.parseUserTweets(data)
            guard !posts.isEmpty else { return }
            await MainActor.run {
                guard let self, self.profileToken == token else { return }
                self.finishProfile((self.capturedProfile, posts))
            }
        }
    }

    private func finishProfile(_ result: (profile: UserProfile?, posts: [Post])?) {
        guard let cont = profileCont else { return }
        profileCont = nil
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

    private func waitForSearch(timeout: Double, trigger: () -> Void) async -> (posts: [Post], users: [UserProfile])? {
        if Task.isCancelled { return nil }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(posts: [Post], users: [UserProfile])?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.searchToken = token
                self.searchCont = cont
                trigger()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard let self, self.searchToken == token else { return }
                    self.finishSearch(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.searchToken == token else { return }
                self.finishSearch(nil)
            }
        }
    }

    private func waitForProfile(timeout: Double, allowProfileOnly: Bool, trigger: () -> Void) async -> (profile: UserProfile?, posts: [Post])? {
        if Task.isCancelled { return nil }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(profile: UserProfile?, posts: [Post])?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.capturedProfile = nil
                self.profileToken = token
                self.profileCont = cont
                trigger()
                // Early nudge + DOM scrape at 2.5s and 5.0s so profiles finish quickly even if X's UserTweets GraphQL shape shifts.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard let self, self.profileToken == token, self.profileCont != nil else { return }
                    self.webView.evaluateJavaScript("""
                    (function(){
                      const btn = document.querySelector('[data-testid="empty_state_button_text"]');
                      if (btn) btn.click();
                      window.scrollBy(0, 250);
                    })();
                    """, completionHandler: nil)
                    let domEarly = await self.scrapeProfileTweetsFromDOM(fallbackProfile: self.capturedProfile)
                    guard self.profileToken == token, self.profileCont != nil else { return }
                    if !domEarly.isEmpty {
                        self.finishProfile((self.capturedProfile, domEarly))
                        return
                    }
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard self.profileToken == token, self.profileCont != nil else { return }
                    let domMid = await self.scrapeProfileTweetsFromDOM(fallbackProfile: self.capturedProfile)
                    guard self.profileToken == token, self.profileCont != nil else { return }
                    if !domMid.isEmpty {
                        self.finishProfile((self.capturedProfile, domMid))
                    } else if allowProfileOnly, let prof = self.capturedProfile {
                        self.finishProfile((prof, []))
                    }
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard let self, self.profileToken == token, self.profileCont != nil else { return }
                    if allowProfileOnly {
                        let domPosts = await self.scrapeProfileTweetsFromDOM(fallbackProfile: self.capturedProfile)
                        if let prof = self.capturedProfile {
                            self.finishProfile((prof, domPosts))
                        } else if !domPosts.isEmpty {
                            self.finishProfile((nil, domPosts))
                        } else {
                            self.finishProfile(nil)
                        }
                    } else {
                        self.finishProfile(nil)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.profileToken == token else { return }
                self.finishProfile(nil)
            }
        }
    }

    /// Fallback: if X didn't fire a GraphQL `UserTweets` call (or used a different endpoint name),
    /// extract the already-rendered `<article data-testid="tweet">` posts from the profile DOM.
    private func scrapeProfileTweetsFromDOM(fallbackProfile: UserProfile?) async -> [Post] {
        let js = """
        (function(){
          const out = [];
          const seen = new Set();
          const arts = document.querySelectorAll('article[data-testid="tweet"]');
          for (const a of arts) {
            try {
              const link = a.querySelector('a[href*="/status/"] time')?.closest('a');
              const href = link?.getAttribute('href') || '';
              const m = href.match(/^\\/([^/]+)\\/status\\/(\\d+)/);
              if (!m) continue;
              const handle = m[1], id = m[2];
              if (seen.has(id)) continue;
              seen.add(id);
              const nameEl = a.querySelector('[data-testid="User-Name"] span');
              const name = (nameEl?.textContent || handle).trim();
              const textEl = a.querySelector('[data-testid="tweetText"]');
              const text = (textEl?.innerText || '').trim();
              const dt = a.querySelector('time')?.getAttribute('datetime') || '';
              const av = a.querySelector('[data-testid="Tweet-User-Avatar"] img')?.src || '';
              const imgs = Array.from(a.querySelectorAll('[data-testid="tweetPhoto"] img'))
                .map(i => i.src).filter(Boolean);
              const social = a.querySelector('[data-testid="socialContext"]')?.innerText || '';
              out.push({ id, handle, name, text, dt, av, imgs, social });
            } catch (e) {}
          }
          return JSON.stringify(out);
        })();
        """
        guard let raw = (try? await webView.evaluateJavaScript(js)) as? String,
              let data = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { item in
            guard let id = item["id"] as? String,
                  let handle = item["handle"] as? String else { return nil }
            let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? handle
            let text = (item["text"] as? String) ?? ""
            let dtStr = (item["dt"] as? String) ?? ""
            let date = dtStr.isEmpty ? Date() : BlueskyClient.parseDate(dtStr)
            let avStr = (item["av"] as? String)?.replacingOccurrences(of: "_normal.", with: "_bigger.")
            let avURL = avStr.flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? fallbackProfile?.avatarURL
            let imgs = ((item["imgs"] as? [String]) ?? []).compactMap(URL.init(string:))
            let social = (item["social"] as? String) ?? ""
            let repostedBy = social.lowercased().contains("repost") ? social.replacingOccurrences(of: " reposted", with: "", options: .caseInsensitive) : nil
            return Post(
                id: id,
                network: .x,
                authorHandle: handle,
                authorName: name,
                avatarURL: avURL,
                text: text,
                createdAt: date,
                images: imgs,
                repostedBy: repostedBy,
                url: URL(string: "https://x.com/\(handle)/status/\(id)")
            )
        }
    }

    private static let detailHook = """
    (function(){
      const post = (url, body) => window.webkit.messageHandlers.xdetail.postMessage({url: url, body: body});
      const wanted = u => /\\/graphql\\/[^/]+\\/(TweetDetail|Search|User|Profile)/i.test(u || '');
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

    private var isOnX: Bool {
        let host = webView.url?.host?.lowercased() ?? ""
        let path = webView.url?.path.lowercased() ?? ""
        return host.hasSuffix("x.com") && !path.contains("/login")
    }

    private func freshLoad(_ url: URL) {
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        webView.load(req)
    }

    /// Loads the tweet's page and returns the parents and replies X's own JS fetched for it.
    func thread(statusURL: URL) async throws -> (parents: [Post], replies: [Post]) {
        await lock.acquire()
        defer { lock.release() }
        try Task.checkCancellation()
        attach()
        await XSession.ensureCookies()
        try Task.checkCancellation()

        let id = statusURL.lastPathComponent
        let currentPath = webView.url?.path ?? ""

        // Fast path: when x.com is already booted in the hidden webview, drive its client-side
        // router via pushState + popstate so TweetDetail fires without reloading the whole SPA.
        if isOnX && currentPath != statusURL.path {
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
        let loadResult = await waitForDetail(focalID: id, timeout: 24.0) {
            self.freshLoad(statusURL)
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

    /// Searches Twitter using X's own SearchTimeline GraphQL via the hidden webview.
    func search(query: String, tab: SearchTab) async throws -> (posts: [Post], users: [UserProfile]) {
        await lock.acquire()
        defer { lock.release() }
        try Task.checkCancellation()
        attach()
        await XSession.ensureCookies()
        try Task.checkCancellation()

        var comps = URLComponents(string: "https://x.com/search")!
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "src", value: "typed_query"),
        ]
        switch tab {
        case .top: break
        case .latest: items.append(URLQueryItem(name: "f", value: "live"))
        case .people: items.append(URLQueryItem(name: "f", value: "user"))
        }
        comps.queryItems = items
        guard let url = comps.url else { throw XError.badResponse }
        let spaTarget = url.path + (url.query.map { "?\($0)" } ?? "")
        let currentFull = (webView.url?.path ?? "") + (webView.url?.query.map { "?\($0)" } ?? "")

        if isOnX && currentFull != spaTarget {
            let spaResult = await waitForSearch(timeout: 2.4) {
                self.webView.evaluateJavaScript(
                    "history.pushState(null, '', \(Self.jsString(spaTarget))); window.dispatchEvent(new PopStateEvent('popstate'));",
                    completionHandler: nil
                )
            }
            if let spaResult { return spaResult }
            try Task.checkCancellation()
        }

        let loadResult = await waitForSearch(timeout: 24.0) {
            self.freshLoad(url)
        }
        try Task.checkCancellation()
        if let loadResult { return loadResult }
        if (webView.url?.path.lowercased() ?? "").contains("/login") {
            throw XError.notLoggedIn
        }
        throw XError.timeout
    }

    /// Loads a Twitter user's profile info and recent posts via the hidden webview.
    func userProfileAndTweets(handle: String, onProfile: ((UserProfile) -> Void)? = nil) async throws -> (profile: UserProfile?, posts: [Post]) {
        await lock.acquire()
        defer {
            onProfileCallback = nil
            lock.release()
        }
        onProfileCallback = onProfile
        try Task.checkCancellation()
        attach()
        await XSession.ensureCookies()
        try Task.checkCancellation()

        var clean = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@") { clean.removeFirst() }
        guard !clean.isEmpty, let url = URL(string: "https://x.com/\(clean)") else { throw XError.badResponse }
        let spaPath = url.path

        if isOnX && (webView.url?.path.lowercased() ?? "") != spaPath.lowercased() {
            let spaResult = await waitForProfile(timeout: 3.5, allowProfileOnly: false) {
                self.webView.evaluateJavaScript(
                    "history.pushState(null, '', \(Self.jsString(spaPath))); window.dispatchEvent(new PopStateEvent('popstate'));",
                    completionHandler: nil
                )
            }
            if let spaResult { return spaResult }
            try Task.checkCancellation()
        }

        let loadResult = await waitForProfile(timeout: 10.0, allowProfileOnly: true) {
            self.freshLoad(url)
        }
        try Task.checkCancellation()
        if let loadResult { return loadResult }
        if (webView.url?.path.lowercased() ?? "").contains("/login") {
            throw XError.notLoggedIn
        }
        throw XError.timeout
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
            .compactMap { $0 as? UIWindowScene }
            .compactMap { $0.keyWindow ?? $0.windows.first }
            .first
        window?.addSubview(webView)
    }

    func run(_ action: XAction, statusURL: URL?) async throws {
        await lock.acquire()
        defer { lock.release() }
        try Task.checkCancellation()
        attach()
        await XSession.ensureCookies()
        try Task.checkCancellation()

        let op: String
        var text = ""
        var target = statusURL
        switch action {
        case .like(let on): op = on ? "like" : "unlike"
        case .repost(let on): op = on ? "retweet" : "unretweet"
        case .reply(let t): op = "reply"; text = t
        case .post(let t): op = "post"; text = t; target = URL(string: "https://x.com/compose/post")
        case .notInterested: op = "notInterested"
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

    private var activeNav: WKNavigation?

    private func load(_ url: URL) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            navCont = c
            let token = UUID()
            navToken = token
            activeNav = webView.load(URLRequest(url: url))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if self?.navToken == token { self?.finishNav() }
            }
        }
    }

    private func finishNav() {
        activeNav = nil
        navCont?.resume()
        navCont = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if activeNav == nil || navigation === activeNav { finishNav() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if activeNav == nil || navigation === activeNav { finishNav() }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if activeNav == nil || navigation === activeNav { finishNav() }
    }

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
    if (op === 'notInterested') {
      const b = art.querySelector('[data-testid="caret"]');
      if (!b) return 'caret-not-found';
      clickEl(b);
      const item = await waitFor(() => {
        const items = Array.from(document.querySelectorAll('[role="menuitem"]'));
        return items.find(el => /not interested/i.test(el.textContent || ''));
      }, 3000);
      if (!item) return 'not-offered';
      item.click();
      await sleep(800);
      return 'ok';
    }
    return 'unknown-op';
    """
}
