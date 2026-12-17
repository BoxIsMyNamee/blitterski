import SwiftUI

struct SearchView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var theme: Theme
    @State private var query = ""
    @State private var path = NavigationPath()

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Clean handle candidate when the user types something like `@underscoresplus` or `underscoresplus`.
    private var handleCandidate: String? {
        let q = trimmedQuery
        guard !q.isEmpty, !q.contains(" ") else { return nil }
        let stripped = q.hasPrefix("@") ? String(q.dropFirst()) : q
        guard !stripped.isEmpty, stripped.count <= 60 else { return nil }
        return stripped
    }

    private var searchPrompt: String {
        if store.xConnected && store.bskyHandle != nil { return "Search Twitter & Bluesky" }
        if store.xConnected { return "Search Twitter" }
        if store.bskyHandle != nil { return "Search Bluesky" }
        return "Search posts & people"
    }

    var body: some View {
        let posts = store.states["search"]?.posts ?? []
        let hasActiveQuery = !store.searchQuery.isEmpty && (store.searching || store.searchLoadedOnce || !posts.isEmpty || !store.searchUsers.isEmpty || store.searchError != nil)
        let isTypingNewQuery = !trimmedQuery.isEmpty && (!hasActiveQuery || store.searchQuery.caseInsensitiveCompare(trimmedQuery) != .orderedSame)

        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 0).id("search-top")

                        if isTypingNewQuery {
                            suggestionsSection
                        } else if hasActiveQuery {
                            controlsBar
                            Divider()
                            resultsSection(posts: posts)
                        } else {
                            idleSection
                        }

                        Color.clear.frame(height: nav.bottomInset)
                    }
                }
                .onChange(of: nav.scrollToTop) { _ in
                    guard nav.tab == 1 else { return }
                    if !path.isEmpty {
                        path = NavigationPath()
                    } else {
                        withAnimation { proxy.scrollTo("search-top", anchor: .top) }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: searchPrompt)
            .onSubmit(of: .search) {
                store.search(query)
            }
            .onChange(of: query) { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    store.clearSearchResults()
                    store.searchQuery = ""
                } else if trimmed.caseInsensitiveCompare(store.searchQuery) != .orderedSame {
                    store.suggest(trimmed)
                }
            }
            .navigationDestination(for: PostRoute.self) {
                PostDetailView(route: $0).toolbar(.hidden, for: .tabBar)
            }
            .navigationDestination(for: UserProfile.self) {
                ProfileView(initialProfile: $0).toolbar(.hidden, for: .tabBar)
            }
        }
        .environment(\.openPost, { path.append($0) })
        .environment(\.openProfile, { path.append($0) })
        .environment(\.mediaActive, nav.tab == 1 && !nav.hideBars)
        .task(id: posts.count + store.searchUsers.count + store.searchSuggestions.count) {
            let urls = (store.searchUsers + store.searchSuggestions).prefix(30).compactMap(\.avatarURL)
                + posts.prefix(40).flatMap { p in
                    [p.avatarURL].compactMap { $0 } + p.images + p.videos.compactMap(\.poster)
                }
            await ImageLoader.shared.prefetch(urls)
        }
        .onChange(of: path.count) { count in if nav.tab == 1 { nav.hideBars = count > 0 } }
        .onChange(of: nav.tab) { t in if t == 1 { nav.hideBars = !path.isEmpty } }
        #if targetEnvironment(macCatalyst)
        .onReceive(NotificationCenter.default.publisher(for: .macNavigateBack)) { _ in
            if nav.tab == 1 && !path.isEmpty { path.removeLast() }
        }
        #endif
    }

    // MARK: Live typing suggestions

    @ViewBuilder
    private var suggestionsSection: some View {
        Button {
            store.search(trimmedQuery)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.medium))
                    .foregroundStyle(theme.accent)
                    .frame(width: 36, height: 36)
                    .background(theme.accent.opacity(0.14), in: Circle())
                Text("Search for \"\(trimmedQuery)\"")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        Divider()

        if !store.searchSuggestions.isEmpty {
            ForEach(store.searchSuggestions) { u in
                userRow(u)
                Divider()
            }
        }

        if let handle = handleCandidate {
            quickHandleJump(handle)
        }
    }

    // MARK: Controls (Top / Latest / People + Network scope)

    private var controlsBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                ForEach(SearchTab.allCases) { tab in
                    let selected = store.searchTab == tab
                    Button {
                        guard store.searchTab != tab else { return }
                        store.search(store.searchQuery, tab: tab)
                    } label: {
                        VStack(spacing: 6) {
                            Text(tab.rawValue)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.accent : .secondary)
                            Rectangle()
                                .fill(selected ? theme.accent : Color.clear)
                                .frame(height: 2)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)

            if store.xConnected && store.bskyHandle != nil {
                HStack(spacing: 8) {
                    ForEach(SearchScope.allCases) { scope in
                        let on = store.searchScope == scope
                        Button {
                            guard store.searchScope != scope else { return }
                            store.search(store.searchQuery, scope: scope)
                        } label: {
                            Text(scope.rawValue)
                                .font(.caption.weight(on ? .semibold : .regular))
                                .foregroundStyle(on ? theme.accent : .secondary)
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(on ? theme.accent.opacity(0.18) : Color.gray.opacity(0.15), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    if store.searching {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            } else if store.searching {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
                .padding(.bottom, 6)
            }
        }
    }

    // MARK: Quick @handle jump

    private func quickHandleJump(_ handle: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.xConnected && !handle.contains(".") {
                Button {
                    let p = UserProfile(id: "x:\(handle.lowercased())", network: .x, handle: handle, name: "@\(handle)", avatarURL: nil)
                    path.append(p)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(theme.accent)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Go to @\(handle)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Open Twitter profile")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        NetworkBadge(network: .x)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if store.bskyHandle != nil {
                let bskyHandle = handle.contains(".") ? handle : "\(handle).bsky.social"
                Button {
                    let p = UserProfile(id: "bsky:\(bskyHandle.lowercased())", network: .bluesky, handle: bskyHandle, name: "@\(bskyHandle)", avatarURL: nil)
                    path.append(p)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(theme.accent)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Go to @\(bskyHandle)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Open Bluesky profile")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        NetworkBadge(network: .bluesky)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Results

    @ViewBuilder
    private func resultsSection(posts: [Post]) -> some View {
        if let e = store.searchError {
            VStack(spacing: 8) {
                Text(e)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                Button("Try again") { store.search(store.searchQuery) }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .padding(20)
        }

        if store.searching && posts.isEmpty && store.searchUsers.isEmpty {
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .padding(.vertical, 36)
        }

        switch store.searchTab {
        case .people:
            if store.searchUsers.isEmpty && !store.searching && store.searchError == nil && store.searchLoadedOnce {
                emptyMessage("No matching accounts for \"\(store.searchQuery)\".")
            }
            ForEach(store.searchUsers) { u in
                userRow(u)
                Divider()
            }

        case .top:
            if !store.searchUsers.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("People")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                        Button("See all") {
                            store.search(store.searchQuery, tab: .people)
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.accent)
                    }
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)

                    ForEach(Array(store.searchUsers.prefix(3))) { u in
                        userRow(u)
                        Divider()
                    }
                }
            }
            if posts.isEmpty && store.searchUsers.isEmpty && !store.searching && store.searchError == nil && store.searchLoadedOnce {
                emptyMessage("No results for \"\(store.searchQuery)\".")
            }
            ForEach(posts) { p in
                postRow(p)
            }

        case .latest:
            if posts.isEmpty && !store.searching && store.searchError == nil && store.searchLoadedOnce {
                emptyMessage("No recent posts for \"\(store.searchQuery)\".")
            }
            ForEach(posts) { p in
                postRow(p)
            }
        }
    }

    private func postRow(_ p: Post) -> some View {
        VStack(spacing: 0) {
            SwipeRow(liked: p.liked,
                     onLike: { Task { await store.toggleLike(p) } }) {
                PostRow(post: p,
                        onOpen: { path.append(PostRoute(postID: p.id, focusReply: false)) },
                        onReply: { path.append(PostRoute(postID: p.id, focusReply: true)) })
                    .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
            }
            Divider()
        }
    }

    private func userRow(_ u: UserProfile) -> some View {
        Button { path.append(u) } label: {
            HStack(alignment: .top, spacing: 10) {
                Avatar(url: u.avatarURL, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(u.name)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if u.verified {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.caption)
                                .foregroundStyle(theme.accent)
                        }
                        Spacer(minLength: 4)
                        NetworkBadge(network: u.network)
                    }
                    Text("@\(u.handle)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !u.bio.isEmpty {
                        Text(u.bio)
                            .font(.footnote)
                            .foregroundStyle(.primary.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Idle / Recent searches

    @ViewBuilder
    private var idleSection: some View {
        if !store.recentSearches.isEmpty {
            HStack {
                Text("Recent")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Button("Clear") { store.clearRecentSearches() }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 6)

            ForEach(store.recentSearches, id: \.self) { term in
                HStack(spacing: 10) {
                    Button {
                        query = term
                        store.search(term)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            Text(term)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.removeRecentSearch(term)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary.opacity(0.6))
                Text("Search posts, topics, or @handles")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 70)
        }
    }

    private func emptyMessage(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 40)
    }
}

struct NotificationsView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var nav: Nav
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let e = store.notifError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(e).font(.footnote).foregroundStyle(.red)
                        Button("Try again") { Task { await store.loadNotifications() } }
                            .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                }
                if store.notifs.isEmpty && store.notifLoading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowSeparator(.hidden)
                        .padding()
                }
                if store.notifs.isEmpty && !store.notifLoading && store.notifError == nil {
                    Text("No notifications yet.").foregroundStyle(.secondary)
                }
                ForEach(store.notifs) { n in
                    Button {
                        if let id = n.postID, store.post(id: id) != nil {
                            path.append(PostRoute(postID: id, focusReply: false))
                        } else if !n.handle.isEmpty {
                            path.append(UserProfile(
                                id: "bsky:\(n.handle.lowercased())",
                                network: .bluesky,
                                handle: n.handle,
                                name: n.name,
                                avatarURL: n.avatar
                            ))
                        }
                    } label: { row(n) }
                    .buttonStyle(.plain)
                }
                Color.clear.frame(height: nav.bottomInset).listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollIndicators(.hidden)
            .refreshable { await store.loadNotifications() }
            .task(id: store.bskyHandle) { await store.loadNotifications() }
            .task(id: store.notifs.count) {
                let urls = store.notifs.prefix(40).compactMap(\.avatar)
                await ImageLoader.shared.prefetch(urls)
            }
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        MessagesView().toolbar(.hidden, for: .tabBar)
                    } label: {
                        Image(systemName: "bubble.left.and.bubble.right")
                    }
                    .accessibilityLabel("Messages")
                }
            }
            .navigationDestination(for: PostRoute.self) { PostDetailView(route: $0).toolbar(.hidden, for: .tabBar) }
            .navigationDestination(for: UserProfile.self) { ProfileView(initialProfile: $0).toolbar(.hidden, for: .tabBar) }
        }
        .environment(\.openPost, { path.append($0) })
        .environment(\.openProfile, { path.append($0) })
        .onChange(of: path.count) { count in if nav.tab == 2 { nav.hideBars = count > 0 } }
        .onChange(of: nav.tab) { t in if t == 2 { nav.hideBars = !path.isEmpty } }
        .onChange(of: nav.scrollToTop) { _ in
            if nav.tab == 2 && !path.isEmpty { path = NavigationPath() }
        }
        #if targetEnvironment(macCatalyst)
        .onReceive(NotificationCenter.default.publisher(for: .macNavigateBack)) { _ in
            if nav.tab == 2 && !path.isEmpty { path.removeLast() }
        }
        #endif
    }

    private func row(_ n: NotifItem) -> some View {
        let (icon, color, verb): (String, Color, String) = {
            switch n.reason {
            case "like": return ("heart.fill", .pink, "liked your post")
            case "repost": return ("arrow.2.squarepath", .green, "reposted your post")
            case "follow": return ("person.fill.badge.plus", .blue, "followed you")
            case "reply": return ("bubble.left.fill", .blue, "replied to you")
            case "mention": return ("at", .orange, "mentioned you")
            case "quote": return ("quote.opening", .purple, "quoted your post")
            default: return ("bell.fill", .gray, n.reason)
            }
        }()
        return HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 24)
            Avatar(url: n.avatar, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(n.name) \(verb)").font(.subheadline).lineLimit(2)
                if let id = n.postID, let p = store.post(id: id), !p.text.isEmpty {
                    Text(p.text).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            Text(shortAge(n.date)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
