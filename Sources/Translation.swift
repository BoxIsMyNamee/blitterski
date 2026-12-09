import SwiftUI
import NaturalLanguage
import AVFoundation
import CryptoKit
#if canImport(Translation)
import Translation
#endif

/// Handles post translation via optional Gemini AI Studio API key (inline, slang-aware)
/// or Apple's built-in on-device Translation sheet (iOS 17.4+, zero setup).
@MainActor
final class Translator: ObservableObject {
    static let shared = Translator()
    private static let keyName = "gemini.api.key"

    @Published var apiKey: String {
        didSet {
            let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                Secrets.clear(key: Self.keyName)
            } else {
                Secrets.save(trimmed, key: Self.keyName)
            }
        }
    }

    @Published private(set) var translations: [String: String] = [:]
    @Published private(set) var loadingIDs: Set<String> = []
    @Published private(set) var errors: [String: String] = [:]

    var hasGeminiKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init() {
        apiKey = Secrets.load(String.self, key: Self.keyName) ?? ""
    }

    private static let langCache: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 500
        return c
    }()

    /// Returns true if `text` appears to be written in a language other than the device's primary language.
    static func needsTranslation(_ text: String) -> Bool {
        let preferred = (Locale.preferredLanguages.first ?? "en")
            .split(separator: "-").first
            .map(String.init)?.lowercased() ?? "en"
        let cacheKey = "\(preferred)|\(text)" as NSString
        if let hit = langCache.object(forKey: cacheKey) {
            return hit.boolValue
        }
        let cleaned = stripURLsAndHandles(text)
        guard cleaned.count >= 12 else {
            langCache.setObject(NSNumber(value: false), forKey: cacheKey)
            return false
        }
        let rec = NLLanguageRecognizer()
        rec.processString(cleaned)
        guard let lang = rec.dominantLanguage, lang != .undetermined else {
            langCache.setObject(NSNumber(value: false), forKey: cacheKey)
            return false
        }
        let detected = lang.rawValue.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        guard !detected.isEmpty, detected != preferred else {
            langCache.setObject(NSNumber(value: false), forKey: cacheKey)
            return false
        }
        let hyps = rec.languageHypotheses(withMaximum: 2)
        let confidence = hyps[lang] ?? 0
        let result = confidence >= 0.65
        langCache.setObject(NSNumber(value: result), forKey: cacheKey)
        return result
    }

    private static func stripURLsAndHandles(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .filter { w in
                let s = w.lowercased()
                return !s.hasPrefix("http://") && !s.hasPrefix("https://") && !s.hasPrefix("@") && !s.hasPrefix("#")
            }
            .joined(separator: " ")
    }

    func hideTranslation(postID: String) {
        translations[postID] = nil
        errors[postID] = nil
    }

    func translateGemini(postID: String, text: String) async {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !loadingIDs.contains(postID) else { return }
        loadingIDs.insert(postID)
        errors[postID] = nil
        defer { loadingIDs.remove(postID) }

        let targetLang = Locale.current.localizedString(forLanguageCode: Locale.current.language.languageCode?.identifier ?? "en") ?? "English"
        let prompt = """
        Translate the following social media post naturally into \(targetLang), preserving tone, humor, and slang. Output ONLY the translated text with no quotes or extra commentary.

        \(text)
        """

        guard var comps = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent") else {
            errors[postID] = "Invalid Gemini endpoint"
            return
        }
        comps.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = comps.url else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "contents": [
                ["parts": [["text": prompt]]]
            ]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cands = root["candidates"] as? [[String: Any]],
                  let content = cands.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let out = parts.first?["text"] as? String else {
                let errMsg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                    .flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
                errors[postID] = errMsg ?? "Translation failed (HTTP \(code))"
                return
            }
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                translations[postID] = trimmed
            } else {
                errors[postID] = "Empty translation response"
            }
        } catch is CancellationError {
            return
        } catch {
            errors[postID] = error.localizedDescription
        }
    }
}

/// Inline translate button + translated text block for a post.
/// Automatically appears for non-device-language posts (or always when requested in PostDetailView).
struct PostTranslationView: View {
    let post: Post
    var showWhenForeignOnly = true
    @ObservedObject private var translator = Translator.shared
    @EnvironmentObject var theme: Theme
    @State private var showAppleSheet = false

    private var shouldShowButton: Bool {
        guard !post.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if !showWhenForeignOnly { return true }
        return Translator.needsTranslation(post.text)
    }

    var body: some View {
        let translated = translator.translations[post.id]
        let isLoading = translator.loadingIDs.contains(post.id)
        let err = translator.errors[post.id]

        VStack(alignment: .leading, spacing: 6) {
            if let translated {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: "translate")
                            .font(.caption2)
                        Text("Translated by Gemini")
                            .font(.caption2.weight(.semibold))
                        Spacer()
                        Button("Hide") { translator.hideTranslation(postID: post.id) }
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(theme.accent)

                    Text(translated)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.accent.opacity(0.22), lineWidth: 1))
            } else if isLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Translating…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            } else if shouldShowButton {
                Button {
                    triggerTranslate()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "translate")
                            .font(.caption)
                        Text("Translate post")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }

            if let err {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .modifier(AppleTranslationSheetModifier(isPresented: $showAppleSheet, text: post.text))
    }

    private func triggerTranslate() {
        if translator.hasGeminiKey {
            Task { await translator.translateGemini(postID: post.id, text: post.text) }
        } else {
            showAppleSheet = true
        }
    }
}

struct AppleTranslationSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    let text: String

    func body(content: Content) -> some View {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 17.4, *) {
            content.translationPresentation(isPresented: $isPresented, text: text)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

// MARK: - Video subtitles (Gemini 3.5 Flash-Lite)

struct SubtitleCue: Codable, Hashable {
    let start: Double
    let end: Double
    let text: String
}

/// Extracts a video's audio track on-device (`.m4a`), transcribes timestamped captions via Gemini
/// (translating foreign speech into the user's language), and caches results in memory + on disk.
@MainActor
final class VideoSubtitleService: ObservableObject {
    static let shared = VideoSubtitleService()

    @Published private(set) var cuesByURL: [URL: [SubtitleCue]] = [:]
    @Published private(set) var loadingURLs: Set<URL> = []
    @Published private(set) var errors: [URL: String] = [:]

    private var prefetchQueue: [PostVideo] = []
    private var queuedURLs: Set<URL> = []
    private var diskMisses: Set<URL> = []
    private let maxConcurrentPrefetch = 2

    func activeText(for url: URL, at seconds: Double) -> String? {
        guard let cues = cuesByURL[url], !cues.isEmpty else { return nil }
        for c in cues {
            if c.start - 0.15 > seconds { break }
            if seconds <= c.end + 0.2 {
                return c.text
            }
        }
        return nil
    }

    private func recordDiskMiss(_ url: URL) {
        if diskMisses.count > 500 { diskMisses.removeAll(keepingCapacity: true) }
        diskMisses.insert(url)
    }

    /// Pre-generates subtitles in the background for upcoming videos on the feed (up to 2 concurrent)
    /// so captions are already ready when the user scrolls to them.
    func prefetchSubtitles(for videos: [PostVideo]) {
        guard VideoPrefs.shared.captionsEnabled, Translator.shared.hasGeminiKey else { return }
        for v in videos where !v.gif {
            let keyURL = v.url
            if cuesByURL[keyURL] != nil || loadingURLs.contains(keyURL) || queuedURLs.contains(keyURL) { continue }
            if !diskMisses.contains(keyURL) {
                if let disk = Self.readDiskCache(for: keyURL) {
                    cuesByURL[keyURL] = disk
                    continue
                }
                recordDiskMiss(keyURL)
            }
            queuedURLs.insert(keyURL)
            prefetchQueue.append(v)
        }
        drainPrefetchQueue()
    }

    private func drainPrefetchQueue() {
        while loadingURLs.count < maxConcurrentPrefetch, !prefetchQueue.isEmpty {
            let next = prefetchQueue.removeFirst()
            queuedURLs.remove(next.url)
            ensureSubtitles(for: next)
        }
    }

    func ensureSubtitles(for video: PostVideo) {
        let keyURL = video.url
        if cuesByURL[keyURL] != nil || loadingURLs.contains(keyURL) { return }
        if !diskMisses.contains(keyURL) {
            if let disk = Self.readDiskCache(for: keyURL) {
                cuesByURL[keyURL] = disk
                return
            }
            diskMisses.insert(keyURL)
        }
        let apiKey = Translator.shared.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            errors[keyURL] = "Add your Gemini API key in Settings → Translation"
            return
        }

        loadingURLs.insert(keyURL)
        errors[keyURL] = nil

        let sourceURL = video.saveURL ?? video.url
        Task { [weak self] in
            let result = await Self.generateSubtitles(sourceURL: sourceURL, apiKey: apiKey)
            guard let self else { return }
            self.loadingURLs.remove(keyURL)
            switch result {
            case .success(let cues):
                self.cuesByURL[keyURL] = cues
                self.errors[keyURL] = nil
                if !cues.isEmpty {
                    self.diskMisses.remove(keyURL)
                    Self.writeDiskCacheAsync(cues, for: keyURL)
                }
            case .failure(let err):
                self.cuesByURL[keyURL] = []
                self.errors[keyURL] = err.localizedDescription
            }
            self.drainPrefetchQueue()
        }
    }

    func retrySubtitles(for video: PostVideo) {
        cuesByURL[video.url] = nil
        errors[video.url] = nil
        ensureSubtitles(for: video)
    }

    private static func generateSubtitles(sourceURL: URL, apiKey: String) async -> Result<[SubtitleCue], Error> {
        do {
            let (mediaData, mimeType) = try await extractAudioOrMedia(from: sourceURL)
            guard mediaData.count <= 18 * 1024 * 1024 else {
                return .failure(AppError(message: "Video audio too large for subtitles"))
            }

            let targetLang = Locale.current.localizedString(forLanguageCode: Locale.current.language.languageCode?.identifier ?? "en") ?? "English"
            let prompt = """
            Transcribe all spoken dialogue in this audio as synced subtitles in \(targetLang) (translate naturally into \(targetLang) if spoken in another language).
            Return ONLY a JSON array of objects with numeric "start" and "end" seconds and short "text" lines (1-2 lines max per cue).
            If there is no speech (only music or silence), return [].
            Example: [{"start": 0.2, "end": 2.6, "text": "Hello everyone"}]
            """

            guard var comps = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent") else {
                return .failure(AppError(message: "Invalid Gemini endpoint"))
            }
            comps.queryItems = [URLQueryItem(name: "key", value: apiKey)]
            guard let endpoint = comps.url else {
                return .failure(AppError(message: "Invalid Gemini endpoint"))
            }

            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 40
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "contents": [
                    [
                        "parts": [
                            [
                                "inlineData": [
                                    "mimeType": mimeType,
                                    "data": mediaData.base64EncodedString()
                                ]
                            ],
                            ["text": prompt]
                        ]
                    ]
                ],
                "generationConfig": [
                    "responseMimeType": "application/json"
                ]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cands = root["candidates"] as? [[String: Any]],
                  let content = cands.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let rawText = parts.first?["text"] as? String else {
                let errMsg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                    .flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
                return .failure(AppError(message: errMsg ?? "Subtitles failed (HTTP \(code))"))
            }

            let cues = parseCues(rawText)
            return .success(cues)
        } catch {
            return .failure(error)
        }
    }

    /// Downloads direct MP4s (or Bluesky's underlying PDS MP4 blob for HLS playlists) locally first
    /// for reliable `.m4a` audio extraction (with MP4 fallback).
    private static func extractAudioOrMedia(from url: URL) async throws -> (Data, String) {
        let isMP4 = url.pathExtension.lowercased() == "mp4" || url.absoluteString.lowercased().contains(".mp4")
        let downloadTarget: URL?
        if isMP4 {
            downloadTarget = url
        } else if let bskyBlob = await resolveBlueskyBlobURL(from: url) {
            downloadTarget = bskyBlob
        } else {
            downloadTarget = nil
        }

        if let target = downloadTarget {
            let (tmp, resp) = try await URLSession.shared.download(from: target)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: tmp)
                throw AppError(message: "Couldn't download video for subtitles")
            }
            let localMP4 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            try? FileManager.default.removeItem(at: localMP4)
            try FileManager.default.moveItem(at: tmp, to: localMP4)
            defer { try? FileManager.default.removeItem(at: localMP4) }

            if let m4a = await exportM4A(from: AVURLAsset(url: localMP4)) {
                return (m4a, "audio/mp4")
            }
            if let mp4Data = try? Data(contentsOf: localMP4), !mp4Data.isEmpty, mp4Data.count <= 14 * 1024 * 1024 {
                return (mp4Data, "video/mp4")
            }
        } else if let m4a = await exportM4A(from: AVURLAsset(url: url)) {
            return (m4a, "audio/mp4")
        }
        throw AppError(message: "Couldn't extract audio for subtitles")
    }

    /// Resolves a Bluesky HLS URL (`https://video.bsky.app/watch/<did>/<cid>/playlist.m3u8`)
    /// to its raw MP4 blob on the author's PDS so `AVAssetExportSession` can extract audio reliably.
    private static func resolveBlueskyBlobURL(from url: URL) async -> URL? {
        guard url.host?.lowercased() == "video.bsky.app" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 3, parts[0] == "watch" else { return nil }
        let did = parts[1]
        let cid = parts[2]
        guard did.hasPrefix("did:"), !cid.isEmpty else { return nil }

        var pds = "https://bsky.social"
        if did.hasPrefix("did:plc:"), let plcURL = URL(string: "https://plc.directory/\(did)") {
            var req = URLRequest(url: plcURL)
            req.timeoutInterval = 8
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let services = doc["service"] as? [[String: Any]],
               let ep = services.first(where: { ($0["id"] as? String) == "#atproto_pds" || ($0["type"] as? String) == "AtprotoPersonalDataServer" })?["serviceEndpoint"] as? String,
               !ep.isEmpty {
                pds = ep.hasSuffix("/") ? String(ep.dropLast()) : ep
            }
        }

        var comps = URLComponents(string: "\(pds)/xrpc/com.atproto.sync.getBlob")
        comps?.queryItems = [
            URLQueryItem(name: "did", value: did),
            URLQueryItem(name: "cid", value: cid),
        ]
        return comps?.url
    }

    private static func exportM4A(from asset: AVURLAsset) async -> Data? {
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !audioTracks.isEmpty else { return nil }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        exporter.outputURL = dest
        exporter.outputFileType = .m4a
        if let dur = try? await asset.load(.duration), dur.isNumeric, dur.seconds > 120 {
            exporter.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 120, preferredTimescale: 600))
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        defer { try? FileManager.default.removeItem(at: dest) }
        guard exporter.status == .completed, let data = try? Data(contentsOf: dest), !data.isEmpty else { return nil }
        return data
    }

    private static func parseSeconds(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let d = Double(trimmed) { return d }
            let parts = trimmed.split(separator: ":").compactMap { Double($0) }
            if parts.count == 2 { return parts[0] * 60 + parts[1] }
            if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        }
        return nil
    }

    private static func parseCues(_ raw: String) -> [SubtitleCue] {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if s.hasSuffix("```") {
                s = String(s.dropLast(3))
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let data = s.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        let items: [[String: Any]]
        if let arr = json as? [[String: Any]] {
            items = arr
        } else if let dict = json as? [String: Any],
                  let arr = (dict["cues"] as? [[String: Any]]) ?? (dict["subtitles"] as? [[String: Any]]) ?? (dict["items"] as? [[String: Any]]) {
            items = arr
        } else {
            return []
        }
        return items.compactMap { obj in
            guard let start = parseSeconds(obj["start"]),
                  let end = parseSeconds(obj["end"]),
                  let text = (obj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, end > start else { return nil }
            return SubtitleCue(start: start, end: end, text: text)
        }
        .sorted { $0.start < $1.start }
    }

    private static func cacheURL(for url: URL) -> URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("subtitles-\(hash.prefix(24)).json")
    }

    private static func readDiskCache(for url: URL) -> [SubtitleCue]? {
        guard let u = cacheURL(for: url), let d = try? Data(contentsOf: u),
              let cues = try? JSONDecoder().decode([SubtitleCue].self, from: d),
              !cues.isEmpty else { return nil }
        return cues
    }

    private static func writeDiskCacheAsync(_ cues: [SubtitleCue], for url: URL) {
        guard !cues.isEmpty, let u = cacheURL(for: url) else { return }
        Task.detached(priority: .utility) {
            guard let d = try? JSONEncoder().encode(cues) else { return }
            try? d.write(to: u, options: .atomic)
        }
    }
}
