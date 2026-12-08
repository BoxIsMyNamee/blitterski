import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @State private var showXLogin = false
    @State private var showBskyLogin = false

    var body: some View {
        NavigationStack {
            List {
                Section("Accounts") {
                    HStack {
                        Label(store.xConnected ? "Twitter: connected" : "Twitter", systemImage: "person.crop.circle")
                        Spacer()
                        if store.xConnected {
                            Button("Disconnect", role: .destructive) { Task { await store.disconnectX() } }
                                .buttonStyle(.borderless)
                        } else {
                            Button("Connect") { showXLogin = true }.buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        Label(store.bskyHandle.map { "Bluesky: @\($0)" } ?? "Bluesky", systemImage: "cloud")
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
                    NavigationLink("Choose feeds") { FeedSettingsView() }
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
                Section("About") {
                    Text("Personal client. Not affiliated with or endorsed by Twitter/X or Bluesky.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(for: PostRoute.self) { PostDetailView(route: $0).toolbar(.hidden, for: .tabBar) }
            .sheet(isPresented: $showXLogin) { XLoginSheet() }
            .sheet(isPresented: $showBskyLogin) { BskyLoginSheet() }
        }
    }
}

struct BookmarksView: View {
    @EnvironmentObject var store: FeedStore
    @State private var selected: PostRoute?
    @State private var showDetail = false

    var body: some View {
        ScrollView {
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
                                onOpen: { selected = PostRoute(postID: p.id, focusReply: false); showDetail = true },
                                onReply: { selected = PostRoute(postID: p.id, focusReply: true); showDetail = true })
                            .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
                    }
                    Divider()
                }
            }
        }
        .navigationTitle("Bookmarks")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showDetail) {
            if let route = selected {
                PostDetailView(route: route).toolbar(.hidden, for: .tabBar)
            }
        }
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

    var body: some View {
        List {
            Section {
                ForEach(config.shown) { f in
                    HStack {
                        Text(config.title(f))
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
                        Label(f.title, systemImage: "plus.circle")
                    }
                }
            } header: {
                Text("Available")
            }

            Section {
                ForEach(config.combinedCandidates) { f in
                    Toggle(config.title(f), isOn: Binding(
                        get: { config.combined.contains(f.id) },
                        set: { on in
                            if on { config.combined.insert(f.id) } else { config.combined.remove(f.id) }
                            Task { await store.refresh(.combined) }
                        }))
                }
            } header: {
                Text("Combined feed includes")
            } footer: {
                Text("Twitter sources and Bluesky sources are mixed evenly. Pull to refresh the Combined tab after changing this.")
            }

            Section {
                Button("Load my Bluesky feeds") { Task { await store.fetchSavedFeeds(config) } }
                    .disabled(store.bskyHandle == nil)
            } footer: {
                Text("Adds the custom feeds you've saved on Bluesky to the Available list.")
            }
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
