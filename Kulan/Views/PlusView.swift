import SwiftUI
import StoreKit

// FARIIN PLUS, THE PAGE (contract v1, stage 1, 2026-11-19). Opened from the Settings row and from a
// tap on someone's Plus badge on their profile; both exist only while `PlusStore.visible`.
//
// It shows what the server says and nothing more: whether this account has Plus and until when,
// and each feature as On or locked. Features the server has switched "off" are not listed at all.
// Buying (owner 2026-11-19, App Store subscriptions, PlusPurchases): the plans, the floating
// Subscribe button, Restore Purchases, the renewal terms and the Terms / Privacy links appear ONLY
// while the server's purchases switch is "on" for this account AND it has no Plus yet. Off (the
// default, and while 1.0 is in review) the page sells nothing. Subscribers see no plans and no
// button, as in the reference app; an App Store subscriber gets Manage Subscription instead.
// Page layout (owner 2026-11-20): the reference app's premium page: a big turning star, the plans
// card, a floating capsule button, and the feature list with short titles and a grey line each.

struct PlusView: View {
    private var store = PlusStore.shared
    private var buy = PlusPurchases.shared
    /// The plan picked on the page; yearly unless the person taps monthly.
    @State private var plan = PlusPurchases.yearlyID
    @State private var managing = false
    /// Opened as a sheet (a tap on a profile's badge): a Done button closes it. Pushed from
    /// Settings it is false and the normal back button does the job.
    private let asSheet: Bool
    @Environment(\.dismiss) private var dismiss
    /// The feature whose page the sheet opened on (a tap on its row).
    @State private var opened: Feature?
    /// The page has scrolled past the big "Fariin Plus" title: the bar shows its small title.
    @State private var titleShown = false

    init(asSheet: Bool = false) {
        self.asSheet = asSheet
    }

    /// The contract's fixed feature list, in its order, in plain words.
    fileprivate struct Feature: Identifiable {
        let id: String
        /// An asset name from the app's own icons, or an SF Symbol name when `system`.
        let icon: String
        var system = false
        /// Short, like the reference app's premium list.
        let title: String
        /// The small grey line under the title (morePins puts the real limit in, see `subtitle`).
        let subtitle: String
        /// What the feature does, for its page in the feature sheet.
        let detail: String
    }

    /// The app's own icons where it has one (drawn like `SettingsRowLabel`); SF Symbols only for
    /// the features it has no icon for. Every sentence matches what the feature really does.
    private static let all: [Feature] = [
        .init(id: "badge", icon: "ic_plus_badge", title: "Plus Badge",
              subtitle: "A star next to your name in chats, lists and your profile.",
              detail: "A star next to your name in chats, lists and your profile, so people know you have Plus."),
        .init(id: "storyExpiry", icon: "ic_clock_outline", title: "Story Length",
              subtitle: "Keep a story up for 6, 12, 24 or 48 hours.",
              detail: "Choose how many hours your story stays up: 6, 12, 24 or 48, instead of always one day."),
        .init(id: "appIcons", icon: "app.badge", system: true, title: "App Icons",
              subtitle: "Pick a different Fariin icon for your home screen.",
              detail: "Pick one of the Plus icons for Fariin on your home screen."),
        .init(id: "morePins", icon: "ic_pin_menu", title: "More Pinned Chats",
              subtitle: "Pin more chats to the top of your chat list.",
              detail: "Pin more chats to the top of your chat list."),
        .init(id: "profileVisitors", icon: "ic_views", title: "Profile Visitors",
              subtitle: "See who looked at your profile in the last 30 days.",
              detail: "See who opened your profile in the last 30 days, from the eye button at the top of Settings."),
        .init(id: "animatedAvatar", icon: "person.crop.circle", system: true, title: "Animated Profile Picture",
              subtitle: "Use a short video as your profile picture.",
              detail: "Use a short video as your profile picture. It plays in chats and on your profile."),
        .init(id: "storyRewatch", icon: "arrow.clockwise", system: true, title: "Story Rewatches",
              subtitle: "See when someone watches your story again.",
              detail: "In your story's viewers list, a small number shows who came back and how many times."),
        .init(id: "bubbleStyles", icon: "ic_chat_outline", title: "Bubble Styles",
              subtitle: "Exclusive colours for your bubbles in one-to-one chats.",
              detail: "Give your chat bubbles a colour only Plus members have. The other person sees it too."),
        .init(id: "sharedWallpaper", icon: "ic_wallpaper", title: "Shared Wallpaper",
              subtitle: "Set a chat wallpaper both of you see.",
              detail: "Set one wallpaper for a chat, and the other person sees it too."),
        .init(id: "sendEffects", icon: "sparkles", system: true, title: "Send Effects",
              subtitle: "Send messages with hearts, confetti, balloons or sparkles.",
              detail: "Send a message with a short animation: hearts, confetti, balloons or sparkles."),
        .init(id: "chatKey", icon: "ic_chat_key", title: "Own Chat Key",
              subtitle: "Choose your own Chat Key instead of a random one.",
              detail: "Pick your own Chat Key instead of the random 6-digit one Fariin makes for you."),
        .init(id: "gifts", icon: "gift", system: true, title: "Gift Plus",
              subtitle: "Give Fariin Plus to a friend.",
              detail: "Give Fariin Plus to a friend from their profile."),
        .init(id: "chatFolders", icon: "folder", system: true, title: "Chat Folders",
              subtitle: "Sort chats into folders at the top of your list.",
              detail: "Sort your chats into folders and switch between them at the top of your chat list."),
    ]

    private var shown: [Feature] {
        Self.all.filter { store.state($0.id) != .off }
    }

    /// The grey line under a feature's title, with the real pinned-chat limit when there is one.
    private func subtitle(_ f: Feature) -> String {
        if f.id == "morePins", let n = store.pinnedChats {
            return "Pin up to \(n) chats at the top of your chat list."
        }
        return f.subtitle
    }

    // MARK: - Who sees what

    /// This account has Plus now (any source), or a store subscription whose end is still ahead.
    private var subscribed: Bool {
        if store.isPlus { return true }
        guard let end = store.subscription?.until else { return false }
        return end > Date()
    }

    /// The plans and the Subscribe button: only while the server sells to this account and it has
    /// no Plus yet.
    private var selling: Bool { store.purchasesOn && !subscribed }

    var body: some View {
        Group {
            if store.visible {
                List {
                    Section {
                        PlusPageHeader(status: statusLine, blurb: subscribed ? nil
                                       : "Unlock exclusive features and support Fariin with Fariin Plus.")
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                    }
                    if selling { plansSection }
                    manageSection
                    if !shown.isEmpty {
                        Section {
                            ForEach(shown) { f in
                                Button { opened = f } label: { row(f) }
                                    .tint(.primary)
                            }
                        } header: {
                            Text("What's Included").textCase(nil)
                        } footer: {
                            if !store.purchasesOn && !subscribed {
                                Text("Buying Fariin Plus in the app is coming later.")
                            }
                        }
                    }
                    if selling { restoreSection }
                }
                .listSectionSpacing(20)
                // The bar's title fades in only once the header's big title has scrolled under it.
                .onScrollGeometryChange(for: Bool.self) { geo in
                    geo.contentOffset.y + geo.contentInsets.top > PlusPageHeader.titleBottom
                } action: { _, past in
                    withAnimation(.easeInOut(duration: 0.2)) { titleShown = past }
                }
                // The floating Subscribe button: the list keeps a bottom inset so its last rows
                // scroll up above the button instead of staying hidden under it.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if selling, selected != nil { subscribeButton }
                }
            } else {
                Color(.systemGroupedBackground).ignoresSafeArea()
            }
        }
        .navigationTitle("Fariin Plus")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("Fariin Plus")
                    .font(.headline)
                    .opacity(titleShown || !store.visible ? 1 : 0)
                    .accessibilityHidden(!(titleShown || !store.visible))
            }
            .sharedBackgroundVisibility(.hidden)
            if asSheet {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // A tap on a feature opens its page in a sheet; a sideways swipe moves to the next one.
        .sheet(item: $opened) { f in
            PlusFeatureSheet(features: shown, start: f.id, store: store)
        }
        // Plus went away for this account while the page was open: so does the page.
        .onChange(of: store.visible) { _, isVisible in
            if !isVisible { dismiss() }
        }
        // The plans load only once the server has opened payments to this account.
        .task(id: store.purchasesOn) {
            // Load (again) while the list is empty: one failed load (offline, a store hiccup) must
            // not leave the page on "not available" for the rest of the session.
            var tries = 0
            while store.purchasesOn, buy.products.isEmpty, tries < 4, !Task.isCancelled {
                if tries > 0 { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                guard !Task.isCancelled else { break }
                await buy.loadProducts()
                tries += 1
            }
        }
        .manageSubscriptionsSheet(isPresented: $managing)
        .onChange(of: managing) { _, open in
            if !open { store.refresh() }
        }
        .alert("Fariin Plus", isPresented: Binding(
            get: { buy.notice != nil },
            set: { if !$0 { buy.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(buy.notice ?? "")
        }
    }

    // MARK: - Buying (only while `selling`)

    /// The plan the Subscribe button buys: the picked one (yearly by default), else the first the
    /// store has.
    private var selected: Product? {
        buy.products.first { $0.id == plan } ?? buy.products.first
    }

    /// The plans card: Annual (with its saving) and Monthly, prices straight from the App Store.
    private var plansSection: some View {
        Section {
            if buy.products.isEmpty {
                HStack {
                    Spacer()
                    if buy.loaded {
                        Text("Subscriptions are not available right now.")
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
            } else {
                // The longest plan first, as the reference app lists them.
                ForEach(buy.products.sorted { months($0) > months($1) }, id: \.id) { p in
                    Button { plan = p.id } label: { planRow(p) }
                        .tint(.primary)
                        .disabled(buy.busy)
                }
            }
        }
    }

    /// A paid store subscription that is still running (its own end ahead). Plus from a gift or a
    /// grant keeps `subscribed` true while an old, expired store record may still be sent along.
    private var paidRunning: Bool {
        guard let s = store.subscription else { return false }
        guard let end = s.until else { return store.isPlus }
        return end > Date()
    }

    /// Subscribers: Manage Subscription for an App Store one; a word about Google Play for a Play one.
    @ViewBuilder private var manageSection: some View {
        if paidRunning, store.subscription?.source == "appstore" {
            Section {
                Button("Manage Subscription") { managing = true }
            } footer: {
                if let words = renewWarning { Text(words) }
            }
        } else if paidRunning, store.subscription?.source == "play" {
            Section {
                Text("Your Fariin Plus subscription is managed in Google Play on your Android phone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Restore Purchases and the words the App Store asks for, at the end of the list.
    private var restoreSection: some View {
        Section {
            Button("Restore Purchases") { Task { await buy.restore() } }
                .frame(maxWidth: .infinity)
                .disabled(buy.busy)
                .listRowBackground(Color.clear)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Payment is charged to your Apple Account when you confirm. The subscription renews automatically at the same price and for the same period unless you turn it off at least 24 hours before the current period ends. You can manage or cancel it any time in your App Store account settings.")
                Text("[Terms of Use](https://fariin.com/terms) and [Privacy Policy](https://fariin.com/privacy)")
            }
        }
    }

    /// The capsule pinned over the bottom of the list, filled with the Plus blue.
    private var subscribeButton: some View {
        Button {
            guard let p = selected else { return }
            Task { await buy.purchase(p) }
        } label: {
            ZStack {
                Text(subscribeTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .opacity(buy.busy ? 0 : 1)
                if buy.busy { ProgressView().tint(.white) }
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(PlusBadgeStyle.color, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PlusPressStyle())
        .disabled(buy.busy)
        .shadow(color: PlusBadgeStyle.color.opacity(0.35), radius: 12, y: 4)
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .accessibilityLabel(buy.busy ? "Subscribing" : subscribeTitle)
    }

    private var subscribeTitle: String {
        guard let p = selected else { return "Subscribe" }
        let unit = months(p) >= 12 ? "year" : "month"
        return "Subscribe for \(p.displayPrice) / \(unit)"
    }

    /// Footer words under Manage Subscription, only when there is something to warn about.
    private var renewWarning: String? {
        guard let end = store.subscription?.until ?? store.until else { return nil }
        let day = end.formatted(date: .long, time: .omitted)
        if store.subscription?.status == "grace" {
            return "There is a problem with your payment. Update it in your App Store account settings before \(day) to keep Fariin Plus."
        }
        if store.subscription?.autoRenew == false { return "Your subscription ends on \(day) and will not renew." }
        return nil
    }

    /// The plan's length in months, from the period the App Store sells (never assumed from the id).
    private func months(_ p: Product) -> Int {
        guard let period = p.subscription?.subscriptionPeriod else { return 0 }
        switch period.unit {
        case .year: return period.value * 12
        case .month: return period.value
        default: return 0
        }
    }

    private func planRow(_ p: Product) -> some View {
        let on = selected?.id == p.id
        let n = months(p)
        let yearly = n >= 12
        return HStack(spacing: 12) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22))
                .foregroundStyle(on ? PlusBadgeStyle.color : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(yearly ? "Annual" : "Monthly")
                        .font(.body)
                    if let save = saving(p) {
                        Text("-\(save)%")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PlusBadgeStyle.color, in: Capsule())
                    }
                }
                if yearly {
                    Text("\(n) months · \(p.displayPrice)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Text("\(perMonth(p))/month")
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// The price of one month: the store's own price for a monthly plan, a longer plan's price
    /// spread over its months, in the store's own currency format.
    private func perMonth(_ p: Product) -> String {
        let n = months(p)
        guard n > 1 else { return p.displayPrice }
        return (p.price / Decimal(n)).formatted(p.priceFormatStyle)
    }

    /// The yearly plan's saving against paying monthly for as long, in the store's own prices.
    private func saving(_ p: Product) -> Int? {
        let n = months(p)
        guard n >= 12,
              let m = buy.products.first(where: { months($0) == 1 }) else { return nil }
        let full: Decimal = m.price * Decimal(n)
        guard full > 0, p.price < full else { return nil }
        let pct: Decimal = (full - p.price) / full * 100
        let whole = NSDecimalNumber(decimal: pct).intValue
        return whole >= 5 ? whole : nil
    }

    // MARK: - Header and rows

    private var statusLine: String {
        guard subscribed else { return "Not active" }
        let sub = store.subscription
        if sub?.autoRenew == true, sub?.status != "grace", let end = sub?.until ?? store.until {
            return "Renews \(end.formatted(date: .long, time: .omitted))"
        }
        if let end = store.until ?? sub?.until {
            return "Active until \(end.formatted(date: .long, time: .omitted))"
        }
        return "Active"
    }

    /// The Settings row's look (`SettingsRowLabel`): the icon in a 24pt slot, 16pt to the text,
    /// a short title and a small grey line under it.
    private func row(_ f: Feature) -> some View {
        let on = store.state(f.id) == .on
        return HStack(spacing: 16) {
            icon(f)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.title)
                    .font(.system(size: 17))
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle(f))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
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

/// A light press: the button shrinks a little under the finger.
private struct PlusPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// The page's top: the 3D star with its glow, the title, the status line and, for someone
/// without Plus, one line on what it is. The words rise and fade in once.
/// The star has its own frame above the title (nothing overlaps it, no 3D transform on a SwiftUI
/// layer that could draw over the words), so the title is never cut off.
private struct PlusPageHeader: View {
    static let artHeight: CGFloat = 236
    static let topPadding: CGFloat = 4
    /// Roughly where the big title ends, from the top of the list: the bar title shows after it.
    static let titleBottom: CGFloat = topPadding + artHeight + 40
    let status: String
    let blurb: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        VStack(spacing: 0) {
            PlusHeaderArt(height: Self.artHeight)
            VStack(spacing: 6) {
                Text("Fariin Plus")
                    .font(.title.bold())
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let blurb {
                    Text(blurb)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared || reduceMotion ? 0 : 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Self.topPadding)
        .padding(.bottom, 8)
        .onAppear {
            guard !appeared else { return }
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .easeOut(duration: 0.5).delay(0.1)) {
                appeared = true
            }
        }
    }
}

/// The feature sheet: one page per feature, swiped sideways like the reference app's premium
/// sheet, each with a live preview of the feature, page dots and one button. A normal system sheet
/// (system corners, drag indicator); the button only closes it, the page below does the buying.
private struct PlusFeatureSheet: View {
    let features: [PlusView.Feature]
    let start: String
    let store: PlusStore
    @State private var page: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(features) { f in
                    VStack(spacing: 14) {
                        PlusFeaturePreview(id: f.id, pins: store.pinnedChats)
                            .frame(maxWidth: .infinity)
                            .frame(height: 190)
                            .background(PlusBadgeStyle.color.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .padding(.horizontal, 16)
                            .padding(.top, 28)
                        Text(f.title)
                            .font(.title3.bold())
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .padding(.top, 8)
                        Text(f.detail)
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

            // The system's prominent Liquid Glass button in the Plus blue, standard 50pt.
            Button { dismiss() } label: {
                Text(buttonTitle)
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 36)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(PlusBadgeStyle.color)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .onAppear { if page.isEmpty { page = start } }
        .presentationDetents([.height(500)])
        .presentationDragIndicator(.visible)
    }

    private var buttonTitle: String {
        guard let f = features.first(where: { $0.id == page }) else { return "OK" }
        if store.state(f.id) == .on { return "OK" }
        return store.purchasesOn && !store.isPlus ? "Get Fariin Plus" : "Included in Fariin Plus"
    }
}
