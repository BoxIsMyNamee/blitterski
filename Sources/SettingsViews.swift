import SwiftUI

struct SettingsView: View {
    var embedded = false
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @State private var showXLogin = false
    @State private var showBskyLogin = false
    @State private var path = NavigationPath()

    var body: some View {
        if embedded {
            settingsList
                .sheet(isPresented: $showXLogin) { XLoginSheet() }
                .sheet(isPresented: $showBskyLogin) { BskyLoginSheet() }
        } else {
            NavigationStack(path: $path) {
                settingsList
                    .navigationDestination(for: PostRoute.self) { PostDetailView(route: $0).toolbar(.hidden, for: .tabBar) }
                    .navigationDestination(for: UserProfile.self) { ProfileView(initialProfile: $0).toolbar(.hidden, for: .tabBar) }
                    .sheet(isPresented: $showXLogin) { XLoginSheet() }
                    .sheet(isPresented: $showBskyLogin) { BskyLoginSheet() }
            }
            .environment(\.openPost, { path.append($0) })
            .environment(\.openProfile, { path.append($0) })
            #if targetEnvironment(macCatalyst)
            .onReceive(NotificationCenter.default.publisher(for: .macNavigateBack)) { _ in
                if nav.tab == 4 && !path.isEmpty { path.removeLast() }
            }
            #endif
        }
    }

    private var settingsList: some View {
        List {
            Section("Accounts") {
                HStack {
                    HStack(spacing: 10) {
                        NetworkBadge(network: .x)
                            .frame(width: 22, alignment: .center)
                        Text(store.xConnected ? "Twitter: connected" : "Twitter")
                    }
                    Spacer()
                    if store.xConnected {
                        Button("Disconnect", role: .destructive) { Task { await store.disconnectX() } }
                            .buttonStyle(.borderless)
                    } else {
                        Button("Connect") { showXLogin = true }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    HStack(spacing: 10) {
                        NetworkBadge(network: .bluesky)
                            .frame(width: 22, alignment: .center)
                        Text(store.bskyHandle.map { "Bluesky: @\($0)" } ?? "Bluesky")
                    }
                    Spacer()
                    if store.bskyHandle != nil {
                        Button("Sign out", role: .destructive) { Task { await store.logoutBluesky() } }
                            .buttonStyle(.borderless)
                    } else {
                        Button("Sign in") { showBskyLogin = true }.buttonStyle(.borderless)
                    }
                }
            }
            Section("Feeds") {
                NavigationLink {
                    FeedSettingsView()
                } label: {
                    Label("Choose feeds", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                NavigationLink {
                    BookmarksView()
                } label: {
                    HStack {
                        Label("Bookmarks", systemImage: "bookmark")
                        Spacer()
                        if !store.bookmarks.isEmpty {
                            Text("\(store.bookmarks.count)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section("Appearance") {
                NavigationLink {
                    AccentPickerView()
                } label: {
                    HStack {
                        Text("Accent color")
                        Spacer()
                        Circle().fill(theme.accent).frame(width: 22, height: 22)
                    }
                }
            }
            Section("Translation") {
                NavigationLink {
                    TranslationSettingsView()
                } label: {
                    HStack {
                        Label("Translate posts", systemImage: "translate")
                        Spacer()
                        Text(Translator.shared.hasGeminiKey ? "Gemini" : "Apple")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            #if targetEnvironment(macCatalyst)
            MacUpdatesSection()
            #endif
            Section("About") {
                Text("Personal client. Not affiliated with or endorsed by Twitter/X or Bluesky.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
    }
}

struct BookmarksView: View {
    @EnvironmentObject var store: FeedStore
    @Environment(\.openPost) private var openPost
    @State private var isVisible = true

    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 0) {
                if store.bookmarks.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bookmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("No bookmarks yet")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 70)
                }
                ForEach(store.bookmarks) { p in
                    SwipeRow(liked: p.liked,
                             onLike: { Task { await store.toggleLike(p) } }) {
                        PostRow(post: p,
                                onOpen: { openPost(PostRoute(postID: p.id, focusReply: false)) },
                                onReply: { openPost(PostRoute(postID: p.id, focusReply: true)) })
                            .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
                    }
                    Divider()
                }
            }
        }
        .environment(\.mediaActive, isVisible)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .navigationTitle("Bookmarks")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TranslationSettingsView: View {
    @ObservedObject private var translator = Translator.shared
    @State private var draft = ""
    @State private var savedNote = false

    var body: some View {
        Form {
            Section {
                SecureField("Gemini AI Studio API key", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                HStack {
                    Button("Save key") {
                        translator.apiKey = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        savedNote = true
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                    if translator.hasGeminiKey {
                        Button("Clear key", role: .destructive) {
                            draft = ""
                            translator.apiKey = ""
                            savedNote = false
                        }
                    }
                }
                if savedNote {
                    Text("Saved! Uses Gemini 3.5 Flash-Lite for inline post translation and video subtitles.")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            } header: {
                Text("Gemini API Key (Optional)")
            } footer: {
                Text("Without a key, Blitterski uses Apple's built-in on-device Translate for posts. With your Gemini AI Studio key, posts translate inline and muted videos can generate live synced subtitles (CC). Stored only on this device.")
            }
        }
        .navigationTitle("Translation")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = translator.apiKey }
    }
}

struct XLoginSheet: View {
    @EnvironmentObject var store: FeedStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            XLoginView { creds in
                store.connectX(creds)
                dismiss()
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("Sign in to Twitter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

struct BskyLoginSheet: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var config: FeedConfig
    @Environment(\.dismiss) private var dismiss
    @State private var handle = ""
    @State private var password = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Handle (you.bsky.social)", text: $handle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("App password", text: $password)
                } footer: {
                    Text("Use an app password, not your main password. Create one in the Bluesky app: Settings > Privacy and security > App passwords.")
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                Button(busy ? "Signing in..." : "Sign in") {
                    Task {
                        busy = true
                        error = nil
                        do {
                            try await store.loginBluesky(handle: handle, password: password, config: config)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                        busy = false
                    }
                }
                .disabled(busy || handle.isEmpty || password.isEmpty)
            }
            .navigationTitle("Sign in to Bluesky")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

struct FeedSettingsView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var config: FeedConfig
    @State private var renaming: FeedDef?
    @State private var draft = ""
    @State private var loadingFeeds = false
    @State private var syncNote: String?
    @State private var showFindFeed = false

    var body: some View {
        List {
            Section {
                ForEach(config.shown) { f in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(config.title(f))
                            if let handle = f.creatorHandle {
                                Text("@\(handle)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            draft = config.names[f.id] ?? config.title(f)
                            renaming = f
                        } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                    }
                }
                    .onMove { config.shown.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { config.shown.remove(atOffsets: $0) }
            } header: {
                Text("Shown (drag to reorder, swipe to remove)")
            }

            Section {
                if config.available.isEmpty {
                    Text("Nothing else available").foregroundStyle(.secondary)
                }
                ForEach(config.available) { f in
                    Button {
                        config.shown.append(f)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus.circle")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.title)
                                if let handle = f.creatorHandle {
                                    Text("@\(handle)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("Available")
            }

            Section {
                ForEach(config.combinedCandidates) { f in
                    let display = config.title(f)
                    let renamed = display != f.title
                    let subtitleParts = [renamed ? f.title : nil, f.creatorHandle.map { "@\($0)" }].compactMap { $0 }
                    Toggle(isOn: Binding(
                        get: { config.combined.contains(f.id) },
                        set: { on in
                            if on { config.combined.insert(f.id) } else { config.combined.remove(f.id) }
                            Task { await store.refresh(.combined) }
                        })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(display)
                            if !subtitleParts.isEmpty {
                                Text(subtitleParts.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("Combined feed includes")
            } footer: {
                Text("Twitter sources and Bluesky sources are mixed evenly. Pull to refresh the Combined tab after changing this.")
            }

            Section {
                Button {
                    Task { await syncSavedFeeds(showFeedback: true) }
                } label: {
                    HStack {
                        Text("Load my Bluesky feeds")
                        Spacer()
                        if loadingFeeds { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(store.bskyHandle == nil || loadingFeeds)

                Button {
                    showFindFeed = true
                } label: {
                    Label("Find or add a Bluesky feed…", systemImage: "magnifyingglass")
                }
                .disabled(store.bskyHandle == nil)
            } footer: {
                if let syncNote {
                    Text(syncNote)
                } else {
                    Text("Syncs all your pinned and saved Bluesky feeds, or search by name / paste a bsky.app feed link to add any feed.")
                }
            }
        }
        .task {
            if store.bskyHandle != nil {
                await syncSavedFeeds(showFeedback: false)
            }
        }
        .sheet(isPresented: $showFindFeed) {
            FindBlueskyFeedView()
        }
        .alert("Rename feed", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $draft)
            Button("Save") {
                if let f = renaming {
                    let t = draft.trimmingCharacters(in: .whitespaces)
                    config.names[f.id] = t.isEmpty ? nil : t
                }
                renaming = nil
            }
            Button("Reset to default") {
                if let f = renaming { config.names[f.id] = nil }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: { Text("Only changes the name inside this app.") }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Choose feeds")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func syncSavedFeeds(showFeedback: Bool) async {
        guard !loadingFeeds else { return }
        loadingFeeds = true
        let result = await store.fetchSavedFeeds(config)
        loadingFeeds = false
        switch result {
        case .success(let count):
            if showFeedback {
                syncNote = count == 0
                    ? "No saved Bluesky custom feeds found on your account."
                    : "Loaded \(count) Bluesky feed\(count == 1 ? "" : "s")."
            }
        case .failure(let err):
            if showFeedback {
                syncNote = "Couldn't load Bluesky feeds: \(err.localizedDescription)"
            }
        }
    }
}

private struct FindBlueskyFeedView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var config: FeedConfig
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var results: [FeedDef] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Search feeds (e.g. For You) or paste link", text: $query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { Task { await runSearch() } }
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Button {
                        Task { await runSearch() }
                    } label: {
                        HStack {
                            Text("Search")
                            Spacer()
                            if loading { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(loading)
                } footer: {
                    Text("Search by name (like \"For You\") or paste a Bluesky feed URL (bsky.app/profile/…/feed/…).")
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                }

                Section {
                    if results.isEmpty && !loading {
                        Text("No feeds found").foregroundStyle(.secondary)
                    }
                    ForEach(results) { feed in
                        let inCombined = config.combined.contains(feed.id)
                        let alreadyAdded = config.extra.contains { $0.id == feed.id }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(feed.title.replacingOccurrences(of: "Bluesky: ", with: ""))
                                    .font(.body.weight(.medium))
                                if let handle = feed.creatorHandle {
                                    Text("by @\(handle)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if inCombined {
                                Button {
                                    config.combined.remove(feed.id)
                                    Task { await store.refresh(.combined) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "checkmark.circle.fill")
                                        Text("In Combined")
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button(alreadyAdded ? "Add to Combined" : "Add") {
                                    config.mergeExtra([feed])
                                    config.combined.insert(feed.id)
                                    Task { await store.refresh(.combined) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                    }
                } header: {
                    Text(query.trimmingCharacters(in: .whitespaces).isEmpty ? "Popular feeds" : "Results")
                }
            }
            .navigationTitle("Find Bluesky Feed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                if results.isEmpty { await runSearch() }
            }
        }
    }

    private func runSearch() async {
        loading = true
        error = nil
        do {
            results = try await store.bsky.searchFeedGenerators(query: query)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct AccentPickerView: View {
    @EnvironmentObject var theme: Theme
    private let columns = [GridItem(.adaptive(minimum: 56), spacing: 16)]

    var body: some View {
        Form {
            Section {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(Theme.palette, id: \.hex) { item in
                        Button {
                            theme.hex = item.hex
                        } label: {
                            ZStack {
                                Circle().fill(Color(hex: item.hex)).frame(width: 44, height: 44)
                                if theme.hex.uppercased() == item.hex {
                                    Image(systemName: "checkmark").font(.headline).foregroundStyle(.white)
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(item.name)
                    }
                }
                .padding(.vertical, 8)
            }
            Section {
                ColorPicker("Custom color", selection: Binding(
                    get: { theme.accent },
                    set: { theme.hex = $0.hexString }
                ), supportsOpacity: false)
            }
        }
        .navigationTitle("Accent color")
        .navigationBarTitleDisplayMode(.inline)
    }
}
