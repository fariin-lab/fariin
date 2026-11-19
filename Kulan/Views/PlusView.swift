import SwiftUI

// FARIIN PLUS, THE PAGE (contract v1, stage 1, 2026-11-19). Opened from the Settings row and from a
// tap on someone's Plus badge on their profile; both exist only while `PlusStore.visible`.
//
// It shows what the server says and nothing more: whether this account has Plus and until when,
// and each feature as On or locked. Features the server has switched "off" are not listed at all.
// There is no buy button: purchases come in a later stage, and the page does not pretend otherwise.

struct PlusView: View {
    private var store = PlusStore.shared
    /// Opened as a sheet (a tap on a profile's badge): a Done button closes it. Pushed from
    /// Settings it is false and the normal back button does the job.
    private let asSheet: Bool
    @Environment(\.dismiss) private var dismiss

    init(asSheet: Bool = false) {
        self.asSheet = asSheet
    }

    /// The contract's fixed feature list, in its order, in plain words.
    private struct Feature: Identifiable {
        let id: String
        /// An asset name from the app's own icons, or an SF Symbol name when `system`.
        let icon: String
        var system = false
        let title: String
    }

    /// The app's own icons where it has one (drawn like `SettingsRowLabel`); SF Symbols only for
    /// the features it has no icon for.
    private static let all: [Feature] = [
        .init(id: "badge", icon: "ic_plus_badge", title: "Plus badge next to your name"),
        .init(id: "storyExpiry", icon: "ic_clock_outline", title: "Choose how long a story stays"),
        .init(id: "appIcons", icon: "app.badge", system: true, title: "Custom app icons"),
        .init(id: "morePins", icon: "ic_pin_menu", title: "More pinned chats"),
        .init(id: "profileVisitors", icon: "ic_views", title: "See who visited your profile"),
        .init(id: "animatedAvatar", icon: "person.crop.circle", system: true, title: "Animated profile pictures"),
        .init(id: "storyRewatch", icon: "arrow.clockwise", system: true, title: "See when someone watches your story again"),
        .init(id: "bubbleStyles", icon: "ic_chat_outline", title: "Exclusive chat bubble styles"),
        .init(id: "sharedWallpaper", icon: "ic_wallpaper", title: "Chat wallpaper both sides see"),
        .init(id: "sendEffects", icon: "sparkles", system: true, title: "Message send effects"),
        .init(id: "chatKey", icon: "ic_chat_key", title: "Your own chat key"),
        .init(id: "gifts", icon: "gift", system: true, title: "Gift Fariin Plus"),
    ]

    private var shown: [Feature] {
        Self.all.filter { store.state($0.id) != .off }
    }

    var body: some View {
        Group {
            if store.visible {
                List {
                    Section {
                        header
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                    }
                    if !shown.isEmpty {
                        Section {
                            ForEach(shown) { f in row(f) }
                        } header: {
                            Text("Features").textCase(nil)
                        } footer: {
                            Text("Buying Fariin Plus in the app is coming later.")
                        }
                    }
                }
                .listSectionSpacing(20)
            } else {
                Color(.systemGroupedBackground).ignoresSafeArea()
            }
        }
        .navigationTitle("Fariin Plus")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if asSheet {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // Plus went away for this account while the page was open: so does the page.
        .onChange(of: store.visible) { _, isVisible in
            if !isVisible { dismiss() }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            PlusBadgeImage(size: 72)
                .padding(.top, 12)
            Text("Fariin Plus")
                .font(.title.bold())
            Text(statusLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 6)
    }

    private var statusLine: String {
        if store.isPlus, let until = store.until {
            return "Active until \(until.formatted(date: .long, time: .omitted))"
        }
        return store.isPlus ? "Active" : "Not active"
    }

    /// The Settings row's look (`SettingsRowLabel`): the icon in a 24pt slot, 16pt to the text.
    private func row(_ f: Feature) -> some View {
        let on = store.state(f.id) == .on
        return HStack(spacing: 16) {
            icon(f)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.title).font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                if f.id == "morePins", let n = store.pinnedChats {
                    Text("Up to \(n) pinned chats").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if on {
                Text("On")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "lock.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Locked")
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// Drawn the way `SettingsRowLabel` draws its icons; the badge row's star in the Plus colour.
    @ViewBuilder private func icon(_ f: Feature) -> some View {
        if f.system {
            Image(systemName: f.icon)
                .font(.system(size: 20))
                .foregroundStyle(.primary)
        } else if f.id == "badge" {
            Image(f.icon).renderingMode(.template).resizable().scaledToFit()
                .foregroundStyle(PlusBadgeStyle.color)
        } else {
            Image(f.icon).renderingMode(.template).resizable().scaledToFit()
                .foregroundStyle(.primary)
        }
    }
}
