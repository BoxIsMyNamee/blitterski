import SwiftUI

/// Bluesky Direct Messages (AT Protocol chat proxy).
struct MessagesView: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @State private var convos: [BskyConvo] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                    if error.localizedCaseInsensitiveContains("401")
                        || error.localizedCaseInsensitiveContains("403")
                        || error.localizedCaseInsensitiveContains("auth")
                        || error.localizedCaseInsensitiveContains("scope")
                        || error.localizedCaseInsensitiveContains("permission") {
                        Text("Tip: Make sure your Bluesky App Password has Direct Messages enabled (Bluesky Settings → Privacy and security → App passwords).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button("Try again") { Task { await load() } }
                        .buttonStyle(.bordered)
                }
                .padding(.vertical, 6)
            } else if loading && convos.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding(.vertical, 32)
            } else if convos.isEmpty {
                Text("No Bluesky conversations yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 32)
            } else {
                ForEach(convos) { convo in
                    NavigationLink {
                        ChatThreadView(convo: convo)
                    } label: {
                        HStack(spacing: 12) {
                            Avatar(url: convo.peerAvatar, size: 46)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(convo.peerName)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    if convo.lastDate != Date.distantPast {
                                        Text(shortAge(convo.lastDate))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(convo.lastText.isEmpty ? "@\(convo.peerHandle)" : convo.lastText)
                                    .font(.subheadline)
                                    .foregroundStyle(convo.unreadCount > 0 ? .primary : .secondary)
                                    .fontWeight(convo.unreadCount > 0 ? .medium : .regular)
                                    .lineLimit(2)
                            }
                            if convo.unreadCount > 0 {
                                Circle()
                                    .fill(theme.accent)
                                    .frame(width: 9, height: 9)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Messages")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        guard store.bskyDID != nil || store.bskyHandle != nil else {
            error = "Sign in to Bluesky in Settings to view Messages."
            return
        }
        loading = true
        error = nil
        do {
            convos = try await store.bsky.listConvos()
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct ChatThreadView: View {
    let convo: BskyConvo
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @State private var messages: [BskyChatMessage] = []
    @State private var draft = ""
    @State private var loading = false
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if loading && messages.isEmpty {
                            ProgressView().padding(.top, 40)
                        }
                        if let error {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .padding()
                        }
                        ForEach(messages) { m in
                            let isMe = m.senderDID == store.bskyDID
                            HStack {
                                if isMe { Spacer(minLength: 48) }
                                VStack(alignment: isMe ? .trailing : .leading, spacing: 2) {
                                    Text(m.text)
                                        .font(.body)
                                        .foregroundStyle(isMe ? .white : .primary)
                                        .padding(.horizontal, 13)
                                        .padding(.vertical, 9)
                                        .background(
                                            isMe ? theme.accent : Color(.secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        )
                                    Text(m.sentAt.formatted(date: .omitted, time: .shortened))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)
                                }
                                if !isMe { Spacer(minLength: 48) }
                            }
                            .id(m.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .onChange(of: messages.count) { _ in
                    if let last = messages.last?.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message \(convo.peerName)", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                Button {
                    Task { await send() }
                } label: {
                    if sending {
                        ProgressView().frame(width: 34, height: 34)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary : theme.accent)
                    }
                }
                .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .navigationTitle(convo.peerName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await load()
            await store.bsky.markConvoRead(convoId: convo.id)
        }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            messages = try await store.bsky.getMessages(convoId: convo.id)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        draft = ""
        do {
            let sent = try await store.bsky.sendMessage(convoId: convo.id, text: text)
            messages.append(sent)
        } catch {
            draft = text
            self.error = error.localizedDescription
        }
        sending = false
    }
}
