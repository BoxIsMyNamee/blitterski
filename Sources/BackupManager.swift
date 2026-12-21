import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Full on-device snapshot of Blitterski accounts, API keys, feeds, bookmarks, and preferences.
struct BlitterskiBackup: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()

    // Credentials & API keys
    var xCredentials: XCredentials?
    var bskySession: BskySession?
    var bskyAvatarURL: String?
    var geminiApiKey: String?

    // Feeds
    var feedsShown: [FeedDef]?
    var feedsExtra: [FeedDef]?
    var feedsNames: [String: String]?
    var feedsCombined: [String]?

    // Appearance & video
    var accentHex: String?
    var videoMuted: Bool?
    var videoVolume: Float?
    var videoCaptions: Bool?

    // Saved content & history
    var bookmarks: [Post]?
    var recentSearches: [String]?
    var hiddenPostIDs: [String]?

    // Local notifications & app preferences
    var localNotifications: LocalNotifSettings?
    var appPrefs: AppPrefsBackup?
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let d = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = d
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
enum BackupManager {
    static func createBackup(store: FeedStore, config: FeedConfig, theme: Theme) async -> BlitterskiBackup {
        let xCreds = await XSession.exportCredentials()
        let bskySession = await store.bsky.currentSession()
        let gemini = Translator.shared.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        return BlitterskiBackup(
            version: 1,
            exportedAt: Date(),
            xCredentials: xCreds,
            bskySession: bskySession,
            bskyAvatarURL: store.bskyAvatarURL?.absoluteString,
            geminiApiKey: gemini.isEmpty ? nil : gemini,
            feedsShown: config.shown,
            feedsExtra: config.extra,
            feedsNames: config.names,
            feedsCombined: Array(config.combined),
            accentHex: theme.hex,
            videoMuted: VideoPrefs.shared.muted,
            videoVolume: VideoPrefs.shared.volume,
            videoCaptions: VideoPrefs.shared.captionsEnabled,
            bookmarks: store.bookmarks,
            recentSearches: store.recentSearches,
            hiddenPostIDs: FeedStore.exportHiddenPostIDs(),
            localNotifications: LocalNotificationManager.shared.exportSettings(),
            appPrefs: AppPrefsBackup(
                mutedWords: AppPrefs.shared.mutedWords,
                inAppBrowser: AppPrefs.shared.inAppBrowser,
                postFontScale: AppPrefs.shared.postFontScale,
                compactMode: AppPrefs.shared.compactMode,
                combinedMinLikes: AppPrefs.shared.combinedMinLikes
            )
        )
    }

    static func encode(_ backup: BlitterskiBackup) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(backup)
    }

    static func decode(_ data: Data) throws -> BlitterskiBackup {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(BlitterskiBackup.self, from: data)
    }

    static func defaultFilename() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return "Blitterski-Backup-\(f.string(from: Date()))"
    }

    static func summary(_ b: BlitterskiBackup) -> String {
        var parts: [String] = []
        if b.xCredentials != nil {
            parts.append("Twitter login")
        }
        if let s = b.bskySession {
            parts.append("Bluesky (@\(s.handle))")
        }
        if let k = b.geminiApiKey, !k.isEmpty {
            parts.append("Gemini API key")
        }
        if let feeds = b.feedsShown {
            parts.append("\(feeds.count) feed tab\(feeds.count == 1 ? "" : "s")")
        }
        if let bm = b.bookmarks, !bm.isEmpty {
            parts.append("\(bm.count) bookmark\(bm.count == 1 ? "" : "s")")
        }
        parts.append("theme & preferences")
        return parts.joined(separator: ", ")
    }

    static func restore(
        _ backup: BlitterskiBackup,
        store: FeedStore,
        config: FeedConfig,
        theme: Theme
    ) async {
        // Accounts & cookies
        await store.applyRestoredAccounts(
            xCreds: backup.xCredentials,
            bskySession: backup.bskySession,
            bskyAvatarURL: backup.bskyAvatarURL
        )

        // Gemini API key
        if let key = backup.geminiApiKey {
            Translator.shared.apiKey = key
        } else {
            Translator.shared.apiKey = ""
        }

        // Feeds configuration
        if let extra = backup.feedsExtra {
            config.extra = extra
        }
        if let names = backup.feedsNames {
            config.names = names
        }
        if let combined = backup.feedsCombined {
            config.combined = Set(combined)
        }
        if let shown = backup.feedsShown, !shown.isEmpty {
            config.shown = shown
        }

        // Appearance
        if let hex = backup.accentHex, !hex.isEmpty {
            theme.hex = hex
        }

        // Video preferences
        if let vol = backup.videoVolume {
            VideoPrefs.shared.volume = min(max(vol, 0), 1)
        }
        if let muted = backup.videoMuted {
            VideoPrefs.shared.muted = muted
        }
        if let captions = backup.videoCaptions {
            VideoPrefs.shared.captionsEnabled = captions
        }

        // Bookmarks, recent searches, hidden posts
        if let bookmarks = backup.bookmarks {
            store.restoreBookmarks(bookmarks)
        }
        if let searches = backup.recentSearches {
            store.recentSearches = searches
        }
        if let hidden = backup.hiddenPostIDs {
            FeedStore.restoreHiddenPostIDs(hidden)
        }

        // Local notifications
        if let notifSettings = backup.localNotifications {
            await LocalNotificationManager.shared.restoreSettings(notifSettings, bsky: store.bsky)
        }

        // App preferences (muted words, in-app browser, text size, compact mode, combined like threshold)
        if let p = backup.appPrefs {
            if let mw = p.mutedWords { AppPrefs.shared.mutedWords = mw }
            if let ib = p.inAppBrowser { AppPrefs.shared.inAppBrowser = ib }
            if let fs = p.postFontScale { AppPrefs.shared.postFontScale = min(max(fs, 0.85), 1.35) }
            if let cm = p.compactMode { AppPrefs.shared.compactMode = cm }
            if let ml = p.combinedMinLikes { AppPrefs.shared.combinedMinLikes = max(0, ml) }
        }

        store.toast = "Backup restored!"
    }
}
