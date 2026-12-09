#if targetEnvironment(macCatalyst)
import SwiftUI

/// Desktop macOS shell modeled after Bluesky / Twitter web:
/// centered 600pt feed column with vertical hairlines, left navigation sidebar + New Post button,
/// optional right sidebar with quick feed switcher, and generous horizontal cushion on both sides.
struct MacDesktopRoot: View {
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @ObservedObject private var updater = MacUpdater.shared

    private let tabs: [(icon: String, activeIcon: String, title: String)] = [
        ("house", "house.fill", "Home"),
        ("magnifyingglass", "magnifyingglass", "Search"),
        ("bell", "bell.fill", "Alerts"),
        ("person.crop.circle", "person.crop.circle.fill", "Profile"),
        ("gearshape", "gearshape.fill", "Settings"),
    ]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let showRightRail = w >= 1140
            let compactLeft = w < 900
            let leftWidth: CGFloat = compactLeft ? 68 : 220
            let rightWidth: CGFloat = showRightRail ? 240 : 0
            let centerWidth: CGFloat = min(640, max(400, w - leftWidth - rightWidth - 32))

            HStack(alignment: .top, spacing: 0) {
                cushionZone

                leftSidebar(compact: compactLeft)
                    .frame(width: leftWidth)
                    .onHover { MacSwipeBus.shared.setPointerInCushion($0) }

                // Center feed column with subtle left/right borders just like Bluesky & Twitter web.
                ZStack {
                    page(0) { HomeView(openSettings: { nav.tab = 4 }) }
                    page(1) { SearchView() }
                    page(2) { NotificationsView() }
                    page(3) { MyProfileView(openSettings: { nav.tab = 4 }) }
                    page(4) { SettingsView() }
                }
                .frame(width: centerWidth)
                .frame(maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .top)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.09)).frame(width: 1)
                }
                .overlay(alignment: .trailing) {
                    Rectangle().fill(Color.primary.opacity(0.09)).frame(width: 1)
                }

                if showRightRail {
                    rightSidebar
                        .frame(width: rightWidth)
                        .onHover { MacSwipeBus.shared.setPointerInCushion($0) }
                }

                cushionZone
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
        }
        .onAppear {
            nav.bottomInset = 24
        }
        .task {
            await updater.checkForUpdate(silent: true)
        }
    }

    private var cushionZone: some View {
        Color.clear
            .frame(minWidth: 16, maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { MacSwipeBus.shared.setPointerInCushion($0) }
    }

    private func page<V: View>(_ i: Int, @ViewBuilder _ v: () -> V) -> some View {
        v().opacity(nav.tab == i ? 1 : 0).allowsHitTesting(nav.tab == i)
    }

    // MARK: - Left sidebar (Bluesky-style nav + New Post button)

    private func leftSidebar(compact: Bool) -> some View {
        VStack(alignment: compact ? .center : .leading, spacing: 6) {
            Button {
                if nav.tab == 3 {
                    nav.triggerScrollToTop()
                } else {
                    nav.tab = 3
                }
            } label: {
                Group {
                    if let url = store.bskyAvatarURL {
                        Avatar(url: url, size: 36)
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(theme.accent)
                    }
                }
                .padding(.horizontal, compact ? 0 : 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 6)

            ForEach(Array(tabs.enumerated()), id: \.offset) { i, t in
                MacSidebarButton(
                    icon: nav.tab == i ? t.activeIcon : t.icon,
                    title: t.title,
                    active: nav.tab == i,
                    compact: compact,
                    accent: theme.accent
                ) {
                    if nav.tab == i {
                        nav.triggerScrollToTop()
                    } else {
                        nav.tab = i
                    }
                }
            }

            Button { nav.showCompose = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15, weight: .semibold))
                    if !compact {
                        Text("New post")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: compact ? 44 : .infinity)
                .frame(height: compact ? 44 : 40)
                .background(theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 14)
            .padding(.horizontal, compact ? 0 : 8)

            Spacer()

            if let ver = updater.availableVersion {
                Button {
                    Task { await updater.downloadAndInstallLatest() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 14))
                        if !compact {
                            Text("Update \(ver)")
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(theme.accent)
                    .padding(.horizontal, compact ? 10 : 12)
                    .padding(.vertical, 8)
                    .background(theme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, compact ? 0 : 8)
                .padding(.bottom, 12)
            }
        }
        .padding(.top, 18)
        .padding(.trailing, compact ? 8 : 16)
        .padding(.leading, compact ? 8 : 8)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Right sidebar (Bluesky-style quick feed switcher)

    private var rightSidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !config.shown.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Feeds")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)

                    ForEach(config.shown) { f in
                        let on = nav.tab == 0 && nav.feed == f.id
                        MacFeedRailRow(
                            title: config.title(f),
                            icon: feedIcon(f),
                            active: on,
                            accent: theme.accent
                        ) {
                            if nav.tab != 0 { nav.tab = 0 }
                            if nav.feed == f.id {
                                nav.triggerScrollToTop()
                            } else {
                                nav.feed = f.id
                            }
                        }
                    }
                }
            }

            Divider()
                .padding(.horizontal, 8)

            Button {
                if let f = config.shown.first(where: { $0.id == nav.feed }) {
                    Task { await store.refresh(f) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                    Text("Refresh feed")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text("⌘R")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .buttonStyle(.plain)

            Text("Tip: 3-finger swipe left on any post to like.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)

            Spacer()
        }
        .padding(.top, 20)
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func feedIcon(_ f: FeedDef) -> String {
        switch f.kind {
        case .combined: return "sparkles"
        case .xForYou: return "flame"
        case .xFollowing: return "person.2"
        case .bskyTimeline: return "cloud"
        case .bskyGenerator: return "number"
        }
    }
}

private struct MacSidebarButton: View {
    let icon: String
    let title: String
    let active: Bool
    let compact: Bool
    let accent: Color
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: active ? .semibold : .regular))
                    .frame(width: 24)
                if !compact {
                    Text(title)
                        .font(.system(size: 17, weight: active ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .foregroundStyle(active ? accent : Color.primary)
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(hovered ? Color.primary.opacity(0.07) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct MacFeedRailRow: View {
    let title: String
    let icon: String
    let active: Bool
    let accent: Color
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(active ? accent : .secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 14, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(active ? accent.opacity(0.12) : (hovered ? Color.primary.opacity(0.06) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// Top feed tab bar inside the centered Home column on macOS (like Twitter / Bluesky web),
/// with a full-width top strip that scrolls all the way back to the top of the feed on click.
struct MacFeedTabBar: View {
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @State private var topHovered = false

    var body: some View {
        VStack(spacing: 0) {
            Button {
                nav.triggerScrollToTop()
            } label: {
                ZStack {
                    (topHovered ? Color.primary.opacity(0.08) : Color.clear)
                    if topHovered {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .contentShape(Rectangle())
                .animation(.easeInOut(duration: 0.15), value: topHovered)
            }
            .buttonStyle(.plain)
            .onHover { topHovered = $0 }

            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(config.shown) { f in
                                let on = nav.feed == f.id
                                Button {
                                    if on {
                                        nav.triggerScrollToTop()
                                    } else {
                                        nav.feed = f.id
                                    }
                                } label: {
                                    VStack(spacing: 0) {
                                        Text(config.title(f))
                                            .font(.system(size: 14, weight: on ? .semibold : .medium))
                                            .foregroundStyle(on ? Color.primary : Color.secondary)
                                            .lineLimit(1)
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 12)
                                        Capsule()
                                            .fill(on ? theme.accent : Color.clear)
                                            .frame(height: 3)
                                            .padding(.horizontal, 14)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(f.id)
                            }
                        }
                    }
                    .onChange(of: nav.feed) { id in
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }

                Button {
                    if let f = config.shown.first(where: { $0.id == nav.feed }) {
                        Task { await store.refresh(f) }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
            }
            .background(Color(.systemBackground))
            .overlay(alignment: .bottom) {
                Divider()
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Settings section on macOS for 1-click GitHub Release updates and local `.zip` updates.
struct MacUpdatesSection: View {
    @ObservedObject private var updater = MacUpdater.shared

    var body: some View {
        Section {
            HStack {
                Label("Version", systemImage: "app.badge")
                Spacer()
                Text("v\(updater.currentVersion)")
                    .foregroundStyle(.secondary)
            }

            if let ver = updater.availableVersion {
                Button {
                    Task { await updater.downloadAndInstallLatest() }
                } label: {
                    Label("Download & Install \(ver)", systemImage: "arrow.down.circle.fill")
                }
                .disabled(updater.isBusy)
            } else {
                Button {
                    Task { await updater.checkForUpdate(silent: false) }
                } label: {
                    Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(updater.isBusy)
            }

            Button {
                updater.installFromLocalZip()
            } label: {
                Label("Install Update from .zip…", systemImage: "doc.zipper")
            }
            .disabled(updater.isBusy)

            if let status = updater.status {
                HStack(spacing: 8) {
                    if updater.isBusy { ProgressView().controlSize(.small) }
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = updater.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("Install a downloaded Blitterski-macOS.zip directly, or check GitHub Releases to update and relaunch in place.")
        }
    }
}
#endif
