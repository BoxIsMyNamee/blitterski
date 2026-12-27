import SwiftUI

#if targetEnvironment(macCatalyst)
extension Notification.Name {
    static let macCompose = Notification.Name("blitterski.mac.compose")
    static let macRefresh = Notification.Name("blitterski.mac.refresh")
    static let macSelectTab = Notification.Name("blitterski.mac.selectTab")
    static let macNavigateBack = Notification.Name("blitterski.mac.navigateBack")
}
#endif

@main
struct TwitterApp: App {
    @StateObject private var store = FeedStore()
    @StateObject private var config = FeedConfig()
    @StateObject private var theme = Theme()

    init() {
        LocalNotificationManager.shared.registerBackgroundTask()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(config)
                .environmentObject(theme)
                .tint(theme.accent)
                .task { await store.bootstrap() }
                #if targetEnvironment(macCatalyst)
                .onAppear { MacSwipeBus.shared.start() }
                #endif
        }
        #if targetEnvironment(macCatalyst)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Post") {
                    NotificationCenter.default.post(name: .macCompose, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Navigation") {
                Button("Refresh Feed") {
                    NotificationCenter.default.post(name: .macRefresh, object: nil)
                }
                .keyboardShortcut("r", modifiers: .command)
                Divider()
                Button("Home") {
                    NotificationCenter.default.post(name: .macSelectTab, object: 0)
                }
                .keyboardShortcut("1", modifiers: .command)
                Button("Search") {
                    NotificationCenter.default.post(name: .macSelectTab, object: 1)
                }
                .keyboardShortcut("2", modifiers: .command)
                Button("Alerts") {
                    NotificationCenter.default.post(name: .macSelectTab, object: 2)
                }
                .keyboardShortcut("3", modifiers: .command)
                Button("Profile") {
                    NotificationCenter.default.post(name: .macSelectTab, object: 3)
                }
                .keyboardShortcut("4", modifiers: .command)
                Button("Settings") {
                    NotificationCenter.default.post(name: .macSelectTab, object: 4)
                }
                .keyboardShortcut("5", modifiers: .command)
            }
        }
        #endif
    }
}

/// iOS 26.1+: the system TabView, which gives the real Liquid Glass tab bar (with the sliding
/// lens on the selected tab), plus the feed switcher as its bottom accessory.
/// Older iOS & macOS: custom floating bars.
struct RootView: View {
    @EnvironmentObject var store: FeedStore
    @StateObject private var nav = Nav()
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme
    @ObservedObject private var browser = InAppBrowser.shared
    @ObservedObject private var deepLink = DeepLinkRouter.shared
    @Environment(\.scenePhase) private var phase
    @State private var showBootSplash = true
    @State private var bootAppScale: CGFloat = 1.08

    private var isBootReady: Bool {
        guard store.bootstrapped else { return false }
        guard let active = config.shown.first(where: { $0.id == nav.feed }) ?? config.shown.first else { return true }
        if !store.xConnected && store.bskyHandle == nil { return true }
        let st = store.state(for: active)
        return st.loadedOnce && !st.loading
    }

    var body: some View {
        content
            #if !targetEnvironment(macCatalyst)
            .scaleEffect(showBootSplash ? bootAppScale : 1.0)
            #endif
            .environmentObject(nav)
            .environment(\.openURL, OpenURLAction { url in
                if deepLink.handle(url, store: store, nav: nav) {
                    return .handled
                }
                return browser.open(url)
            })
            .onOpenURL { url in
                if !deepLink.handle(url, store: store, nav: nav) {
                    store.toast = "Unsupported link"
                }
            }
            .onChange(of: phase) { p in
                if p == .background {
                    LocalNotificationManager.shared.scheduleNextRefresh()
                    return
                }
                guard p == .active else { return }
                if nav.tab == 2 {
                    Task { await store.loadNotifications(markSeen: true) }
                } else {
                    Task { await store.refreshUnreadAlerts() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openAlertsTab)) { _ in
                nav.tab = 2
                Task { await store.loadNotifications() }
            }
            #if targetEnvironment(macCatalyst)
            .onReceive(NotificationCenter.default.publisher(for: .macCompose)) { _ in
                nav.showCompose = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .macRefresh)) { _ in
                guard let f = config.shown.first(where: { $0.id == nav.feed }) else { return }
                Task { await store.refresh(f) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macSelectTab)) { note in
                guard let tab = note.object as? Int else { return }
                if nav.tab == tab {
                    nav.triggerScrollToTop()
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { nav.tab = tab }
                }
            }
            #endif
            .sheet(isPresented: $nav.showCompose, onDismiss: { nav.quotingPost = nil }) {
                ComposeView(quotedPost: nav.quotingPost)
            }
            #if !targetEnvironment(macCatalyst)
            .sheet(item: $browser.active) { item in
                SafariSheetView(url: item.url, tint: UIColor(theme.accent))
                    .ignoresSafeArea()
            }
            #endif
            .overlay { InAppPiPOverlay() }
            .overlay { MediaOverlayHost() }
            .overlay(alignment: .top) {
                if let msg = deepLink.loadingMessage {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(msg).font(.footnote)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .glass(in: RoundedRectangle(cornerRadius: 14))
                    .padding(.top, 8).padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else if let t = store.toast {
                    Text(t)
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .glass(in: RoundedRectangle(cornerRadius: 14))
                        .padding(.top, 8).padding(.horizontal, 16)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .overlay {
                if showBootSplash {
                    BootSplashOverlay(
                        isReady: isBootReady,
                        onOutroStart: {
                            #if !targetEnvironment(macCatalyst)
                            withAnimation(.timingCurve(0.65, 0, 0.35, 1, duration: 0.55)) {
                                bootAppScale = 1.0
                            }
                            #endif
                        },
                        onComplete: {
                            showBootSplash = false
                        }
                    )
                }
            }
            .animation(.easeInOut, value: store.toast)
            .task(id: store.toast) {
                guard store.toast != nil else { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                store.toast = nil
            }
    }

    @ViewBuilder private var content: some View {
        #if targetEnvironment(macCatalyst)
        MacDesktopRoot()
        #elseif compiler(>=6.2)
        if #available(iOS 26.1, *) {
            NativeRoot().onAppear { nav.bottomInset = 0 }
        } else {
            customRoot
        }
        #else
        customRoot
        #endif
    }

    private var customRoot: some View {
        ZStack {
            page(0) { HomeView(openSettings: { nav.tab = 3 }) }
            page(1) { SearchView() }
            page(2) { NotificationsView() }
            page(3) { MyProfileView() }
        }
        .overlay(alignment: .bottom) { FloatingBars() }
    }

    private func page<V: View>(_ i: Int, @ViewBuilder _ v: () -> V) -> some View {
        v().opacity(nav.tab == i ? 1 : 0).allowsHitTesting(nav.tab == i)
    }
}

#if compiler(>=6.2) && !targetEnvironment(macCatalyst)
@available(iOS 26.1, *)
struct NativeRoot: View {
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var store: FeedStore

    var body: some View {
        TabView(selection: $nav.tab) {
            HomeView(openSettings: { nav.tab = 3 })
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !nav.hideBars && !config.shown.isEmpty {
                        FeedSwitcherRow()
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: nav.hideBars)
                .tabItem { Label("Home", systemImage: "house.fill") }.tag(0)
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(1)
            NotificationsView()
                .tabItem { Label("Alerts", systemImage: "bell.fill") }.tag(2)
                .badge(store.unreadAlertsCount)
            MyProfileView()
                .tabItem { Label("Profile", systemImage: "person.crop.circle.fill") }.tag(3)
        }
    }
}
#endif

// MARK: - Home

struct PostRoute: Hashable {
    let postID: String
    let focusReply: Bool
}

private struct OpenPostKey: EnvironmentKey {
    static let defaultValue: (PostRoute) -> Void = { _ in }
}

private struct OpenProfileKey: EnvironmentKey {
    static let defaultValue: (UserProfile) -> Void = { _ in }
}

extension EnvironmentValues {
    var openPost: (PostRoute) -> Void {
        get { self[OpenPostKey.self] }
        set { self[OpenPostKey.self] = newValue }
    }
    var openProfile: (UserProfile) -> Void {
        get { self[OpenProfileKey.self] }
        set { self[OpenProfileKey.self] = newValue }
    }
}

struct HomeView: View {
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @ObservedObject private var deepLink = DeepLinkRouter.shared
    let openSettings: () -> Void
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                #if targetEnvironment(macCatalyst)
                MacFeedTabBar()
                #endif
                if config.shown.isEmpty {
                    Spacer()
                    Text("No feeds selected.\nChoose some in Settings > Choose feeds.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    // All pages stay alive (keeps scroll positions); only the selected one is visible.
                    ZStack {
                        ForEach(config.shown) { f in
                            FeedPage(feed: f, isActive: f.id == nav.feed, openSettings: openSettings, open: { path.append($0) })
                                .opacity(f.id == nav.feed ? 1 : 0)
                                .allowsHitTesting(f.id == nav.feed)
                                .environment(\.mediaActive, f.id == nav.feed && nav.tab == 0 && !nav.hideBars)
                        }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: PostRoute.self) { PostDetailView(route: $0).toolbar(.hidden, for: .tabBar) }
            .navigationDestination(for: UserProfile.self) { ProfileView(initialProfile: $0).toolbar(.hidden, for: .tabBar) }
        }
        .environment(\.openPost, { path.append($0) })
        .environment(\.openProfile, { path.append($0) })
        .onAppear {
            ensureSelection()
            consumePendingDeepLink()
        }
        .onChange(of: config.shown) { _ in ensureSelection() }
        .onChange(of: deepLink.pendingPost) { _ in consumePendingDeepLink() }
        .onChange(of: deepLink.pendingProfile) { _ in consumePendingDeepLink() }
        .onChange(of: path.count) { count in if nav.tab == 0 { nav.hideBars = count > 0 } }
        .onChange(of: nav.tab) { t in if t == 0 { nav.hideBars = !path.isEmpty } }
        .onChange(of: nav.scrollToTop) { _ in
            if nav.tab == 0 && !path.isEmpty { path = NavigationPath() }
        }
        #if targetEnvironment(macCatalyst)
        .onReceive(NotificationCenter.default.publisher(for: .macNavigateBack)) { _ in
            if nav.tab == 0 && !path.isEmpty { path.removeLast() }
        }
        #endif
    }

    private func ensureSelection() {
        if !config.shown.contains(where: { $0.id == nav.feed }) {
            nav.feed = config.shown.first?.id ?? ""
        }
    }

    private func consumePendingDeepLink() {
        if let post = deepLink.pendingPost {
            deepLink.pendingPost = nil
            path.append(post)
        } else if let profile = deepLink.pendingProfile {
            deepLink.pendingProfile = nil
            path.append(profile)
        }
    }
}

struct FeedPage: View {
    let feed: FeedDef
    let isActive: Bool
    let openSettings: () -> Void
    let open: (PostRoute) -> Void
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @State private var visibleIDs: Set<String> = []
    @State private var didRestoreScroll = false

    var body: some View {
        let state = store.state(for: feed)
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("feed-top")
                    #if !targetEnvironment(macCatalyst)
                    mobileHeader
                    #endif
                    #if targetEnvironment(macCatalyst)
                    if state.loading && !state.posts.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Refreshing…")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        Divider()
                    }
                    #endif
                    if let e = state.error {
                        VStack(spacing: 8) {
                            Text(e).font(.footnote).foregroundStyle(.red)
                            Button("Try again") { Task { await store.refresh(feed) } }
                                .buttonStyle(.bordered)
                        }
                        .padding()
                    }
                    if state.posts.isEmpty && state.loading {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                    if state.posts.isEmpty && !state.loading && state.error == nil && state.loadedOnce {
                        Text("Nothing here yet. Connect your accounts in Settings (profile tab).")
                            .font(.footnote).foregroundStyle(.secondary).padding()
                    }
                    let posts = state.posts
                    let lastID = posts.last?.id
                    ForEach(Array(posts.enumerated()), id: \.element.id) { idx, p in
                        let connectsAbove = idx > 0 && Self.isConnectedReply(parent: posts[idx - 1], child: p)
                        let connectsBelow = idx + 1 < posts.count && Self.isConnectedReply(parent: p, child: posts[idx + 1])
                        row(p, lastID: lastID, threadAbove: connectsAbove, threadBelow: connectsBelow)
                            .id(p.id)
                    }
                    if state.loading && !state.posts.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                    Color.clear.frame(height: nav.bottomInset) // room under the custom floating bars
                }
            }
            .onChange(of: nav.scrollToTop) { _ in
                if isActive && nav.tab == 0 {
                    store.saveScrollPosition(feedID: feed.id, postID: nil)
                    withAnimation { proxy.scrollTo("feed-top", anchor: .top) }
                }
            }
            .refreshable {
                visibleIDs.removeAll()
                store.saveScrollPosition(feedID: feed.id, postID: nil)
                await store.refresh(feed)
            }
            .task(id: isActive) {
                guard isActive else { return }
                let st = store.state(for: feed)
                if !st.loadedOnce {
                    if store.restoreCachedFeed(feed) {
                        await restoreScrollPosition(using: proxy)
                    } else {
                        didRestoreScroll = true
                        await store.refresh(feed)
                    }
                } else if !didRestoreScroll {
                    await restoreScrollPosition(using: proxy)
                }
                prefetchSubtitlesAhead(from: 0, in: store.state(for: feed).posts)
            }
        }
        .task(id: state.posts.count) {
            // Warm the cache around the restored scroll position (or top) so images are ready immediately.
            let posts = state.posts
            let startIdx: Int
            if let savedID = store.savedScrollPosition(for: feed.id),
               let idx = posts.firstIndex(where: { $0.id == savedID }) {
                startIdx = max(0, idx - 5)
            } else {
                startIdx = 0
            }
            let slice = posts.dropFirst(startIdx).prefix(60)
            let urls = slice.flatMap { p in
                [p.avatarURL].compactMap { $0 } + p.images + p.videos.compactMap(\.poster)
            }
            await ImageLoader.shared.prefetch(urls)
            if isActive {
                prefetchSubtitlesAhead(from: startIdx, in: posts)
            }
        }
    }

    private func restoreScrollPosition(using proxy: ScrollViewProxy) async {
        let savedID = store.savedScrollPosition(for: feed.id)
        let posts = store.state(for: feed).posts
        guard let savedID, posts.contains(where: { $0.id == savedID }) else {
            didRestoreScroll = true
            return
        }
        // Let LazyVStack mount its first pass, jump to the saved post, then refine once after layout settles.
        try? await Task.sleep(nanoseconds: 60_000_000)
        proxy.scrollTo(savedID, anchor: .top)
        try? await Task.sleep(nanoseconds: 180_000_000)
        proxy.scrollTo(savedID, anchor: .top)
        didRestoreScroll = true
    }

    private func updateTopVisiblePost() {
        guard isActive, didRestoreScroll, !visibleIDs.isEmpty else { return }
        let posts = store.state(for: feed).posts
        if let top = posts.first(where: { visibleIDs.contains($0.id) }) {
            store.saveScrollPosition(feedID: feed.id, postID: top.id)
        }
    }

    private static func isConnectedReply(parent: Post, child: Post) -> Bool {
        if child.replyParentID == parent.id { return true }
        if child.network == parent.network && child.isReply {
            let prefix = "@\(parent.authorHandle.lowercased())"
            if child.text.lowercased().hasPrefix(prefix) { return true }
        }
        return false
    }

    private func prefetchSubtitlesAhead(from index: Int, in posts: [Post]) {
        guard VideoPrefs.shared.captionsEnabled, Translator.shared.hasGeminiKey, !posts.isEmpty else { return }
        let end = min(posts.count, index + 16)
        guard index < end else { return }
        let upcomingVideos = posts[index..<end].flatMap { p in
            p.videos + (p.quote?.videos ?? [])
        }
        if !upcomingVideos.isEmpty {
            VideoSubtitleService.shared.prefetchSubtitles(for: upcomingVideos)
        }
    }

    private func row(_ p: Post, lastID: String?, threadAbove: Bool = false, threadBelow: Bool = false) -> some View {
        VStack(spacing: 0) {
            SwipeRow(liked: p.liked,
                     onLike: { Task { await store.toggleLike(p) } }) {
                PostRow(post: p,
                        onOpen: { open(PostRoute(postID: p.id, focusReply: false)) },
                        onReply: { open(PostRoute(postID: p.id, focusReply: true)) },
                        threadLineAbove: threadAbove,
                        threadLineBelow: threadBelow)
                    .padding(EdgeInsets(top: threadAbove ? 0 : 12,
                                        leading: 14,
                                        bottom: threadBelow ? 0 : 10,
                                        trailing: 14))
            }
            if !threadBelow {
                Divider()
            }
        }
        .onAppear {
            visibleIDs.insert(p.id)
            updateTopVisiblePost()
            if isActive && VideoPrefs.shared.captionsEnabled && Translator.shared.hasGeminiKey {
                let posts = store.state(for: feed).posts
                if let idx = posts.firstIndex(where: { $0.id == p.id }) {
                    prefetchSubtitlesAhead(from: idx, in: posts)
                }
            }
            if p.id == lastID { Task { await store.loadMore(feed) } }
        }
        .onDisappear {
            visibleIDs.remove(p.id)
            updateTopVisiblePost()
        }
    }

    #if !targetEnvironment(macCatalyst)
    private var mobileHeader: some View {
        HStack {
            Button(action: openSettings) {
                Image(systemName: "line.3.horizontal").font(.title3).foregroundStyle(.primary)
            }
            Spacer()
            Button { nav.tab = 3 } label: {
                if let url = store.bskyAvatarURL {
                    Avatar(url: url, size: 30)
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.title2).foregroundStyle(theme.accent)
                }
            }
            .buttonStyle(.plain)
            Spacer()
            Color.clear.frame(width: 24, height: 24)
        }
        .padding(.horizontal).padding(.vertical, 8)
    }
    #endif
}
