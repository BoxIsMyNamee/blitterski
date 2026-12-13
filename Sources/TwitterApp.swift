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
    @Environment(\.scenePhase) private var phase
    @State private var showBootSplash = true
    @State private var bootAppScale: CGFloat = 1.08

    private var isBootReady: Bool {
        guard store.bootstrapped else { return false }
        guard let first = config.shown.first else { return true }
        if !store.xConnected && store.bskyHandle == nil { return true }
        let st = store.state(for: first)
        return st.loadedOnce && !st.loading
    }

    private var showUndoPill: Bool {
        guard !showBootSplash, !nav.hideBars, nav.tab == 0,
              let snap = store.undoRefresh, snap.feed.id == nav.feed else { return false }
        return true
    }

    private var undoBottomPadding: CGFloat {
        #if targetEnvironment(macCatalyst)
        return 20
        #else
        return nav.bottomInset == 0 ? 132 : 128
        #endif
    }

    var body: some View {
        content
            #if !targetEnvironment(macCatalyst)
            .scaleEffect(showBootSplash ? bootAppScale : 1.0)
            #endif
            .environmentObject(nav)
            .onChange(of: phase) { p in
                if p == .background {
                    LocalNotificationManager.shared.scheduleNextRefresh()
                    return
                }
                guard p == .active, let f = config.shown.first(where: { $0.id == nav.feed }) else { return }
                Task { await store.refreshIfStale(f) }
            }
            .onChange(of: nav.feed) { feedID in
                if let snap = store.undoRefresh, snap.feed.id != feedID {
                    store.dismissUndoRefresh()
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
            .sheet(isPresented: $nav.showCompose) { ComposeView() }
            .overlay { InAppPiPOverlay() }
            .overlay { MediaOverlayHost() }
            .overlay(alignment: .top) {
                if let t = store.toast {
                    Text(t)
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .glass(in: RoundedRectangle(cornerRadius: 14))
                        .padding(.top, 8).padding(.horizontal, 16)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottom) {
                if showUndoPill {
                    undoPillView
                        .padding(.bottom, undoBottomPadding)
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
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showUndoPill)
            .task(id: store.toast) {
                guard store.toast != nil else { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                store.toast = nil
            }
            .task(id: showUndoPill ? store.undoRefresh?.id : nil) {
                guard showUndoPill, let activeID = store.undoRefresh?.id else { return }
                try? await Task.sleep(nanoseconds: 6_500_000_000)
                guard !Task.isCancelled else { return }
                if store.undoRefresh?.id == activeID {
                    store.dismissUndoRefresh()
                }
            }
    }

    private var undoPillView: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                store.applyUndoRefresh()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.caption.weight(.bold))
                Text("Undo refresh")
                    .font(.footnote.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glass(in: Capsule(), interactive: true)
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .bottom).combined(with: .opacity))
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

    var body: some View {
        TabView(selection: $nav.tab) {
            HomeView(openSettings: { nav.tab = 3 })
                .tabItem { Label("Home", systemImage: "house.fill") }.tag(0)
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(1)
            NotificationsView()
                .tabItem { Label("Alerts", systemImage: "bell.fill") }.tag(2)
            MyProfileView()
                .tabItem { Label("Profile", systemImage: "person.crop.circle.fill") }.tag(3)
        }
        .tabViewBottomAccessory(isEnabled: nav.tab == 0 && !nav.hideBars) { FeedAccessory() }
    }
}

@available(iOS 26.1, *)
struct FeedAccessory: View {
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(config.shown) { f in
                            let on = nav.feed == f.id
                            Button {
                                if on {
                                    nav.triggerScrollToTop()
                                } else {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { nav.feed = f.id }
                                }
                            } label: {
                                Text(config.title(f))
                                    .font(.subheadline.weight(on ? .semibold : .regular))
                                    .foregroundStyle(on ? theme.accent : Color.primary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(on ? theme.accent.opacity(0.18) : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .id(f.id)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .onChange(of: nav.feed) { id in withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
            Button { nav.showCompose = true } label: {
                Image(systemName: "square.and.pencil")
                    .font(.headline).foregroundStyle(theme.accent)
                    .frame(width: 44, height: 36)
            }
            .buttonStyle(.plain)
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
        .onAppear(perform: ensureSelection)
        .onChange(of: config.shown) { _ in ensureSelection() }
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
}

struct FeedPage: View {
    let feed: FeedDef
    let isActive: Bool
    let openSettings: () -> Void
    let open: (PostRoute) -> Void
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav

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
                    let lastID = state.posts.last?.id
                    ForEach(state.posts) { p in
                        row(p, lastID: lastID)
                    }
                    if state.loading && !state.posts.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                    Color.clear.frame(height: nav.bottomInset) // room under the custom floating bars
                }
            }
            .onChange(of: nav.scrollToTop) { _ in
                if isActive && nav.tab == 0 {
                    withAnimation { proxy.scrollTo("feed-top", anchor: .top) }
                }
            }
        }
        .refreshable { await store.refresh(feed) }
        .task(id: state.posts.count) {
            // Warm the cache so images and avatars are already there when rows scroll in.
            let urls = state.posts.prefix(60).flatMap { p in
                [p.avatarURL].compactMap { $0 } + p.images + p.videos.compactMap(\.poster)
            }
            await ImageLoader.shared.prefetch(urls)
            if isActive {
                prefetchSubtitlesAhead(from: 0, in: state.posts)
            }
        }
        .task(id: isActive) {
            if isActive && !store.state(for: feed).loadedOnce { await store.refresh(feed) }
            if isActive {
                prefetchSubtitlesAhead(from: 0, in: store.state(for: feed).posts)
            }
        }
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

    private func row(_ p: Post, lastID: String?) -> some View {
        VStack(spacing: 0) {
            SwipeRow(liked: p.liked,
                     onLike: { Task { await store.toggleLike(p) } }) {
                PostRow(post: p,
                        onOpen: { open(PostRoute(postID: p.id, focusReply: false)) },
                        onReply: { open(PostRoute(postID: p.id, focusReply: true)) })
                    .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
            }
            Divider()
        }
        .onAppear {
            if isActive && VideoPrefs.shared.captionsEnabled && Translator.shared.hasGeminiKey {
                let posts = store.state(for: feed).posts
                if let idx = posts.firstIndex(where: { $0.id == p.id }) {
                    prefetchSubtitlesAhead(from: idx, in: posts)
                }
            }
            if p.id == lastID { Task { await store.loadMore(feed) } }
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
