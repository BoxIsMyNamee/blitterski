import UIKit
import WebKit

enum XOp: String {
    case forYou = "HomeTimeline"
    case following = "HomeLatestTimeline"
    var tabLabel: String { self == .forYou ? "for you" : "following" }
}

/// Tiny async mutex so only one X fetch drives the shared webview at a time.
@MainActor
final class AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }
}

/// Loads the real x.com/home in a hidden webview and listens to the timeline responses
/// X's own JS fetches. X's code handles signing, query ids, feature flags and headers.
/// Cookies come from the same default data store the login webview used.
@MainActor
final class XWebSource: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private let webView: WKWebView
    private let lock = AsyncLock()
    private var wanted: XOp = .following
    private var currentOp: XOp?
    private var pending: CheckedContinuation<[Post], Error>?
    private var pendingToken = UUID()
    private var triedTab = false
    private var seenOps: [String] = []
    private var lastEmptyNote: String?

    private static let hook = """
    (function(){
      const post = (url, body, status) => window.webkit.messageHandlers.xcapture.postMessage({url: url, body: body, status: status || 0});
      const isGql = u => /\\/graphql\\/[^/]+\\//.test(u || '');
      const wanted = u => /\\/graphql\\/[^/]+\\/(HomeLatest|HomeTimeline|FollowingTimeline)/i.test(u || '');
      const of = window.fetch;
      window.fetch = async function(...args) {
        const res = await of.apply(this, args);
        try {
          const u = (typeof args[0] === 'string') ? args[0] : (args[0] && args[0].url);
          if (wanted(u)) res.clone().text().then(t => post(u, t, res.status));
          else if (isGql(u)) post(u, '', res.status);
        } catch (e) {}
        return res;
      };
      const oo = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u) {
        this.__u = u;
        this.addEventListener('load', () => {
          try {
            if (wanted(this.__u)) post(this.__u, this.responseText, this.status);
            else if (isGql(this.__u)) post(this.__u, '', this.status);
          } catch (e) {}
        });
        return oo.apply(this, arguments);
      };
    })();
    """

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: XWebSource?
        init(_ t: XWebSource) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            guard let d = m.body as? [String: Any],
                  let url = d["url"] as? String,
                  let body = d["body"] as? String else { return }
            let status = d["status"] as? Int ?? 0
            Task { @MainActor in self.target?.handle(url: url, body: body, status: status) }
        }
    }

    override init() {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: XWebSource.hook,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = ucc
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        webView = WKWebView(frame: CGRect(x: -2000, y: 0, width: 1000, height: 1200), configuration: cfg)
        webView.customUserAgent = xUserAgent
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        super.init()
        webView.navigationDelegate = self
        ucc.add(WeakHandler(self), name: "xcapture")

        // The hidden timeline webview only needs GraphQL JSON (and tiny profile_images if DOM fallback runs).
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "xweb-block-media-v2",
            encodedContentRuleList: Self.blockMediaRules
        ) { [weak self] list, _ in
            guard let list else { return }
            Task { @MainActor [weak self] in
                self?.webView.configuration.userContentController.add(list)
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        currentOp = nil
    }

    private static let blockMediaRules = """
    [
      {
        "trigger": {
          "url-filter": ".*",
          "resource-type": ["image", "media", "font"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "profile_images"
        },
        "action": { "type": "ignore-previous-rules" }
      }
    ]
    """

    /// Park the webview offscreen in the key window so iOS doesn't throttle it.
    private func attach() {
        guard webView.superview == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .compactMap { $0.keyWindow ?? $0.windows.first }
            .first
        window?.addSubview(webView)
    }

    /// Fetch a page of posts. `loadMore` scrolls the hidden page to make X request the next page.
    /// Falls back to scraping rendered DOM tweets if GraphQL hasn't delivered posts.
    func fetch(_ op: XOp, loadMore: Bool) async throws -> [Post] {
        await lock.acquire()
        defer { lock.release() }
        attach()
        await XSession.ensureCookies()
        wanted = op
        let host = webView.url?.host?.lowercased() ?? ""
        let curPath = webView.url?.path.lowercased() ?? ""
        let alreadyOnHome = host.hasSuffix("x.com") && (curPath == "/home" || curPath == "/")
        let initialReload = !loadMore || currentOp != op || !alreadyOnHome
        let token = UUID()

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Post], Error>) in
            pending = cont
            pendingToken = token
            triedTab = false
            seenOps = []
            lastEmptyNote = nil
            if initialReload {
                if alreadyOnHome && !loadMore && currentOp != nil && currentOp != op {
                    // Already on x.com/home on the other tab: click the target tab first for an instant switch.
                    triedTab = true
                    clickTab(op)
                } else {
                    webView.load(URLRequest(url: URL(string: "https://x.com/home")!))
                }
            } else {
                webView.evaluateJavaScript("window.scrollTo(0, document.body.scrollHeight);", completionHandler: nil)
            }
            Task { @MainActor [weak self] in
                var isReloading = initialReload
                let intervals: [UInt64] = [
                    1_500_000_000, // 1.5s
                    1_500_000_000, // 3.0s
                    2_000_000_000, // 5.0s
                    2_500_000_000, // 7.5s
                    3_000_000_000, // 10.5s
                    3_500_000_000  // 14.0s
                ]
                for (i, ns) in intervals.enumerated() {
                    try? await Task.sleep(nanoseconds: ns)
                    guard let self, self.pendingToken == token, self.pending != nil else { return }
                    let path = self.webView.url?.path.lowercased() ?? ""
                    if path.contains("/login") || path.contains("/i/flow/login") {
                        self.currentOp = nil
                        if let p = self.pending {
                            self.pending = nil
                            p.resume(throwing: XError.notLoggedIn)
                        }
                        return
                    }
                    if isReloading {
                        if i == 1 && self.triedTab && self.seenOps.isEmpty {
                            // Tab click alone didn't trigger a fresh network fetch; reload x.com/home cleanly.
                            self.triedTab = false
                            self.webView.load(URLRequest(url: URL(string: "https://x.com/home")!))
                        } else if !self.triedTab || i == 2 || i == 3 {
                            self.triedTab = true
                            self.clickTab(self.wanted)
                        }
                    } else if i < 2 {
                        self.webView.evaluateJavaScript("""
                        (function(){
                          const retry = Array.from(document.querySelectorAll('[role="button"], button'))
                            .find(b => /retry|try again/i.test(b.innerText || ''));
                          if (retry) retry.click();
                          window.scrollBy(0, -450);
                          setTimeout(() => window.scrollTo(0, document.body.scrollHeight), 150);
                        })();
                        """, completionHandler: nil)
                    } else if i == 2 {
                        isReloading = true
                        self.currentOp = nil
                        self.triedTab = false
                        self.webView.load(URLRequest(url: URL(string: "https://x.com/home")!))
                    }

                    // DOM fallback at ~5s (for reloads), ~10.5s, and ~14s if GraphQL didn't produce tweets —
                    // ONLY if the active tab matches `wanted`.
                    if (isReloading && i == 2) || i == 4 || i == 5 {
                        let domPosts = await self.scrapeTimelineFromDOM(expectedTabLabel: self.wanted.tabLabel)
                        guard self.pendingToken == token, let p = self.pending else { return }
                        if !domPosts.isEmpty {
                            self.pending = nil
                            self.currentOp = op
                            p.resume(returning: domPosts)
                            return
                        }
                    }
                }
                if let self, self.pendingToken == token, let p = self.pending {
                    self.currentOp = nil
                    self.pending = nil
                    let curURL = self.webView.url?.absoluteString ?? "none"
                    let ops = self.seenOps.isEmpty ? "none" : self.seenOps.prefix(5).joined(separator: ", ")
                    let extra = self.lastEmptyNote.map { "; \($0)" } ?? ""
                    p.resume(throwing: XError.detail("Twitter timed out (url: \(curURL); ops: \(ops)\(extra)). Try again."))
                }
            }
        }
    }

    static var lastDebugSummary: String = "No Twitter timeline response captured yet. Pull to refresh Twitter first."

    func reset() {
        currentOp = nil
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {}

    private func handle(url: String, body: String, status: Int) {
        guard let m = url.range(of: #"/graphql/[^/]+/([^/?]+)"#, options: .regularExpression) else { return }
        let opName = String(url[m]).split(separator: "/").last.map(String.init) ?? ""
        let tag = "\(opName):\(status)"
        if seenOps.count < 8 && !seenOps.contains(tag) { seenOps.append(tag) }

        let lowerOp = opName.lowercased()
        let op: XOp?
        if lowerOp.contains("homelatest") || lowerOp.contains("followingtimeline") {
            op = .following
        } else if lowerOp.contains("hometimeline") {
            op = .forYou
        } else {
            op = nil
        }
        guard let op else { return }

        if op == wanted {
            guard pending != nil, let data = body.data(using: .utf8), !data.isEmpty else { return }
            let token = pendingToken
            let opsSnapshot = seenOps.joined(separator: ", ")
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let posts = try XTimelineParser.parse(data)
                    let diag = XTimelineParser.diagnose(data)
                    await MainActor.run {
                        XWebSource.lastDebugSummary = "wanted=\(op.rawValue) op=\(opName) status=\(status) bytes=\(data.count) parsed=\(posts.count)\nops=[\(opsSnapshot)]\n\(diag)"
                        guard let self, self.pendingToken == token, let cont = self.pending else { return }
                        guard !posts.isEmpty else {
                            self.lastEmptyNote = "\(opName) \(status) parsed 0 (\(data.count)B, \(diag))"
                            return
                        }
                        self.pending = nil
                        self.currentOp = op
                        cont.resume(returning: posts)
                    }
                } catch {
                    let diag = XTimelineParser.diagnose(data)
                    await MainActor.run {
                        XWebSource.lastDebugSummary = "wanted=\(op.rawValue) op=\(opName) status=\(status) bytes=\(data.count) err=\(error.localizedDescription)\nops=[\(opsSnapshot)]\n\(diag)"
                        guard let self, self.pendingToken == token, let cont = self.pending else { return }
                        self.pending = nil
                        self.currentOp = nil
                        cont.resume(throwing: error)
                    }
                }
            }
        } else if !triedTab, pending != nil {
            // The page opened on the other tab ("For you" vs "Following"). Click ours.
            triedTab = true
            clickTab(wanted)
        }
    }

    /// Fallback: if GraphQL interception missed or changed schema, scrape rendered tweets from the DOM,
    /// verifying that the active tab matches `expectedTabLabel` so For You never scrapes Following (or vice versa).
    private func scrapeTimelineFromDOM(expectedTabLabel: String) async -> [Post] {
        let js = """
        (function(expectedLabel){
          const selected = document.querySelector('[role="tab"][aria-selected="true"], [role="tablist"] [aria-selected="true"], [role="tab"][data-selected], [role="tab"][aria-current="page"], [role="tablist"] [data-active="true"]');
          if (selected) {
            const selText = (selected.innerText || '').trim().toLowerCase();
            if (selText && !selText.includes(expectedLabel)) {
              return '[]';
            }
          }
          const findAvatar = (a) => {
            const img = a.querySelector('[data-testid="Tweet-User-Avatar"] img')
              || a.querySelector('img[src*="profile_images"]')
              || a.querySelector('img[src*="abs.twimg.com"]');
            if (img && img.src) return img.src;
            const bgEl = a.querySelector('[style*="profile_images"]');
            if (bgEl) {
              const bm = (bgEl.style.backgroundImage || '').match(/url\\(["']?([^"')]+)["']?\\)/);
              if (bm) return bm[1];
            }
            return '';
          };
          const out = [];
          const seen = new Set();
          const root = document.querySelector('[data-testid="primaryColumn"]') || document.querySelector('main') || document;
          const arts = root.querySelectorAll('article[data-testid="tweet"], article');
          for (const a of arts) {
            try {
              const badge = Array.from(a.querySelectorAll('span')).some(s => {
                const t = (s.textContent || '').trim();
                return t === 'Ad' || t === 'Promoted';
              });
              if (badge) continue;
              const link = a.querySelector('a[href*="/status/"] time')?.closest('a')
                || a.querySelector('a[href*="/status/"]');
              const href = link?.getAttribute('href') || '';
              const m = href.match(/^\\/([^/]+)\\/status\\/(\\d+)/);
              if (!m) continue;
              const handle = m[1], id = m[2];
              if (seen.has(id)) continue;
              seen.add(id);
              let name = (a.querySelector('[data-testid="User-Name"] span')?.textContent || '').trim();
              if (!name || name.startsWith('@')) {
                const authorLink = a.querySelector('a[href="/' + handle + '"]');
                const cand = (authorLink?.innerText || '').split('\\n').map(s => s.trim()).find(s => s && !s.startsWith('@'));
                if (cand) name = cand;
              }
              if (!name) name = handle;
              const textEl = a.querySelector('[data-testid="tweetText"]') || a.querySelector('div[lang]');
              const text = (textEl?.innerText || '').trim();
              const dt = a.querySelector('time')?.getAttribute('datetime') || '';
              const av = findAvatar(a);
              const imgs = Array.from(a.querySelectorAll('[data-testid="tweetPhoto"] img, img[src*="pbs.twimg.com/media"]'))
                .map(i => i.src).filter(Boolean);
              if (!text && imgs.length === 0) continue;
              const social = a.querySelector('[data-testid="socialContext"]')?.innerText || '';
              out.push({ id, handle, name, text, dt, av, imgs, social });
            } catch (e) {}
          }
          return JSON.stringify(out);
        })('\(expectedTabLabel)');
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
            let imgs = ((item["imgs"] as? [String]) ?? []).compactMap(URL.init(string:))
            guard !text.isEmpty || !imgs.isEmpty else { return nil }
            let dtStr = (item["dt"] as? String) ?? ""
            let date = dtStr.isEmpty ? Date() : BlueskyClient.parseDate(dtStr)
            let avStr = (item["av"] as? String)?.replacingOccurrences(of: "_normal.", with: "_bigger.")
            let avURL = avStr.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            let social = (item["social"] as? String) ?? ""
            let repostedBy = social.lowercased().contains("repost")
                ? social.replacingOccurrences(of: " reposted", with: "", options: .caseInsensitive)
                : nil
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

    private func clickTab(_ op: XOp) {
        let js = """
        (function(label){
          const fire = (el) => {
            try {
              el.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, cancelable: true }));
              el.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true }));
              el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, cancelable: true }));
              el.dispatchEvent(new MouseEvent('mouseup', { bubbles: true, cancelable: true }));
            } catch (e) {}
            el.click();
          };
          const find = () => {
            const tabs = Array.from(document.querySelectorAll('[role="tab"], [role="tablist"] button, [role="tablist"] a'));
            const exact = tabs.find(t => (t.innerText || '').trim().toLowerCase() === label);
            if (exact) return exact;
            const partial = tabs.find(t => (t.innerText || '').toLowerCase().includes(label));
            if (partial) return partial;
            const btns = Array.from(document.querySelectorAll('button, a, div[role="tab"]')).filter(el => {
              const r = el.getBoundingClientRect();
              return r.top >= 0 && r.top < 280 && r.width > 20 && r.height > 16;
            });
            return btns.find(b => (b.innerText || '').trim().toLowerCase() === label);
          };
          const attempt = () => {
            const t = find();
            if (!t) return false;
            if (t.getAttribute('aria-selected') !== 'true') fire(t);
            return true;
          };
          if (attempt()) return;
          let n = 0;
          const iv = setInterval(() => {
            if (attempt() || ++n > 60) {
              clearInterval(iv);
            }
          }, 120);
        })('\(op.tabLabel)');
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }
}
