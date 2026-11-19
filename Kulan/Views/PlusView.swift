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
    /// The feature whose page the sheet opened on (a tap on its row).
    @State private var opened: Feature?

    init(asSheet: Bool = false) {
        self.asSheet = asSheet
    }

    /// The contract's fixed feature list, in its order, in plain words.
    fileprivate struct Feature: Identifiable {
        let id: String
        /// An asset name from the app's own icons, or an SF Symbol name when `system`.
        let icon: String
        var system = false
        let title: String
        /// What the feature does, for its page in the feature sheet.
        let detail: String
    }

    /// The app's own icons where it has one (drawn like `SettingsRowLabel`); SF Symbols only for
    /// the features it has no icon for.
    private static let all: [Feature] = [
        .init(id: "badge", icon: "ic_plus_badge", title: "Plus badge next to your name",
              detail: "A star next to your name in chats, lists and your profile, so people know you have Plus."),
        .init(id: "storyExpiry", icon: "ic_clock_outline", title: "Choose how long a story stays",
              detail: "Choose how many hours your story stays up, instead of always one day."),
        .init(id: "appIcons", icon: "app.badge", system: true, title: "Custom app icons",
              detail: "Pick a different Fariin icon for your home screen."),
        .init(id: "morePins", icon: "ic_pin_menu", title: "More pinned chats",
              detail: "Pin more chats to the top of your chat list."),
        .init(id: "profileVisitors", icon: "ic_views", title: "See who visited your profile",
              detail: "See who opened your profile lately, from the eye button at the top of Settings."),
        .init(id: "animatedAvatar", icon: "person.crop.circle", system: true, title: "Animated profile pictures",
              detail: "Use a short video as your profile picture. It plays in chats and on your profile."),
        .init(id: "storyRewatch", icon: "arrow.clockwise", system: true, title: "See when someone watches your story again",
              detail: "In your story's viewers list, a small number shows who came back and how many times."),
        .init(id: "bubbleStyles", icon: "ic_chat_outline", title: "Exclusive chat bubble styles",
              detail: "Give your chat bubbles a look that only Plus members have."),
        .init(id: "sharedWallpaper", icon: "ic_wallpaper", title: "Chat wallpaper both sides see",
              detail: "Set one wallpaper for a chat, and the other person sees it too."),
        .init(id: "sendEffects", icon: "sparkles", system: true, title: "Message send effects",
              detail: "Send a message with a short animation, like hearts or confetti."),
        .init(id: "chatKey", icon: "ic_chat_key", title: "Choose your own Chat Key",
              detail: "Pick your own Chat Key instead of the random 6-digit one Fariin makes for you."),
        .init(id: "gifts", icon: "gift", system: true, title: "Gift Fariin Plus",
              detail: "Give Fariin Plus to a friend from their profile."),
        .init(id: "chatFolders", icon: "folder", system: true, title: "Chat Folders",
              detail: "Sort your chats into folders and switch between them at the top of your chat list."),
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
                            ForEach(shown) { f in
                                Button { opened = f } label: { row(f) }
                                    .tint(.primary)
                            }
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
        // A tap on a feature opens its page in a sheet; a sideways swipe moves to the next one.
        .sheet(item: $opened) { f in
            PlusFeatureSheet(features: shown, start: f.id, store: store,
                             icon: { AnyView(icon($0, size: 50).frame(width: 60, height: 60)) },
                             titleOf: { $0.title }, detailOf: { $0.detail })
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
            // Owner 2026-11-19: no lock; an arrow like the Settings rows, since a tap opens the
            // feature's page in the sheet.
            if on {
                Text("On")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// Drawn the way `SettingsRowLabel` draws its icons; the badge row's star in the Plus colour.
    @ViewBuilder private func icon(_ f: Feature, size: CGFloat = 20) -> some View {
        if f.system {
            Image(systemName: f.icon)
                .font(.system(size: size))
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

/// The feature sheet: one page per feature, swiped sideways like the reference app's premium
/// sheet, with page dots and one button. Nothing is sold here yet, so the button only closes.
private struct PlusFeatureSheet: View {
    let features: [PlusView.Feature]
    let start: String
    let store: PlusStore
    let icon: (PlusView.Feature) -> AnyView
    let titleOf: (PlusView.Feature) -> String
    let detailOf: (PlusView.Feature) -> String
    @State private var page: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(features) { f in
                    VStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .fill(PlusBadgeStyle.color.opacity(0.14))
                            icon(f)
                        }
                        .frame(height: 190)
                        .padding(.horizontal, 20)
                        .padding(.top, 28)
                        Text(titleOf(f))
                            .font(.title3.bold())
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .padding(.top, 8)
                        Text(detailOf(f))
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 28)
                        Spacer(minLength: 0)
                    }
                    .tag(f.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            HStack(spacing: 7) {
                ForEach(features) { f in
                    Circle()
                        .fill(f.id == page ? Color.primary : Color.secondary.opacity(0.35))
                        .frame(width: 7, height: 7)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: page)
            .padding(.bottom, 18)
            .accessibilityHidden(true)

            Button { dismiss() } label: {
                Text(buttonTitle)
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(PlusBadgeStyle.color)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .onAppear { if page.isEmpty { page = start } }
        .presentationDetents([.height(500)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
    }

    private var buttonTitle: String {
        guard let f = features.first(where: { $0.id == page }) else { return "OK" }
        return store.state(f.id) == .on ? "OK" : "Included in Fariin Plus"
    }
}
