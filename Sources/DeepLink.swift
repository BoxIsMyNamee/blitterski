import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Deep Link Model & Parser

enum DeepLinkTarget: Equatable {
    case xPost(handle: String, id: String, url: URL)
    case xProfile(handle: String)
    case bskyPost(actor: String, rkey: String, url: URL)
    case bskyProfile(actor: String)

    var profileStub: UserProfile? {
        switch self {
        case .xProfile(let handle):
            return UserProfile(
                id: "x:\(handle.lowercased())",
                network: .x,
                handle: handle,
                name: "@\(handle)",
                avatarURL: nil
            )
        case .bskyProfile(let actor):
            let isDID = actor.lowercased().hasPrefix("did:")
            return UserProfile(
                id: "bsky:\(actor.lowercased())",
                network: .bluesky,
                handle: actor,
                name: isDID ? actor : "@\(actor)",
                avatarURL: nil,
                did: isDID ? actor : nil
            )
        case .xPost, .bskyPost:
            return nil
        }
    }
}

enum DeepLink {
    private static let xHosts: Set<String> = [
        "x.com", "twitter.com", "fxtwitter.com", "vxtwitter.com", "fixupx.com", "fixvx.com"
    ]

    private static let bskyHosts: Set<String> = [
        "bsky.app", "staging.bsky.app", "fxbsky.app", "vxbsky.app", "bskx.app"
    ]

    private static let xReservedPaths: Set<String> = [
        "home", "explore", "search", "notifications", "messages", "i", "intent",
        "compose", "settings", "login", "logout", "signup", "tos", "privacy",
        "hashtag", "share", "download", "about", "jobs", "help", "lists",
        "communities", "bookmarks", "spaces", "grok", "premium", "verified",
        "account", "oauth", "2", "flow", "status", "statuses"
    ]

    private static let xProfileSubtabs: Set<String> = [
        "with_replies", "media", "likes", "highlights", "articles", "photo", "header_photo", "affiliates"
    ]

    private static let bskyProfileSubtabs: Set<String> = [
        "follows", "followers", "media", "likes", "replies", "videos"
    ]

    static func parse(string: String) -> DeepLinkTarget? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil {
            return parse(url)
        }
        if let url = URL(string: "https://\(trimmed)") {
            return parse(url)
        }
        return nil
    }

    static func parse(_ url: URL) -> DeepLinkTarget? {
        guard let scheme = url.scheme?.lowercased() else { return nil }

        // 1. Custom scheme: blitterski://open?url=... or blitterski://profile/<net>/<handle> or blitterski://<host>/...
        if scheme == "blitterski" {
            let host = url.host?.lowercased() ?? ""

            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let rawParam = comps.queryItems?.first(where: { $0.name.lowercased() == "url" })?.value,
               !rawParam.isEmpty {
                let decoded = rawParam.trimmingCharacters(in: .whitespacesAndNewlines)
                if let inner = URL(string: decoded), inner.scheme?.lowercased() != "blitterski" {
                    return parse(inner)
                }
                if let inner = URL(string: "https://\(decoded)") {
                    return parse(inner)
                }
                return nil
            }

            if host == "profile" {
                let parts = cleanSegments(of: url)
                if parts.count >= 2 {
                    let net = parts[0].lowercased()
                    let actor = (parts[1].removingPercentEncoding ?? parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !actor.isEmpty else { return nil }
                    if net == "bsky" || net == "bluesky" {
                        return .bskyProfile(actor: stripLeadingAt(actor))
                    } else if net == "x" || net == "twitter" {
                        return .xProfile(handle: stripLeadingAt(actor))
                    }
                }
                return nil
            }

            // Passthrough: blitterski://x.com/... or blitterski://bsky.app/...
            if !host.isEmpty && host != "open" {
                var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                comps?.scheme = "https"
                if let httpsURL = comps?.url {
                    return parse(httpsURL)
                }
            }
            return nil
        }

        // 2. Web URLs: http / https
        guard scheme == "http" || scheme == "https", let rawHost = url.host?.lowercased() else {
            return nil
        }
        let host = normalizeHost(rawHost)
        let parts = cleanSegments(of: url)
        guard !parts.isEmpty else { return nil }

        if xHosts.contains(host) {
            return parseX(parts: parts)
        }
        if bskyHosts.contains(host) {
            return parseBluesky(parts: parts)
        }
        return nil
    }

    private static func parseX(parts: [String]) -> DeepLinkTarget? {
        // /i/web/status/<id>
        if parts.count >= 4,
           parts[0].lowercased() == "i",
           parts[1].lowercased() == "web",
           (parts[2].lowercased() == "status" || parts[2].lowercased() == "statuses"),
           isDigits(parts[3]),
           let canonical = URL(string: "https://x.com/i/status/\(parts[3])") {
            return .xPost(handle: "i", id: parts[3], url: canonical)
        }

        // /<handle>/status/<id> or /<handle>/statuses/<id>
        if parts.count >= 3,
           (parts[1].lowercased() == "status" || parts[1].lowercased() == "statuses"),
           isDigits(parts[2]) {
            let handle = stripLeadingAt(parts[0])
            guard !handle.isEmpty,
                  let canonical = URL(string: "https://x.com/\(handle)/status/\(parts[2])") else {
                return nil
            }
            return .xPost(handle: handle, id: parts[2], url: canonical)
        }

        // /<handle> or /<handle>/<subtab>
        if parts.count == 1 || (parts.count == 2 && xProfileSubtabs.contains(parts[1].lowercased())) {
            let handle = stripLeadingAt(parts[0])
            let lower = handle.lowercased()
            guard !lower.isEmpty,
                  !xReservedPaths.contains(lower),
                  isValidXHandle(handle) else {
                return nil
            }
            return .xProfile(handle: handle)
        }

        return nil
    }

    private static func parseBluesky(parts: [String]) -> DeepLinkTarget? {
        guard parts.count >= 2, parts[0].lowercased() == "profile" else {
            return nil
        }
        let actor = stripLeadingAt(parts[1].removingPercentEncoding ?? parts[1])
        guard !actor.isEmpty else { return nil }

        // /profile/<handleOrDid>/post/<rkey>
        if parts.count >= 4, parts[2].lowercased() == "post" {
            let rkey = parts[3]
            guard !rkey.isEmpty,
                  let canonical = URL(string: "https://bsky.app/profile/\(actor)/post/\(rkey)") else {
                return nil
            }
            return .bskyPost(actor: actor, rkey: rkey, url: canonical)
        }

        // /profile/<handleOrDid> or /profile/<handleOrDid>/<subtab>
        if parts.count == 2 || (parts.count == 3 && bskyProfileSubtabs.contains(parts[2].lowercased())) {
            return .bskyProfile(actor: actor)
        }

        return nil
    }

    private static func normalizeHost(_ host: String) -> String {
        for prefix in ["www.", "mobile.", "m."] {
            if host.hasPrefix(prefix) {
                return String(host.dropFirst(prefix.count))
            }
        }
        return host
    }

    private static func cleanSegments(of url: URL) -> [String] {
        url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
    }

    private static func stripLeadingAt(_ s: String) -> String {
        s.hasPrefix("@") ? String(s.dropFirst()) : s
    }

    private static func isDigits(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isNumber }
    }

    private static func isValidXHandle(_ handle: String) -> Bool {
        guard handle.count >= 1 && handle.count <= 30 else { return false }
        return handle.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

// MARK: - Deep Link Router

@MainActor
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()

    @Published var pendingPost: PostRoute? = nil
    @Published var pendingProfile: UserProfile? = nil
    @Published var loadingMessage: String? = nil

    private var activeTask: Task<Void, Never>?

    @discardableResult
    func handle(_ url: URL, store: FeedStore, nav: Nav) -> Bool {
        guard let target = DeepLink.parse(url) else { return false }
        open(target, store: store, nav: nav)
        return true
    }

    func open(_ target: DeepLinkTarget, store: FeedStore, nav: Nav) {
        switch target {
        case .xProfile, .bskyProfile:
            guard let stub = target.profileStub else { return }
            activeTask?.cancel()
            loadingMessage = nil
            nav.tab = 0
            pendingProfile = stub

        case .xPost, .bskyPost:
            activeTask?.cancel()
            loadingMessage = "Opening post…"
            activeTask = Task { [weak self] in
                let post = await store.loadPost(from: target)
                guard !Task.isCancelled, let self else { return }
                self.loadingMessage = nil
                if let post {
                    nav.tab = 0
                    self.pendingPost = PostRoute(postID: post.id, focusReply: false)
                } else {
                    store.toast = "Couldn't open that post. Make sure the matching account is connected."
                }
            }
        }
    }
}

// MARK: - Safari Userscript & Bookmarklet

enum DeepLinkUserscript {
    static let filename = "open-in-blitterski.user.js"

    static let bookmarklet = "javascript:(function(){location.href='blitterski://open?url='+encodeURIComponent(location.href);})();"

    static func script(autoRedirect: Bool) -> String {
        template.replacingOccurrences(
            of: "__AUTO_REDIRECT__",
            with: autoRedirect ? "true" : "false"
        )
    }

    static func tempFileURL(autoRedirect: Bool) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try script(autoRedirect: autoRedirect).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    private static let template = #"""
// ==UserScript==
// @name         Open in Blitterski
// @namespace    https://github.com/BoxIsMyNamee/blitterski
// @version      1.0
// @description  Adds a sleek floating "Open in Blitterski" button (and optional auto-redirect) on Twitter/X and Bluesky posts & profiles.
// @match        https://x.com/*
// @match        https://twitter.com/*
// @match        https://mobile.twitter.com/*
// @match        https://bsky.app/*
// @grant        none
// @run-at       document-idle
// ==/UserScript==

(function () {
  'use strict';

  const AUTO_REDIRECT = __AUTO_REDIRECT__;
  const BTN_ID = 'blitterski-open-pill';
  const RESERVED_X = new Set([
    'home', 'explore', 'search', 'notifications', 'messages', 'i', 'intent',
    'compose', 'settings', 'login', 'logout', 'signup', 'tos', 'privacy',
    'hashtag', 'share', 'download', 'about', 'jobs', 'help', 'lists',
    'communities', 'bookmarks', 'spaces', 'grok', 'premium', 'verified',
    'account', 'oauth', '2', 'flow', 'status', 'statuses'
  ]);
  const X_SUBTABS = new Set(['with_replies', 'media', 'likes', 'highlights', 'articles', 'photo', 'header_photo']);
  const BSKY_SUBTABS = new Set(['follows', 'followers', 'media', 'likes', 'replies', 'videos']);

  let dismissedForURL = null;
  let lastCheckedURL = '';

  function isSupportedURL(href) {
    try {
      const u = new URL(href);
      const host = u.hostname.toLowerCase().replace(/^(www\.|mobile\.|m\.)/, '');
      const parts = u.pathname.split('/').filter(Boolean);
      if (parts.length === 0) return false;

      if (host === 'x.com' || host === 'twitter.com') {
        if (parts.length >= 4 && parts[0].toLowerCase() === 'i' && parts[1].toLowerCase() === 'web' && /^status(es)?$/i.test(parts[2]) && /^\d+$/.test(parts[3])) {
          return true;
        }
        if (parts.length >= 3 && /^status(es)?$/i.test(parts[1]) && /^\d+$/.test(parts[2])) {
          return true;
        }
        if (parts.length === 1 || (parts.length === 2 && X_SUBTABS.has(parts[1].toLowerCase()))) {
          const handle = parts[0].replace(/^@/, '');
          return !RESERVED_X.has(handle.toLowerCase()) && /^[A-Za-z0-9_]{1,30}$/.test(handle);
        }
        return false;
      }

      if (host === 'bsky.app') {
        if (parts[0].toLowerCase() !== 'profile' || parts.length < 2) return false;
        if (parts.length >= 4 && parts[2].toLowerCase() === 'post') return true;
        if (parts.length === 2 || (parts.length === 3 && BSKY_SUBTABS.has(parts[2].toLowerCase()))) return true;
        return false;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  function deepLinkFor(href) {
    return 'blitterski://open?url=' + encodeURIComponent(href);
  }

  function removePill() {
    const existing = document.getElementById(BTN_ID);
    if (existing) existing.remove();
  }

  function ensurePill() {
    const href = window.location.href;
    if (!isSupportedURL(href) || dismissedForURL === href) {
      removePill();
      return;
    }

    if (AUTO_REDIRECT) {
      const key = 'blitterski_redir:' + href;
      if (!sessionStorage.getItem(key)) {
        sessionStorage.setItem(key, '1');
        window.location.href = deepLinkFor(href);
        return;
      }
    }

    let container = document.getElementById(BTN_ID);
    if (!container) {
      container = document.createElement('div');
      container.id = BTN_ID;
      Object.assign(container.style, {
        position: 'fixed',
        right: '16px',
        bottom: 'max(20px, calc(env(safe-area-inset-bottom) + 12px))',
        zIndex: '2147483647',
        display: 'flex',
        alignItems: 'center',
        gap: '6px',
        padding: '8px 10px 8px 14px',
        borderRadius: '9999px',
        background: 'rgba(29, 155, 240, 0.94)',
        color: '#ffffff',
        fontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif',
        fontSize: '14px',
        fontWeight: '600',
        boxShadow: '0 8px 24px rgba(0, 0, 0, 0.28)',
        backdropFilter: 'blur(12px)',
        WebkitBackdropFilter: 'blur(12px)',
        cursor: 'pointer',
        userSelect: 'none'
      });

      const link = document.createElement('a');
      link.dataset.role = 'open';
      link.textContent = 'Open in Blitterski';
      Object.assign(link.style, {
        color: '#ffffff',
        textDecoration: 'none',
        whiteSpace: 'nowrap'
      });

      const closeBtn = document.createElement('button');
      closeBtn.type = 'button';
      closeBtn.textContent = '×';
      closeBtn.setAttribute('aria-label', 'Dismiss');
      Object.assign(closeBtn.style, {
        border: 'none',
        background: 'rgba(255, 255, 255, 0.2)',
        color: '#ffffff',
        width: '22px',
        height: '22px',
        borderRadius: '9999px',
        fontSize: '15px',
        lineHeight: '20px',
        padding: '0',
        cursor: 'pointer',
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'center'
      });
      closeBtn.addEventListener('click', function (e) {
        e.preventDefault();
        e.stopPropagation();
        dismissedForURL = window.location.href;
        removePill();
      });

      container.appendChild(link);
      container.appendChild(closeBtn);
      (document.body || document.documentElement).appendChild(container);
    }

    const link = container.querySelector('a[data-role="open"]');
    if (link) {
      link.href = deepLinkFor(href);
    }
  }

  function tick() {
    const href = window.location.href;
    if (href !== lastCheckedURL) {
      lastCheckedURL = href;
      ensurePill();
    } else if (isSupportedURL(href) && dismissedForURL !== href && !document.getElementById(BTN_ID)) {
      ensurePill();
    }
  }

  const origPush = history.pushState;
  history.pushState = function () {
    const res = origPush.apply(this, arguments);
    setTimeout(tick, 50);
    return res;
  };
  const origReplace = history.replaceState;
  history.replaceState = function () {
    const res = origReplace.apply(this, arguments);
    setTimeout(tick, 50);
    return res;
  };
  window.addEventListener('popstate', function () { setTimeout(tick, 50); });

  tick();
  setInterval(tick, 600);
})();
"""#
}

struct UserscriptDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }

    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let str = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = str
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
