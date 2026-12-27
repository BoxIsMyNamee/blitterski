import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    var embedded = false
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @ObservedObject private var localNotifs = LocalNotificationManager.shared
    @ObservedObject private var prefs = AppPrefs.shared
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
                if store.xConnected {
                    Button {
                        UIPasteboard.general.string = XWebSource.lastDebugSummary
                        store.toast = "Copied Twitter debug info"
                    } label: {
                        Label("Copy Twitter debug info", systemImage: "doc.on.clipboard")
                            .font(.footnote)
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
                    MessagesView()
                } label: {
                    Label("Bluesky Messages", systemImage: "bubble.left.and.bubble.right")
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
                bookmarksSyncRow
                NavigationLink {
                    LikeThresholdSettingsView()
                } label: {
                    HStack {
                        Label("Combined like threshold", systemImage: "heart")
                        Spacer()
                        Text(prefs.combinedMinLikes > 0 ? "\(prefs.combinedMinLikes)+" : "Off")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    MutedWordsView()
                } label: {
                    HStack {
                        Label("Muted words", systemImage: "eye.slash")
                        Spacer()
                        if !prefs.mutedWords.isEmpty {
                            Text("\(prefs.mutedWords.count)")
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
                NavigationLink {
                    DisplaySettingsView()
                } label: {
                    Label("Text size, density & browser", systemImage: "textformat.size")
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
            Section("Notifications") {
                NavigationLink {
                    LocalNotificationsSettingsView()
                } label: {
                    HStack {
                        Label("Background alerts", systemImage: "bell.badge")
                        Spacer()
                        Text(localNotifs.enabled ? "On" : "Off")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section("Browser & Links") {
                NavigationLink {
                    OpenInBlitterskiSettingsView()
                } label: {
                    Label("Open links in Blitterski", systemImage: "arrow.up.forward.app")
                }
            }
            Section("Backup & Restore") {
                NavigationLink {
                    BackupRestoreView()
                } label: {
                    Label("Export & restore data", systemImage: "externaldrive.badge.icloud")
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

    private var bookmarksSyncRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Label("Bookmarks sync", systemImage: "arrow.triangle.2.circlepath")
                if store.bskyHandle == nil {
                    Text("Sign in to Bluesky to sync across devices")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let err = store.bookmarksSyncError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let last = store.bookmarksLastSynced {
                    Text("Synced via Bluesky · \(last.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Syncs automatically via your Bluesky account")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if store.bookmarksSyncing {
                ProgressView().controlSize(.small)
            } else {
                Button("Sync now") {
                    Task { await store.syncBookmarksNow() }
                }
                .buttonStyle(.borderless)
                .font(.footnote.weight(.medium))
                .disabled(store.bskyHandle == nil)
            }
        }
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

struct LocalNotificationsSettingsView: View {
    @EnvironmentObject var store: FeedStore
    @ObservedObject private var mgr = LocalNotificationManager.shared
    @State private var checking = false
    @State private var statusNote: String?

    var body: some View {
        Form {
            Section {
                Toggle("Background Bluesky alerts", isOn: Binding(
                    get: { mgr.enabled },
                    set: { val in
                        Task { await mgr.setEnabled(val, bsky: store.bsky) }
                    }
                ))
                .disabled(store.bskyHandle == nil && !mgr.enabled)

                if store.bskyHandle == nil {
                    Text("Sign in to Bluesky in Settings to receive background alerts.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if mgr.permissionStatus == .denied {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Notifications are disabled for Blitterski in iOS Settings.")
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Button("Open iOS Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                }
            } footer: {
                Text("Uses iOS Background App Refresh to check Bluesky periodically (typically every 15–60 min) and post local notifications — no paid developer account needed. Works best when installed directly (not inside LiveContainer) and left in the app switcher. Bluesky only.")
            }

            if mgr.enabled {
                Section("Alert types") {
                    Toggle("Replies", isOn: $mgr.replies)
                    Toggle("Mentions", isOn: $mgr.mentions)
                    Toggle("Quotes", isOn: $mgr.quotes)
                    Toggle("Likes", isOn: $mgr.likes)
                    Toggle("Reposts", isOn: $mgr.reposts)
                    Toggle("New followers", isOn: $mgr.follows)
                }
            }

            Section("Status & testing") {
                Button {
                    Task {
                        checking = true
                        statusNote = nil
                        let count = await mgr.checkNow(bsky: store.bsky, postLocal: true)
                        checking = false
                        if count < 0 {
                            statusNote = "Check failed — make sure you're signed in to Bluesky."
                        } else if count == 0 {
                            statusNote = "No new Bluesky alerts."
                        } else {
                            statusNote = "Sent \(count) new alert\(count == 1 ? "" : "s")."
                        }
                    }
                } label: {
                    HStack {
                        Text("Check now")
                        Spacer()
                        if checking { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(checking || store.bskyHandle == nil)

                Button("Send test notification") {
                    Task {
                        await mgr.sendTestNotification()
                        statusNote = "Test notification scheduled (arrives in 2 seconds)."
                    }
                }

                if let last = mgr.lastChecked {
                    HStack {
                        Text("Last checked")
                        Spacer()
                        Text(last.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                }

                if let statusNote {
                    Text(statusNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Background alerts")
        .navigationBarTitleDisplayMode(.inline)
        .task { await mgr.refreshPermissionStatus() }
    }
}

struct BackupRestoreView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme

    @State private var exportDoc: BackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var pendingRestore: BlitterskiBackup?
    @State private var pendingFilename: String?
    @State private var busy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("What's included") {
                Label("Twitter login tokens & cookies", systemImage: "key")
                Label("Bluesky session", systemImage: "person.badge.key")
                Label("Gemini API key", systemImage: "sparkles")
                Label("Feeds, renames & Combined sources", systemImage: "list.bullet")
                Label("Bookmarks & recent searches", systemImage: "bookmark")
                Label("Accent color, video & alert settings", systemImage: "slider.horizontal.3")
            }

            Section {
                Button {
                    Task { await prepareExport() }
                } label: {
                    HStack {
                        Label("Export backup file…", systemImage: "square.and.arrow.up")
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(busy)
            } header: {
                Text("Export")
            } footer: {
                Text("Saves a JSON file to Files, iCloud Drive, or AirDrop. It contains your Twitter/Bluesky login tokens and Gemini API key — keep it private.")
            }

            Section {
                Button {
                    errorMessage = nil
                    statusMessage = nil
                    showImporter = true
                } label: {
                    Label("Restore from backup file…", systemImage: "square.and.arrow.down")
                }
                .disabled(busy)
            } header: {
                Text("Restore")
            } footer: {
                Text("Move seamlessly from LiveContainer to a standalone install (or a new device) by importing your backup file here.")
            }

            if let b = pendingRestore {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        if let name = pendingFilename {
                            Text(name)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                        Text("Ready to restore: \(BackupManager.summary(b)).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                    Button(role: .destructive) {
                        let backup = b
                        pendingRestore = nil
                        pendingFilename = nil
                        Task {
                            busy = true
                            await BackupManager.restore(backup, store: store, config: config, theme: theme)
                            busy = false
                            errorMessage = nil
                            statusMessage = "Restored: \(BackupManager.summary(backup))."
                        }
                    } label: {
                        Label("Confirm & Restore Now", systemImage: "checkmark.circle.fill")
                    }
                    .disabled(busy)

                    Button("Cancel", role: .cancel) {
                        pendingRestore = nil
                        pendingFilename = nil
                    }
                } header: {
                    Text("Confirm Restore")
                } footer: {
                    Text("This will replace your current accounts and settings with the selected backup.")
                }
            }

            if let statusMessage {
                Section {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Backup & Restore")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(
            isPresented: $showExporter,
            document: exportDoc,
            contentType: .json,
            defaultFilename: BackupManager.defaultFilename()
        ) { result in
            switch result {
            case .success:
                errorMessage = nil
                statusMessage = "Backup saved! Keep this file somewhere private."
            case .failure(let err):
                errorMessage = "Export failed: \(err.localizedDescription)"
            }
        }
        .sheet(isPresented: $showImporter) {
            BackupDocumentPicker { result in
                showImporter = false
                handleImport(result)
            } onCancel: {
                showImporter = false
            }
            .ignoresSafeArea()
        }
    }

    private func prepareExport() async {
        busy = true
        errorMessage = nil
        statusMessage = nil
        let backup = await BackupManager.createBackup(store: store, config: config, theme: theme)
        do {
            let data = try BackupManager.encode(backup)
            exportDoc = BackupDocument(data: data)
            showExporter = true
        } catch {
            errorMessage = "Couldn't build backup: \(error.localizedDescription)"
        }
        busy = false
    }

    private func handleImport(_ result: Result<(filename: String, data: Data), Error>) {
        switch result {
        case .failure(let err):
            errorMessage = "Import failed: \(err.localizedDescription)"
        case .success(let file):
            do {
                let backup = try BackupManager.decode(file.data)
                errorMessage = nil
                statusMessage = nil
                pendingFilename = file.filename
                pendingRestore = backup
            } catch {
                errorMessage = "Invalid backup file: \(error.localizedDescription)"
            }
        }
    }
}

private struct BackupDocumentPicker: UIViewControllerRepresentable {
    let onPick: (Result<(filename: String, data: Data), Error>) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.json, .plainText, .data],
            asCopy: true
        )
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (Result<(filename: String, data: Data), Error>) -> Void
        let onCancel: () -> Void

        init(
            onPick: @escaping (Result<(filename: String, data: Data), Error>) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let filename = url.lastPathComponent
                DispatchQueue.main.async {
                    self.onPick(.success((filename: filename, data: data)))
                }
            } catch {
                DispatchQueue.main.async {
                    self.onPick(.failure(error))
                }
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            DispatchQueue.main.async {
                self.onCancel()
            }
        }
    }
}

struct MutedWordsView: View {
    @EnvironmentObject var store: FeedStore
    @ObservedObject private var prefs = AppPrefs.shared
    @State private var draft = ""

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Word, phrase, or #hashtag", text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(addWord)
                    Button("Add", action: addWord)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } footer: {
                Text("Hides matching posts and quote posts across both Twitter and Bluesky feeds (case-insensitive). Included in Backup & Restore.")
            }

            Section("Muted (\(prefs.mutedWords.count))") {
                if prefs.mutedWords.isEmpty {
                    Text("No muted words yet").foregroundStyle(.secondary)
                } else {
                    ForEach(prefs.mutedWords, id: \.self) { word in
                        Text(word)
                    }
                    .onDelete { offsets in
                        prefs.removeMutedWords(at: offsets)
                    }
                }
            }
        }
        .navigationTitle("Muted words")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func addWord() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        prefs.addMutedWord(trimmed)
        draft = ""
        store.pruneMutedPosts()
    }
}

struct DisplaySettingsView: View {
    @ObservedObject private var prefs = AppPrefs.shared

    private let sizes: [(label: String, value: Double)] = [
        ("Small", 0.88),
        ("Default", 1.0),
        ("Large", 1.14),
        ("XL", 1.28),
    ]

    var body: some View {
        Form {
            Section("Post text size") {
                Picker("Text size", selection: $prefs.postFontScale) {
                    ForEach(sizes, id: \.value) { item in
                        Text(item.label).tag(item.value)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("This is how post text will look in your timeline.")
                        .font(.system(size: prefs.bodyFontSize))
                }
                .padding(.vertical, 4)
            }

            Section {
                Toggle("Compact feed density", isOn: $prefs.compactMode)
            } footer: {
                Text("Tighter post spacing and slightly smaller avatars so more posts fit on screen.")
            }

            #if !targetEnvironment(macCatalyst)
            Section {
                Toggle("Open links in-app (Safari)", isOn: $prefs.inAppBrowser)
            } footer: {
                Text("Opens tapped links in a slide-up Safari sheet without leaving Blitterski.")
            }
            #endif
        }
        .navigationTitle("Display & browser")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct LikeThresholdSettingsView: View {
    @ObservedObject private var prefs = AppPrefs.shared
    @EnvironmentObject var theme: Theme
    @State private var lastNonZero: Int = 50
    @State private var customText: String = ""

    private let presets: [Int] = [10, 25, 50, 100, 250, 500, 1000]

    private var isEnabled: Binding<Bool> {
        Binding(
            get: { prefs.combinedMinLikes > 0 },
            set: { on in
                if on {
                    prefs.combinedMinLikes = max(1, lastNonZero)
                } else {
                    if prefs.combinedMinLikes > 0 { lastNonZero = prefs.combinedMinLikes }
                    prefs.combinedMinLikes = 0
                }
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("Hide low-like posts", isOn: isEnabled)
                if prefs.combinedMinLikes > 0 {
                    Stepper(value: $prefs.combinedMinLikes, in: 1...100_000, step: 10) {
                        HStack {
                            Text("Minimum likes")
                            Spacer()
                            Text("\(prefs.combinedMinLikes)+")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    HStack {
                        TextField("Custom number", text: $customText)
                            .keyboardType(.numberPad)
                        Button("Set") {
                            if let n = Int(customText.trimmingCharacters(in: .whitespacesAndNewlines)), n >= 0 {
                                prefs.combinedMinLikes = n
                                if n > 0 { lastNonZero = n }
                                customText = ""
                            }
                        }
                        .disabled(Int(customText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                    }
                }
            } footer: {
                Text("Hides Twitter and Bluesky posts with fewer than this many likes in your Combined feed. Pull to refresh to apply.")
            }

            Section("Quick presets") {
                ForEach(presets, id: \.self) { count in
                    Button {
                        prefs.combinedMinLikes = count
                        lastNonZero = count
                    } label: {
                        HStack {
                            Text("\(count)+ likes")
                                .foregroundStyle(.primary)
                            Spacer()
                            if prefs.combinedMinLikes == count {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(theme.accent)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Like threshold")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if prefs.combinedMinLikes > 0 { lastNonZero = prefs.combinedMinLikes }
        }
    }
}

struct OpenInBlitterskiSettingsView: View {
    @EnvironmentObject var store: FeedStore
    @State private var autoRedirect = false
    @State private var exportDoc: UserscriptDocument?
    @State private var showExporter = false
    @State private var shareFileURL: URL?
    @State private var statusNote: String?

    var body: some View {
        Form {
            Section {
                Toggle("Auto-redirect supported links", isOn: $autoRedirect)
            } header: {
                Text("Safari Userscript Options")
            } footer: {
                Text("When off, a sleek floating \"Open in Blitterski\" button appears on Twitter and Bluesky posts and profiles. When on, Safari opens them in Blitterski automatically.")
            }

            Section {
                Button {
                    UIPasteboard.general.string = DeepLinkUserscript.script(autoRedirect: autoRedirect)
                    statusNote = "Userscript copied to clipboard."
                    store.toast = "Copied Safari userscript"
                } label: {
                    Label("Copy Userscript", systemImage: "doc.on.clipboard")
                }

                Button {
                    exportDoc = UserscriptDocument(text: DeepLinkUserscript.script(autoRedirect: autoRedirect))
                    showExporter = true
                } label: {
                    Label("Export .user.js…", systemImage: "square.and.arrow.down")
                }

                if let shareFileURL {
                    ShareLink(item: shareFileURL) {
                        Label("Share .user.js file", systemImage: "square.and.arrow.up")
                    }
                }
            } header: {
                Text("Install Userscript")
            } footer: {
                if let statusNote {
                    Text(statusNote)
                        .foregroundStyle(.green)
                } else {
                    Text("Works with Userscripts, Stay, and Tampermonkey on iOS Safari and Mac. Supports x.com, twitter.com, and bsky.app posts & profiles.")
                }
            }

            Section {
                Button {
                    UIPasteboard.general.string = DeepLinkUserscript.bookmarklet
                    statusNote = "Bookmarklet copied to clipboard."
                    store.toast = "Copied bookmarklet"
                } label: {
                    Label("Copy Bookmarklet", systemImage: "bookmark")
                }
            } header: {
                Text("No Extension? Use a Bookmarklet")
            } footer: {
                Text("Bookmark any page in Safari, edit the bookmark, and replace its address with the copied bookmarklet. Tap it on any Twitter or Bluesky page to jump into Blitterski.")
            }

            Section("3-Step Setup (iOS Safari & Mac)") {
                setupStep(
                    number: "1",
                    title: "Install a userscript extension",
                    detail: "Get the free Userscripts or Stay extension from the App Store (or Tampermonkey on Mac Safari)."
                )
                setupStep(
                    number: "2",
                    title: "Add open-in-blitterski.user.js",
                    detail: "Tap Export .user.js above and save it to your Userscripts folder, or tap Copy Userscript and paste it into Stay / Tampermonkey."
                )
                setupStep(
                    number: "3",
                    title: "Enable in Safari & tap Open",
                    detail: "Allow the extension on x.com, twitter.com, and bsky.app in Safari Extensions, then tap the floating Open in Blitterski button on any post or profile."
                )
            }

            Section {
                HStack {
                    Text("URL Scheme")
                    Spacer()
                    Text("blitterski://open?url=…")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Sideloaded apps can't use Apple Universal Links, so Blitterski uses a custom URL scheme that works on both iPhone and Mac without a paid developer account.")
            }
        }
        .navigationTitle("Open in Blitterski")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshShareFile() }
        .onChange(of: autoRedirect) { _ in refreshShareFile() }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDoc,
            contentType: .plainText,
            defaultFilename: DeepLinkUserscript.filename
        ) { result in
            switch result {
            case .success:
                statusNote = "Saved \(DeepLinkUserscript.filename)."
            case .failure(let err):
                statusNote = "Export failed: \(err.localizedDescription)"
            }
        }
    }

    private func refreshShareFile() {
        shareFileURL = DeepLinkUserscript.tempFileURL(autoRedirect: autoRedirect)
    }

    private func setupStep(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: Circle())
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

