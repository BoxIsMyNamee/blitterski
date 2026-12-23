import UIKit
import WebKit

enum XAction {
    case like(Bool)      // true = like, false = unlike
    case repost(Bool)    // true = retweet, false = undo
    case reply(String)
    case post(String)
    case notInterested
    case follow(Bool)    // true = follow, false = unfollow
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

        // The hidden webview never needs large media or custom fonts, but allow tiny profile_images
        // so React Avatar components don't fire onerror and strip avatar <img> tags from the DOM.
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "xactions-block-media-v2",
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
      },
      {
        "trigger": {
          "url-filter": "profile_images"
        },
        "action": { "type": "ignore-previous-rules" }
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
    private var profileTargetHandle: String?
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

    private func isBackgroundNoiseOp(_ lowerURL: String) -> Bool {
        lowerURL.contains("notification")
            || lowerURL.contains("badge")
            || lowerURL.contains("grok")
            || lowerURL.contains("paywall")
            || lowerURL.contains("preference")
            || lowerURL.contains("earlyactiveuser")
            || lowerURL.contains("viewer")
    }

    private func handleCapture(url: String, body: String) {
        guard body.count > 120 else { return }
        let lower = url.lowercased()
        if isBackgroundNoiseOp(lower) { return }

        if detailCont != nil {
            handleDetail(url: url, body: body)
        }
        if searchCont != nil {
            handleSearch(body: body)
        }
        if profileCont != nil {
            handleProfileCapture(url: url, body: body)
        }
    }

    private func handleDetail(url: String, body: String) {
        guard let targetID = detailTargetID, detailCont != nil else { return }
        if url.contains("focalTweetId") && !url.contains(targetID) { return }
        guard body.contains("threaded_conversation") || body.contains("instructions") || body.contains("tweet_results") else { return }
        let token = detailToken
        let data = Data(body.utf8)
        let lower = url.lowercased()
        let looksLikeDetailOp = lower.contains("detail") || lower.contains("conversation") || body.contains("threaded_conversation")
        let mentionsFocal = body.contains(targetID)
        Task.detached(priority: .userInitiated) { [weak self] in
            let parsed = XTimelineParser.parseThread(data, focalID: targetID)
            let hasItems = !parsed.parents.isEmpty || !parsed.replies.isEmpty
            guard hasItems || (looksLikeDetailOp && mentionsFocal) else { return }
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
        guard searchCont != nil,
              (body.contains("search_timeline") || body.contains("tweet_results") || body.contains("user_results")) else { return }
        let token = searchToken
        let data = Data(body.utf8)
        Task.detached(priority: .userInitiated) { [weak self] in
            let parsed = XTimelineParser.parseSearch(data)
            guard !parsed.posts.isEmpty || !parsed.users.isEmpty else { return }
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

    private func handleProfileCapture(url: String, body: String) {
        guard profileCont != nil else { return }
        let token = profileToken
        let targetHandle = profileTargetHandle
        let data = Data(body.utf8)
        let hasTweets = body.contains("tweet_results") || body.contains("instructions")
        let hasUser = body.contains("screen_name") || body.contains("user_result") || body.contains("profile_")
        guard hasTweets || hasUser else { return }

        Task.detached(priority: .userInitiated) { [weak self] in
            let parsedProfile = hasUser ? XTimelineParser.parseUserProfile(data, matchingHandle: targetHandle) : nil
            let parsedPosts = hasTweets ? XTimelineParser.parseUserTweets(data) : []
            await MainActor.run {
                guard let self, self.profileToken == token, self.profileCont != nil else { return }
                if let u = parsedProfile {
                    let shouldReplace = self.capturedProfile == nil
                        || (self.capturedProfile?.followersCount == nil && u.followersCount != nil)
                        || (self.capturedProfile?.avatarURL == nil && u.avatarURL != nil)
                        || (self.capturedProfile?.bio.isEmpty == true && !u.bio.isEmpty)
                    if shouldReplace {
                        self.capturedProfile = u
                        self.onProfileCallback?(u)
                    }
                }
                if !parsedPosts.isEmpty {
                    self.finishProfile((self.capturedProfile, parsedPosts))
                }
            }
        }
    }

    private func finishProfile(_ result: (profile: UserProfile?, posts: [Post])?) {
        guard let cont = profileCont else { return }
        profileCont = nil
        profileTargetHandle = nil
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

    private func waitForProfile(handle: String, timeout: Double, allowProfileOnly: Bool, trigger: () -> Void) async -> (profile: UserProfile?, posts: [Post])? {
        if Task.isCancelled { return nil }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(profile: UserProfile?, posts: [Post])?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.capturedProfile = nil
                self.profileTargetHandle = handle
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
                    if self.capturedProfile == nil, let header = await self.scrapeProfileHeaderFromDOM(handle: handle) {
                        guard self.profileToken == token, self.profileCont != nil else { return }
                        self.capturedProfile = header
                        self.onProfileCallback?(header)
                    }
                    let domEarly = await self.scrapeProfileTweetsFromDOM(fallbackProfile: self.capturedProfile)
                    guard self.profileToken == token, self.profileCont != nil else { return }
                    if !domEarly.isEmpty {
                        self.finishProfile((self.capturedProfile, domEarly))
                        return
                    }
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard self.profileToken == token, self.profileCont != nil else { return }
                    if self.capturedProfile == nil, let header = await self.scrapeProfileHeaderFromDOM(handle: handle) {
                        guard self.profileToken == token, self.profileCont != nil else { return }
                        self.capturedProfile = header
                        self.onProfileCallback?(header)
                    }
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
                        if self.capturedProfile == nil, let header = await self.scrapeProfileHeaderFromDOM(handle: handle) {
                            self.capturedProfile = header
                        }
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

    /// Fallback: extract basic profile header fields from the rendered profile DOM if GraphQL didn't deliver them.
    private func scrapeProfileHeaderFromDOM(handle: String) async -> UserProfile? {
        let js = """
        (function(h){
          const clean = (h || '').toLowerCase();
          const avImg = document.querySelector('a[href$="/photo"] img, [data-testid^="UserAvatar"] img, img[src*="profile_images"]');
          let av = avImg?.src || '';
          if (!av) {
            const bgEl = Array.from(document.querySelectorAll('div[style*="profile_images"]'))[0];
            const m = (bgEl?.style?.backgroundImage || '').match(/url\\(["']?([^"')]+)["']?\\)/);
            if (m) av = m[1];
          }
          const banImg = document.querySelector('a[href$="/header_photo"] img, img[src*="profile_banners"]');
          let ban = banImg?.src || '';
          const bioEl = document.querySelector('[data-testid="UserDescription"]');
          const bio = (bioEl?.innerText || '').trim();
          const nameEl = document.querySelector('[data-testid="UserName"] span');
          const name = (nameEl?.textContent || '').trim();
          const btns = Array.from(document.querySelectorAll('main button, main [role="button"]'));
          const isFollowing = !!(
            document.querySelector('[data-testid$="-unfollow"]') ||
            btns.find(b => {
              const al = (b.getAttribute('aria-label') || '').trim();
              const tx = (b.innerText || '').trim();
              return /^following\\s+@/i.test(al) || /^following$/i.test(tx);
            })
          );
          if (!av && !bio && !name) return '';
          return JSON.stringify({ handle: h, name: name || h, av, ban, bio, isFollowing });
        })(\(Self.jsString(handle)));
        """
        guard let raw = (try? await webView.evaluateJavaScript(js)) as? String,
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let h = (d["handle"] as? String) ?? handle
        let name = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? h
        let av = (d["av"] as? String)?.replacingOccurrences(of: "_normal.", with: "_400x400.")
        let ban = (d["ban"] as? String)
        let bio = (d["bio"] as? String) ?? ""
        let isFollowing = (d["isFollowing"] as? Bool) ?? false
        return UserProfile(
            id: "x:\(h.lowercased())",
            network: .x,
            handle: h,
            name: name,
            avatarURL: av.flatMap { $0.isEmpty ? nil : URL(string: $0) },
            bio: bio,
            bannerURL: ban.flatMap { $0.isEmpty ? nil : URL(string: $0) },
            followingURI: isFollowing ? "x:following" : nil
        )
    }

    /// Fallback: if X didn't fire a GraphQL `UserTweets` call (or used a different endpoint name),
    /// extract the already-rendered `<article>` posts from the profile DOM.
    private func scrapeProfileTweetsFromDOM(fallbackProfile: UserProfile?) async -> [Post] {
        let js = """
        (function(){
          const out = [];
          const seen = new Set();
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
          const arts = document.querySelectorAll('article[data-testid="tweet"], article');
          for (const a of arts) {
            try {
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
      const wanted = u => typeof u === 'string' && u.indexOf('/graphql') !== -1;
      const of = window.fetch;
      window.fetch = async function(...args) {
        const res = await of.apply(this, args);
        try {
          const a0 = args[0];
          const u = (typeof a0 === 'string') ? a0 : (a0 && (a0.url || a0.href)) || '';
          if (wanted(u)) res.clone().text().then(t => post(u, t));
        } catch (e) {}
        return res;
      };
      const oo = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u) {
        this.__u = (typeof u === 'string') ? u : (u && u.href) || '';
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

        // Fallback / cold load: load the URL directly and return the instant GraphQL replies arrive.
        let loadResult = await waitForDetail(focalID: id, timeout: 6.5) {
            self.freshLoad(statusURL)
        }
        try Task.checkCancellation()
        if let loadResult { return loadResult }
        if (webView.url?.path.lowercased() ?? "").contains("/login") {
            throw XError.notLoggedIn
        }
        // DOM fallback: if X's new Relay page rendered replies without matching our GraphQL parser, scrape them.
        let dom = await scrapeThreadFromDOM(focalID: id)
        if !dom.parents.isEmpty || !dom.replies.isEmpty {
            return dom
        }
        return ([], [])
    }

    private static func parseDOMDate(_ iso: String, relative: String) -> Date {
        if !iso.isEmpty { return BlueskyClient.parseDate(iso) }
        let s = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return Date() }
        let lower = s.lowercased()
        if lower == "now" || lower == "just now" { return Date() }
        // Relative short forms like "12s", "5m", "3h", "2d"
        if let last = lower.last, let num = Double(lower.dropLast()) {
            switch last {
            case "s": return Date().addingTimeInterval(-num)
            case "m": return Date().addingTimeInterval(-num * 60)
            case "h": return Date().addingTimeInterval(-num * 3600)
            case "d": return Date().addingTimeInterval(-num * 86400)
            default: break
            }
        }
        // Short calendar dates like "Dec 20" or "Dec 20, 2025"
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["MMM d, yyyy", "MMM d"] {
            df.dateFormat = fmt
            if let d = df.date(from: s) {
                if fmt == "MMM d" {
                    let cal = Calendar.current
                    var comps = cal.dateComponents([.month, .day], from: d)
                    comps.year = cal.component(.year, from: Date())
                    if let candidate = cal.date(from: comps) {
                        return candidate > Date() ? (cal.date(byAdding: .year, value: -1, to: candidate) ?? candidate) : candidate
                    }
                }
                return d
            }
        }
        return Date()
    }

    private func scrapeThreadFromDOM(focalID: String) async -> (parents: [Post], replies: [Post]) {
        let js = """
        (function(focalID){
          const parents = [], replies = [];
          const seen = new Set([focalID]);
          let sawFocal = false;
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
          const findName = (a, handle) => {
            const u = a.querySelector('[data-testid="User-Name"] span');
            const ut = (u?.textContent || '').trim();
            if (ut && !ut.startsWith('@')) return ut;
            const target = '/' + handle.toLowerCase();
            for (const al of a.querySelectorAll('a[href]')) {
              if ((al.getAttribute('href') || '').toLowerCase() !== target) continue;
              const lines = (al.innerText || '').split('\\n').map(s => s.trim()).filter(Boolean);
              const cand = lines.find(s => !s.startsWith('@') && s.toLowerCase() !== handle.toLowerCase());
              if (cand) return cand;
            }
            return handle;
          };
          const parseCount = (raw) => {
            const s = (raw || '').replace(/,/g, '').trim();
            const m = s.match(/(\\d+(?:\\.\\d+)?)\\s*([KkMm])?/);
            if (!m) return 0;
            let n = parseFloat(m[1]);
            const suf = (m[2] || '').toLowerCase();
            if (suf === 'k') n *= 1000;
            else if (suf === 'm') n *= 1000000;
            return Math.round(n);
          };
          const readActionCount = (a, testIds, labelRe) => {
            for (const tid of testIds) {
              const el = a.querySelector('[data-testid="' + tid + '"]');
              if (el) {
                const txt = (el.innerText || '').trim();
                if (txt) return parseCount(txt);
                const al = el.getAttribute('aria-label') || '';
                if (/\\d/.test(al)) return parseCount(al);
              }
            }
            for (const b of a.querySelectorAll('button, [role="button"]')) {
              const al = (b.getAttribute('aria-label') || '').trim();
              if (labelRe.test(al)) {
                const txt = (b.innerText || '').trim();
                if (txt) return parseCount(txt);
                if (/\\d/.test(al)) return parseCount(al);
              }
            }
            return 0;
          };
          const hasLineBelow = (a) => {
            const ar = a.getBoundingClientRect();
            if (ar.height < 20) return false;
            for (const d of a.querySelectorAll('div, span')) {
              const r = d.getBoundingClientRect();
              if (r.width >= 1 && r.width <= 4 && r.height >= 14 && (r.left - ar.left) < 75 && r.bottom >= ar.bottom - 20) {
                const bg = getComputedStyle(d).backgroundColor;
                if (bg && bg !== 'rgba(0, 0, 0, 0)' && bg !== 'transparent') return true;
              }
            }
            return false;
          };
          // Find the vertical position of any "Discover more" heading so we stop before unrelated recommended tweets.
          let discoverTop = Infinity;
          for (const h of document.querySelectorAll('h2, span, div[dir="ltr"]')) {
            const t = (h.textContent || '').trim().toLowerCase();
            if (t === 'discover more' || t === 'more posts') {
              const r = h.getBoundingClientRect();
              if (r.top > 0 && r.top < discoverTop) discoverTop = r.top;
            }
          }
          const arts = Array.from(document.querySelectorAll('article[data-testid="tweet"], article'));
          const focalIdx = arts.findIndex(a => !!a.querySelector('a[href*="/status/' + focalID + '"]'));
          let prevReplyID = null;
          let prevReplyHandle = null;
          let prevHadLine = false;
          for (let i = 0; i < arts.length; i++) {
            const a = arts[i];
            try {
              const rect = a.getBoundingClientRect();
              if (rect.top >= discoverTop) break;
              if (i === focalIdx || (focalIdx === -1 && i === 0)) {
                sawFocal = true;
                continue;
              }
              const link = a.querySelector('a[href*="/status/"] time')?.closest('a')
                || a.querySelector('a[href*="/status/"]');
              const href = link?.getAttribute('href') || '';
              const m = href.match(/^\\/([^/]+)\\/status\\/(\\d+)/);
              if (!m) continue;
              const handle = m[1], id = m[2];
              if (id === focalID) { sawFocal = true; continue; }
              if (seen.has(id)) continue;
              seen.add(id);
              const name = findName(a, handle);
              const textEl = a.querySelector('[data-testid="tweetText"]') || a.querySelector('div[lang]');
              const text = (textEl?.innerText || '').trim();
              const timeEl = a.querySelector('time');
              const dt = timeEl?.getAttribute('datetime') || '';
              const relTime = (timeEl?.textContent || link?.textContent || '').trim();
              const av = findAvatar(a);
              const imgs = Array.from(a.querySelectorAll('[data-testid="tweetPhoto"] img, img[src*="pbs.twimg.com/media"]'))
                .map(i => i.src).filter(Boolean);
              if (!text && imgs.length === 0) continue;
              const replyCount = readActionCount(a, ['reply'], /reply|replies/i);
              const repostCount = readActionCount(a, ['retweet', 'unretweet'], /repost|retweet/i);
              const likeCount = readActionCount(a, ['like', 'unlike'], /like/i);
              const liked = !!a.querySelector('[data-testid="unlike"]');
              let replyParentID = '';
              if (sawFocal && prevReplyID) {
                const fullTextLower = (a.innerText || '').toLowerCase();
                if (prevHadLine || (prevReplyHandle && fullTextLower.includes('replying to @' + prevReplyHandle.toLowerCase()))) {
                  replyParentID = prevReplyID;
                }
              }
              const lineBelow = hasLineBelow(a);
              const item = { id, handle, name, text, dt, relTime, av, imgs, replyCount, repostCount, likeCount, liked, replyParentID };
              if (sawFocal) {
                replies.push(item);
                prevReplyID = id;
                prevReplyHandle = handle;
                prevHadLine = lineBelow;
              } else {
                parents.push(item);
              }
            } catch (e) {}
          }
          return JSON.stringify({ parents, replies });
        })(\(Self.jsString(focalID)));
        """
        guard let raw = (try? await webView.evaluateJavaScript(js)) as? String,
              let data = raw.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ([], [])
        }
        func mapItems(_ arr: [[String: Any]]) -> [Post] {
            arr.compactMap { item in
                guard let id = item["id"] as? String,
                      let handle = item["handle"] as? String else { return nil }
                let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? handle
                let text = (item["text"] as? String) ?? ""
                let imgs = ((item["imgs"] as? [String]) ?? []).compactMap(URL.init(string:))
                guard !text.isEmpty || !imgs.isEmpty else { return nil }
                let dtStr = (item["dt"] as? String) ?? ""
                let relStr = (item["relTime"] as? String) ?? ""
                let date = Self.parseDOMDate(dtStr, relative: relStr)
                let avStr = (item["av"] as? String)?.replacingOccurrences(of: "_normal.", with: "_bigger.")
                let avURL = avStr.flatMap { $0.isEmpty ? nil : URL(string: $0) }
                let replyCount = (item["replyCount"] as? Int) ?? 0
                let repostCount = (item["repostCount"] as? Int) ?? 0
                let likeCount = (item["likeCount"] as? Int) ?? 0
                let liked = (item["liked"] as? Bool) ?? false
                let parentID = (item["replyParentID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return Post(
                    id: id, network: .x, authorHandle: handle, authorName: name,
                    avatarURL: avURL, text: text, createdAt: date,
                    replyCount: replyCount, repostCount: repostCount, likeCount: likeCount,
                    images: imgs,
                    url: URL(string: "https://x.com/\(handle)/status/\(id)"),
                    liked: liked,
                    isReply: true,
                    replyParentID: parentID
                )
            }
        }
        let p = mapItems((dict["parents"] as? [[String: Any]]) ?? [])
        let r = mapItems((dict["replies"] as? [[String: Any]]) ?? [])
        return (p, r)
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
            let spaResult = await waitForProfile(handle: clean, timeout: 3.5, allowProfileOnly: false) {
                self.webView.evaluateJavaScript(
                    "history.pushState(null, '', \(Self.jsString(spaPath))); window.dispatchEvent(new PopStateEvent('popstate'));",
                    completionHandler: nil
                )
            }
            if let spaResult { return spaResult }
            try Task.checkCancellation()
        }

        let loadResult = await waitForProfile(handle: clean, timeout: 10.0, allowProfileOnly: true) {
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
        case .follow(let on): op = on ? "follow" : "unfollow"
        }
        guard let target else { throw XError.badResponse }

        // Tweet id for finding the right article on the status page.
        let id = statusURL?.lastPathComponent ?? ""

        // If the hidden webview is already on this status/profile page,
        // run the action immediately without reloading the page.
        let samePage = (target.path != "/compose/post") && (webView.url?.path.lowercased() == target.path.lowercased())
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

    private static let script = #"""
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const waitFor = async (fn, ms) => {
      const t = Date.now();
      while (Date.now() - t < (ms || 15000)) { const v = fn(); if (v) return v; await sleep(250); }
      return null;
    };
    const clickEl = el => { el.scrollIntoView({block: 'center'}); el.click(); };
    const typeInto = async (t) => {
      const box = await waitFor(() =>
        document.querySelector('[data-testid="tweetTextarea_0"]') ||
        document.querySelector('[role="textbox"][contenteditable="true"]') ||
        document.querySelector('[contenteditable="true"]')
      );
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

    if (op === 'follow' || op === 'unfollow') {
      const findFollowBtn = (wantFollow) => {
        const scope = document.querySelector('main') || document;
        const direct = scope.querySelector(wantFollow ? '[data-testid$="-follow"]' : '[data-testid$="-unfollow"]');
        if (direct) return direct;
        const btns = Array.from(scope.querySelectorAll('button, [role="button"]'));
        return btns.find(b => {
          const al = (b.getAttribute('aria-label') || '').trim();
          const tx = (b.innerText || '').trim();
          if (wantFollow) {
            return /^follow\s+@/i.test(al) || /^follow$/i.test(tx);
          } else {
            return /^following\s+@/i.test(al) || /^following$/i.test(tx);
          }
        }) || null;
      };
      const target = await waitFor(() => findFollowBtn(op === 'follow') || findFollowBtn(op !== 'follow'), 10000);
      if (!target) return 'follow-button-not-found';
      const exact = findFollowBtn(op === 'follow');
      if (!exact) return 'already';
      clickEl(exact);
      if (op === 'unfollow') {
        const confirm = await waitFor(() => {
          const direct = document.querySelector('[data-testid="confirmationSheetConfirm"]');
          if (direct) return direct;
          const btns = Array.from(document.querySelectorAll('button, [role="button"]'));
          return btns.find(b => /^unfollow$/i.test((b.innerText || '').trim())) || null;
        }, 4000);
        if (confirm) confirm.click();
      }
      await sleep(800);
      return 'ok';
    }

    const findActionBtn = (root, kind) => {
      if (!root) return null;
      const direct = root.querySelector('[data-testid="' + kind + '"]');
      if (direct) return direct;
      const btns = Array.from(root.querySelectorAll('button, [role="button"]'));
      if (kind === 'like') {
        return btns.find(el => {
          const l = (el.getAttribute('aria-label') || '').trim();
          return /\blike\b/i.test(l) && !/\bunlike\b|\bliked\b/i.test(l) && el.getAttribute('aria-pressed') !== 'true';
        }) || null;
      }
      if (kind === 'unlike') {
        return btns.find(el => {
          const l = (el.getAttribute('aria-label') || '').trim();
          return /\bunlike\b|\bliked\b/i.test(l) || (/\blike\b/i.test(l) && el.getAttribute('aria-pressed') === 'true');
        }) || null;
      }
      if (kind === 'retweet') {
        return btns.find(el => {
          const l = (el.getAttribute('aria-label') || '').trim();
          return /\brepost\b|\bretweet\b/i.test(l) && !/\bundo\b|\bunrepost\b|\bunretweet\b|\breposted\b|\bretweeted\b/i.test(l) && el.getAttribute('aria-pressed') !== 'true';
        }) || null;
      }
      if (kind === 'unretweet') {
        return btns.find(el => {
          const l = (el.getAttribute('aria-label') || '').trim();
          return /\bundo\b.*\b(repost|retweet)\b|\bunrepost\b|\bunretweet\b|\breposted\b|\bretweeted\b/i.test(l) || (/\brepost\b|\bretweet\b/i.test(l) && el.getAttribute('aria-pressed') === 'true');
        }) || null;
      }
      if (kind === 'reply') {
        return btns.find(el => /\breply\b/i.test(el.getAttribute('aria-label') || '')) || null;
      }
      if (kind === 'caret') {
        return btns.find(el => /^more\b/i.test((el.getAttribute('aria-label') || '').trim())) || null;
      }
      return null;
    };
    const hasAnyAction = (root) => !!(
      findActionBtn(root, 'like') ||
      findActionBtn(root, 'unlike') ||
      findActionBtn(root, 'reply')
    );

    const art = await waitFor(() => {
      const t = document.querySelector('a[href*="/status/' + id + '"] time');
      const a1 = t ? t.closest('article') : null;
      if (a1 && hasAnyAction(a1)) return a1;
      const link = document.querySelector('a[href*="/status/' + id + '"]');
      const a2 = link ? link.closest('article') : null;
      if (a2 && hasAnyAction(a2)) return a2;
      const articles = Array.from(document.querySelectorAll('article'));
      const byHref = articles.find(a => a.querySelector('a[href*="/status/' + id + '"]') && hasAnyAction(a));
      if (byHref) return byHref;
      const byTestId = document.querySelector('article[data-testid="tweet"]');
      if (byTestId && hasAnyAction(byTestId)) return byTestId;
      const firstArt = articles.find(hasAnyAction);
      if (firstArt) return firstArt;
      const main = document.querySelector('main');
      if (main && hasAnyAction(main)) return main;
      return null;
    });
    if (!art) return 'tweet-not-found';

    if (op === 'like' || op === 'unlike') {
      const b = findActionBtn(art, op);
      if (!b) {
        const opp = findActionBtn(art, op === 'like' ? 'unlike' : 'like');
        return opp ? 'already' : (op + '-button-not-found');
      }
      clickEl(b); await sleep(800); return 'ok';
    }
    if (op === 'retweet' || op === 'unretweet') {
      const b = findActionBtn(art, op);
      if (!b) {
        const opp = findActionBtn(art, op === 'retweet' ? 'unretweet' : 'retweet');
        return opp ? 'already' : (op + '-button-not-found');
      }
      clickEl(b);
      const c = await waitFor(() => {
        const direct = document.querySelector('[data-testid="' + op + 'Confirm"]');
        if (direct) return direct;
        const items = Array.from(document.querySelectorAll('[role="menuitem"], [role="option"]'));
        return items.find(el => op === 'unretweet'
          ? /undo\s+(repost|retweet)/i.test(el.textContent || '')
          : /^\s*(repost|retweet)\s*$/i.test(el.textContent || '')
        ) || null;
      });
      if (!c) return 'confirm-not-found';
      c.click(); await sleep(800); return 'ok';
    }
    if (op === 'reply') {
      const b = findActionBtn(art, 'reply');
      if (!b) return 'reply-button-not-found';
      clickEl(b);
      if (!(await typeInto(text))) return 'editor-not-found';
      return await submit();
    }
    if (op === 'notInterested') {
      const b = findActionBtn(art, 'caret');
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
    """#
}
