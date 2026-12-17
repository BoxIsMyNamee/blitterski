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

private enum NotifFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case mentions = "Mentions"
    var id: String { rawValue }
}

private struct NotifGroup: Identifiable {
    let id: String
    let reason: String
    let postID: String?
    let items: [NotifItem]

    var lead: NotifItem { items[0] }
    var date: Date { lead.date }
    var hasUnread: Bool { items.contains { !$0.isRead } }

    var uniqueActors: [NotifItem] {
        var seen = Set<String>()
        var out: [NotifItem] = []
        for item in items {
            let key = (item.did ?? item.handle).lowercased()
            if seen.insert(key).inserted { out.append(item) }
        }
        return out
    }
}

struct NotificationsView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var theme: Theme
    @State private var path = NavigationPath()
    @State private var filter: NotifFilter = .all

    private var filteredGroups: [NotifGroup] {
        let base: [NotifItem]
        switch filter {
        case .all:
            base = store.notifs
        case .mentions:
            base = store.notifs.filter { ["reply", "mention", "quote"].contains($0.reason) }
        }
        return Self.group(base)
    }

    private static func group(_ items: [NotifItem]) -> [NotifGroup] {
        let groupable: Set<String> = ["like", "like-via-repost", "repost", "repost-via-repost", "follow"]
        var groups: [NotifGroup] = []
        for item in items {
            if groupable.contains(item.reason),
               let last = groups.last,
               last.reason == item.reason,
               last.postID == item.postID {
                let merged = last.items + [item]
                groups[groups.count - 1] = NotifGroup(id: last.id, reason: last.reason, postID: last.postID, items: merged)
            } else {
                groups.append(NotifGroup(id: item.id, reason: item.reason, postID: item.postID, items: [item]))
            }
        }
        return groups
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Color.clear.frame(height: 1).id("notif-top")

                        Picker("Filter", selection: $filter) {
                            ForEach(NotifFilter.allCases) { f in
                                Text(f.rawValue).tag(f)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                        Divider()

                        if let e = store.notifError {
                            VStack(spacing: 10) {
                                Text(e)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                                    .multilineTextAlignment(.center)
                                Button("Try again") { Task { await store.loadNotifications(markSeen: true) } }
                                    .buttonStyle(.bordered)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                            .padding(.horizontal, 20)
                        }

                        if store.notifs.isEmpty && store.notifLoading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        } else if filteredGroups.isEmpty && !store.notifLoading && store.notifError == nil {
                            VStack(spacing: 8) {
                                Image(systemName: filter == .mentions ? "at" : "bell.slash")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                Text(filter == .mentions ? "No mentions or replies yet." : "No notifications yet.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 56)
                        }

                        ForEach(filteredGroups) { group in
                            NotifGroupRow(
                                group: group,
                                post: group.postID.flatMap { store.post(id: $0) },
                                accent: theme.color,
                                onOpenPost: { id in
                                    path.append(PostRoute(postID: id, focusReply: false))
                                },
                                onOpenProfile: { actor in
                                    openProfile(for: actor)
                                }
                            )
                            Divider().padding(.leading, 62)
                        }

                        Color.clear.frame(height: nav.bottomInset + 16)
                    }
                }
                .scrollIndicators(.hidden)
                .refreshable { await store.loadNotifications(markSeen: true) }
                .onChange(of: nav.scrollToTop) { _ in
                    guard nav.tab == 2 else { return }
                    if !path.isEmpty {
                        path = NavigationPath()
                    } else {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("notif-top", anchor: .top)
                        }
                    }
                }
            }
            .onAppear {
                if nav.tab == 2 {
                    Task { await store.loadNotifications(markSeen: true) }
                }
            }
            .task(id: store.bskyHandle) {
                if nav.tab == 2 {
                    await store.loadNotifications(markSeen: true)
                }
            }
            .task(id: store.notifs.count) {
                let avatars = store.notifs.prefix(40).compactMap(\.avatar)
                let thumbs = store.notifs.prefix(30).compactMap { n -> URL? in
                    guard let id = n.postID, let p = store.post(id: id) else { return nil }
                    return p.images.first ?? p.videos.first?.poster
                }
                await ImageLoader.shared.prefetch(avatars + thumbs)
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
        .onChange(of: nav.tab) { t in
            if t == 2 {
                nav.hideBars = !path.isEmpty
                Task { await store.loadNotifications(markSeen: true) }
            }
        }
        #if targetEnvironment(macCatalyst)
        .onReceive(NotificationCenter.default.publisher(for: .macNavigateBack)) { _ in
            if nav.tab == 2 && !path.isEmpty { path.removeLast() }
        }
        #endif
    }

    private func openProfile(for actor: NotifItem) {
        let key = (actor.did ?? actor.handle).lowercased()
        guard !key.isEmpty else { return }
        path.append(UserProfile(
            id: "bsky:\(key)",
            network: .bluesky,
            handle: actor.handle,
            name: actor.name,
            avatarURL: actor.avatar,
            did: actor.did
        ))
    }
}

private struct NotifGroupRow: View {
    let group: NotifGroup
    let post: Post?
    let accent: Color
    let onOpenPost: (String) -> Void
    let onOpenProfile: (NotifItem) -> Void

    private var meta: (icon: String, color: Color, verb: String, isPostBody: Bool) {
        switch group.reason {
        case "subscribed-post":
            return ("bell.badge.fill", accent, "posted", true)
        case "like":
            return ("heart.fill", .pink, "liked your post", false)
        case "like-via-repost":
            return ("heart.fill", .pink, "liked your repost", false)
        case "repost":
            return ("arrow.2.squarepath", .green, "reposted your post", false)
        case "repost-via-repost":
            return ("arrow.2.squarepath", .green, "reposted your repost", false)
        case "follow":
            return ("person.fill.badge.plus", accent, "followed you", false)
        case "reply":
            return ("bubble.left.fill", .blue, "replied to you", true)
        case "mention":
            return ("at", .orange, "mentioned you", true)
        case "quote":
            return ("quote.opening", .purple, "quoted your post", true)
        case "starterpack-joined":
            return ("sparkles", .teal, "joined via your starter pack", false)
        case "verified":
            return ("checkmark.seal.fill", .blue, "verified you", false)
        case "unverified":
            return ("checkmark.seal", .secondary, "removed verification", false)
        default:
            let clean = group.reason.replacingOccurrences(of: "-", with: " ")
            return ("bell.fill", .secondary, clean, false)
        }
    }

    private var previewText: String {
        let raw = post?.text ?? group.lead.snippet ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var mediaThumbnails: [(url: URL, isVideo: Bool, isGif: Bool)] {
        guard let post else { return [] }
        var out: [(URL, Bool, Bool)] = post.images.prefix(4).map { ($0, false, false) }
        if out.isEmpty, let v = post.videos.first, let poster = v.poster {
            out.append((poster, true, v.gif))
        }
        return out
    }

    private func handleRowTap() {
        if let id = group.postID, post != nil {
            onOpenPost(id)
        } else {
            onOpenProfile(group.lead)
        }
    }

    var body: some View {
        let actors = group.uniqueActors
        let m = meta
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: m.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(m.color)
                .frame(width: 28, height: 28)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                if actors.count > 1 {
                    HStack(alignment: .center, spacing: 6) {
                        HStack(spacing: 4) {
                            ForEach(actors.prefix(5)) { actor in
                                Button { onOpenProfile(actor) } label: {
                                    Avatar(url: actor.avatar, size: 30)
                                }
                                .buttonStyle(.plain)
                            }
                            if actors.count > 5 {
                                Text("+\(actors.count - 5)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                        Spacer(minLength: 4)
                        trailingMeta
                    }
                    summaryText(actors: actors, verb: m.verb)
                } else {
                    HStack(alignment: .top, spacing: 10) {
                        Button { onOpenProfile(group.lead) } label: {
                            Avatar(url: group.lead.avatar, size: 36)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                summaryText(actors: actors, verb: m.verb)
                                Spacer(minLength: 4)
                                trailingMeta
                            }
                            if !group.lead.handle.isEmpty,
                               group.lead.handle.lowercased() != "handle.invalid",
                               group.lead.name.lowercased() != group.lead.handle.lowercased() {
                                Text("@\(group.lead.handle)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                if m.isPostBody {
                    if !previewText.isEmpty {
                        Text(previewText)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !mediaThumbnails.isEmpty {
                        mediaStrip
                    }
                    if let q = post?.quote {
                        HStack(spacing: 6) {
                            Image(systemName: "quote.opening")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("\(q.authorName): \(q.text.isEmpty ? "Media" : q.text)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                } else if !previewText.isEmpty || !mediaThumbnails.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        if !previewText.isEmpty {
                            Text(previewText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text("Media post")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let first = mediaThumbnails.first {
                            CachedImage(url: first.url, fill: true)
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(group.hasUnread ? accent.opacity(0.07) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { handleRowTap() }
    }

    private var trailingMeta: some View {
        HStack(spacing: 5) {
            Text(shortAge(group.date))
                .font(.caption)
                .foregroundStyle(.secondary)
            if group.hasUnread {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
            }
        }
    }

    @ViewBuilder
    private func summaryText(actors: [NotifItem], verb: String) -> some View {
        let namesText: Text = {
            if actors.count == 1 {
                return Text(actors[0].name).fontWeight(.semibold)
            } else if actors.count == 2 {
                return Text(actors[0].name).fontWeight(.semibold)
                    + Text(" and ").foregroundColor(.secondary)
                    + Text(actors[1].name).fontWeight(.semibold)
            } else {
                let others = actors.count - 1
                return Text(actors[0].name).fontWeight(.semibold)
                    + Text(" and \(others) others").fontWeight(.semibold)
            }
        }()
        (namesText + Text(" \(verb)").foregroundColor(.secondary))
            .font(.subheadline)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var mediaStrip: some View {
        HStack(spacing: 6) {
            ForEach(Array(mediaThumbnails.enumerated()), id: \.offset) { _, item in
                ZStack {
                    CachedImage(url: item.url, fill: true)
                    if item.isGif {
                        Text("GIF")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.65), in: Capsule())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .padding(5)
                    } else if item.isVideo {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.black.opacity(0.6), in: Circle())
                    }
                }
                .frame(maxWidth: mediaThumbnails.count == 1 ? 180 : .infinity)
                .frame(height: mediaThumbnails.count == 1 ? 108 : 76)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}
