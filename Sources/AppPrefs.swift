import SwiftUI
import SafariServices

/// Cross-network user preferences: muted words, in-app Safari browser, text size, and display density.
@MainActor
final class AppPrefs: ObservableObject {
    static let shared = AppPrefs()

    @Published var mutedWords: [String] {
        didSet {
            UserDefaults.standard.set(mutedWords, forKey: "prefs.mutedWords")
            rebuildLowercased()
        }
    }

    @Published var inAppBrowser: Bool {
        didSet { UserDefaults.standard.set(inAppBrowser, forKey: "prefs.inAppBrowser") }
    }

    @Published var postFontScale: Double {
        didSet { UserDefaults.standard.set(postFontScale, forKey: "prefs.postFontScale") }
    }

    @Published var compactMode: Bool {
        didSet { UserDefaults.standard.set(compactMode, forKey: "prefs.compactMode") }
    }

    /// Minimum number of likes required for a Twitter or Bluesky post to appear in the Combined feed (0 = off).
    @Published var combinedMinLikes: Int {
        didSet { UserDefaults.standard.set(max(0, combinedMinLikes), forKey: "prefs.combinedMinLikes") }
    }

    private var lowerMuted: [String] = []

    private init() {
        let d = UserDefaults.standard
        let savedMuted = d.stringArray(forKey: "prefs.mutedWords") ?? []
        self.mutedWords = savedMuted
        self.inAppBrowser = d.object(forKey: "prefs.inAppBrowser") as? Bool ?? true
        let savedScale = d.object(forKey: "prefs.postFontScale") as? Double ?? 1.0
        self.postFontScale = min(max(savedScale, 0.85), 1.35)
        self.compactMode = d.object(forKey: "prefs.compactMode") as? Bool ?? false
        let savedMinLikes = d.object(forKey: "prefs.combinedMinLikes") as? Int ?? 50
        self.combinedMinLikes = max(0, savedMinLikes)
        rebuildLowercased()
    }

    private func rebuildLowercased() {
        lowerMuted = mutedWords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    func addMutedWord(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !mutedWords.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            mutedWords.append(trimmed)
        }
    }

    func removeMutedWords(at offsets: IndexSet) {
        mutedWords.remove(atOffsets: offsets)
    }

    func isMuted(_ post: Post) -> Bool {
        guard !lowerMuted.isEmpty else { return false }
        let body = post.text.lowercased()
        let quote = post.quote?.text.lowercased() ?? ""
        for w in lowerMuted {
            if body.contains(w) || (!quote.isEmpty && quote.contains(w)) {
                return true
            }
        }
        return false
    }

    var bodyFontSize: CGFloat {
        CGFloat(16.0 * postFontScale)
    }

    var detailFontSize: CGFloat {
        CGFloat(19.0 * postFontScale)
    }

    var avatarSize: CGFloat {
        compactMode ? 38 : 44
    }
}

struct AppPrefsBackup: Codable {
    var mutedWords: [String]?
    var inAppBrowser: Bool?
    var postFontScale: Double?
    var compactMode: Bool?
    var combinedMinLikes: Int?
}

// MARK: - In-app Safari sheet

struct SafariItem: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor
final class InAppBrowser: ObservableObject {
    static let shared = InAppBrowser()
    @Published var active: SafariItem? = nil

    func open(_ url: URL) -> OpenURLAction.Result {
        guard AppPrefs.shared.inAppBrowser,
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https") else {
            return .systemAction
        }
        #if targetEnvironment(macCatalyst)
        return .systemAction
        #else
        active = SafariItem(url: url)
        return .handled
        #endif
    }
}

#if !targetEnvironment(macCatalyst)
struct SafariSheetView: UIViewControllerRepresentable {
    let url: URL
    let tint: UIColor

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let cfg = SFSafariViewController.Configuration()
        cfg.entersReaderIfAvailable = false
        cfg.barCollapsingEnabled = true
        let vc = SFSafariViewController(url: url, configuration: cfg)
        vc.preferredControlTintColor = tint
        vc.dismissButtonStyle = .done
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#endif
