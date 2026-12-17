import SwiftUI
import PhotosUI
import UIKit

/// Selected photo ready for Bluesky upload, with optional alt text.
struct PickedPhoto: Identifiable {
    let id = UUID()
    let image: UIImage
    var alt: String = ""

    /// Resizes large photos so they stay comfortably under Bluesky's ~1MB blob limit.
    func toUploadImage() -> BskyUploadImage? {
        let maxSide: CGFloat = 1600
        let size = image.size
        let scale = min(1.0, maxSide / max(size.width, size.height, 1))
        let target = CGSize(width: round(size.width * scale), height: round(size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        var quality: CGFloat = 0.85
        var data = resized.jpegData(compressionQuality: quality)
        while let d = data, d.count > 920_000, quality > 0.35 {
            quality -= 0.15
            data = resized.jpegData(compressionQuality: quality)
        }
        guard let finalData = data else { return nil }
        return BskyUploadImage(
            jpegData: finalData,
            alt: alt.trimmingCharacters(in: .whitespacesAndNewlines),
            width: Int(target.width),
            height: Int(target.height)
        )
    }
}

struct ComposeDraft: Identifiable, Codable {
    var id: UUID = UUID()
    var text: String
    var savedAt: Date = Date()
}

@MainActor
final class DraftStore: ObservableObject {
    static let shared = DraftStore()
    @Published var drafts: [ComposeDraft] = [] {
        didSet { save() }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: "compose.drafts"),
           let decoded = try? JSONDecoder().decode([ComposeDraft].self, from: data) {
            drafts = decoded
        }
    }

    func add(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        drafts.removeAll { $0.text == trimmed }
        drafts.insert(ComposeDraft(text: trimmed), at: 0)
        if drafts.count > 20 { drafts = Array(drafts.prefix(20)) }
    }

    func remove(_ id: UUID) {
        drafts.removeAll { $0.id == id }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(drafts) {
            UserDefaults.standard.set(data, forKey: "compose.drafts")
        }
    }
}

struct ComposeView: View {
    var quotedPost: Post? = nil
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var draftStore = DraftStore.shared

    @State private var text = ""
    @State private var toX = true
    @State private var toBsky = true
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var photos: [PickedPhoto] = []
    @State private var editingAltID: UUID? = nil
    @State private var altDraft = ""
    @State private var showDrafts = false
    @State private var showCancelPrompt = false
    @State private var sending = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var isQuoting: Bool { quotedPost != nil }
    private var sendToX: Bool { !isQuoting && toX && store.xConnected }
    private var sendToBsky: Bool { toBsky && (store.bskyHandle != nil || store.bskyDID != nil) }
    /// Twitter allows 280, Bluesky 300; use the tighter limit when posting to both.
    private var limit: Int { sendToX ? 280 : 300 }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canPost: Bool {
        let hasContent = !trimmed.isEmpty || !photos.isEmpty
        return !sending && hasContent && text.count <= limit && (sendToX || sendToBsky)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TextEditor(text: $text)
                        .focused($focused)
                        .frame(minHeight: 130)

                    if !photos.isEmpty {
                        photoStrip
                    }

                    if let q = quotedPost {
                        quotedPreview(q)
                    }

                    HStack(spacing: 8) {
                        if !isQuoting && store.xConnected {
                            Toggle("Twitter", isOn: $toX).toggleStyle(.button)
                        }
                        if store.bskyHandle != nil || store.bskyDID != nil {
                            Toggle("Bluesky", isOn: $toBsky).toggleStyle(.button)
                        }
                        PhotosPicker(
                            selection: $pickerItems,
                            maxSelectionCount: max(1, 4 - photos.count),
                            matching: .images
                        ) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.headline)
                                .foregroundStyle(photos.count >= 4 ? Color.secondary : theme.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                        }
                        .disabled(photos.count >= 4)

                        Spacer()

                        Text("\(text.count)/\(limit)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(text.count > limit ? Color.red : Color.secondary)
                    }

                    if !photos.isEmpty && sendToX {
                        Text("Photos will attach to Bluesky; Twitter receives the text.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !store.xConnected && store.bskyHandle == nil && store.bskyDID == nil {
                        Text("Connect an account in Settings first.").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
                .padding()
            }
            .navigationTitle(isQuoting ? "Quote post" : "New post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if !trimmed.isEmpty {
                            showCancelPrompt = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    if !draftStore.drafts.isEmpty {
                        Button("Drafts (\(draftStore.drafts.count))") {
                            showDrafts = true
                        }
                        .font(.subheadline)
                    }
                    Button {
                        post()
                    } label: {
                        if sending { ProgressView() } else { Text("Post").fontWeight(.semibold) }
                    }
                    .disabled(!canPost)
                }
            }
        }
        .interactiveDismissDisabled(!trimmed.isEmpty)
        .confirmationDialog("Save draft?", isPresented: $showCancelPrompt, titleVisibility: .visible) {
            Button("Save Draft") {
                draftStore.add(trimmed)
                store.toast = "Saved to Drafts"
                dismiss()
            }
            Button("Discard", role: .destructive) {
                dismiss()
            }
            Button("Keep Editing", role: .cancel) {}
        }
        .sheet(isPresented: $showDrafts) {
            DraftsPickerSheet { chosen in
                text = chosen.text
                draftStore.remove(chosen.id)
            }
        }
        .alert("Alt text", isPresented: Binding(
            get: { editingAltID != nil },
            set: { if !$0 { editingAltID = nil } }
        )) {
            TextField("Describe this image", text: $altDraft)
            Button("Save") {
                if let id = editingAltID, let idx = photos.firstIndex(where: { $0.id == id }) {
                    photos[idx].alt = altDraft
                }
                editingAltID = nil
            }
            Button("Cancel", role: .cancel) { editingAltID = nil }
        }
        .onChange(of: pickerItems) { items in
            guard !items.isEmpty else { return }
            Task {
                for item in items {
                    guard photos.count < 4 else { break }
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        photos.append(PickedPhoto(image: img))
                    }
                }
                pickerItems = []
            }
        }
        .onAppear {
            if isQuoting { toX = false }
            focused = true
        }
    }

    private var photoStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(photos) { p in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: p.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 108, height: 108)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(alignment: .bottomLeading) {
                                Button {
                                    altDraft = p.alt
                                    editingAltID = p.id
                                } label: {
                                    Text(p.alt.isEmpty ? "+ ALT" : "ALT ✓")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(p.alt.isEmpty ? Color.black.opacity(0.65) : theme.accent, in: Capsule())
                                }
                                .padding(6)
                            }
                        Button {
                            photos.removeAll { $0.id == p.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.white, .black.opacity(0.75))
                        }
                        .padding(4)
                    }
                }
            }
        }
    }

    private func quotedPreview(_ q: Post) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Avatar(url: q.avatarURL, size: 18)
                Text(q.authorName).font(.footnote.weight(.semibold)).lineLimit(1)
                Text("@\(q.authorHandle)").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            if !q.text.isEmpty {
                Text(q.text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.3), lineWidth: 1))
    }

    private func post() {
        Task {
            sending = true
            error = nil
            do {
                let uploads = photos.compactMap { $0.toUploadImage() }
                try await store.createPost(
                    text: trimmed,
                    toX: sendToX,
                    toBluesky: sendToBsky,
                    images: uploads,
                    quote: quotedPost
                )
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            sending = false
        }
    }
}

private struct DraftsPickerSheet: View {
    let onSelect: (ComposeDraft) -> Void
    @ObservedObject private var draftStore = DraftStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(draftStore.drafts) { d in
                    Button {
                        onSelect(d)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(d.text)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                            Text(d.savedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onDelete { offsets in
                    draftStore.drafts.remove(atOffsets: offsets)
                }
            }
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
