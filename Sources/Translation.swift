import SwiftUI
import NaturalLanguage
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

    /// Returns true if `text` appears to be written in a language other than the device's primary language.
    static func needsTranslation(_ text: String) -> Bool {
        let cleaned = stripURLsAndHandles(text)
        guard cleaned.count >= 12 else { return false }
        let rec = NLLanguageRecognizer()
        rec.processString(cleaned)
        guard let lang = rec.dominantLanguage, lang != .undetermined else { return false }
        let preferred = (Locale.preferredLanguages.first ?? "en")
            .split(separator: "-").first
            .map(String.init)?.lowercased() ?? "en"
        let detected = lang.rawValue.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        guard !detected.isEmpty, detected != preferred else { return false }
        let hyps = rec.languageHypotheses(withMaximum: 2)
        let confidence = hyps[lang] ?? 0
        return confidence >= 0.65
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

        guard var comps = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent") else {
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
            ],
            "generationConfig": [
                "temperature": 0.2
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
        #if canImport(Translation)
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
