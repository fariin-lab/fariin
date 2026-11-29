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
// Page layout (owner 2026-11-20): the reference app's premium page: a compact Plus star, the plans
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The feature whose page the sheet opened on (a tap on its row).
    @State private var opened: Feature?
    /// The page has scrolled past the big "Fariin Plus" title: the bar shows its small title.
    @State private var titleShown = false
    /// Subscribe tapped while payments are closed to this account.
    @State private var notOnSale = false
    /// A Subscribe tap is loading the plans again after a failed load.
    @State private var reloadingPlans = false
    /// Bubble Styles is on for this account: its row opens the Bubble Styles page instead.
    @State private var bubblePage = false
    /// Offers (owner 2026-11-29): StoreKit's terms for the server's offer, by product id. Empty
    /// when there is no offer or StoreKit does not back it (not eligible, no such offer).
    @State private var offerTerms: [String: PlusPurchases.OfferTerms] = [:]
    /// The person picked a plan themselves: an offer no longer moves the selection.
    @State private var planPicked = false
    /// Bumped when the offer's end passes, so the page drops it at that very second.
    @State private var offerClock = 0
    /// Offer codes: the App Store's own redeem sheet.
    @State private var redeeming = false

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

    /// One feature's title and words, for the locked-feature sheet (`PlusGateSheet`). nil for an id
    /// the list does not know.
    static func featureText(_ id: String) -> (title: String, detail: String)? {
        all.first { $0.id == id }.map { (title: $0.title, detail: $0.detail) }
    }

    /// The app's own icons where it has one (drawn like `SettingsRowLabel`); SF Symbols only for
    /// the features it has no icon for. Every sentence matches what the feature really does.
    private static let all: [Feature] = [
        .init(id: "badge", icon: "ic_plus_badge", title: "Plus Badge",
              subtitle: "A star next to your name in chats, lists and your profile.",
              detail: "A star next to your name in chats, lists and your profile, so people know you have Plus."),
        .init(id: "storyExpiry", icon: "ic_clock_outline", title: "Story Length",
              subtitle: "Keep a story up for 6, 12, 24 or 48 hours.",
              detail: "Pick how long your story stays up: 6, 12, 24 or 48 hours. Without Plus, stories stay 24 hours."),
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
        // Owner 2026-11-20: the Plus bubble feature is the PICTURE bubbles now (server id
        // "pictureBubbles"); the three exclusive gradients ("bubbleStyles") are off on the server.
        .init(id: "pictureBubbles", icon: "ic_chat_outline", title: "Bubble Styles",
              subtitle: "Picture bubbles like Anime, Gen Z and Cute for your chats.",
              detail: "Dress your messages in picture bubbles from the Anime, Gen Z, Cute, Careers, Sport and Everyday packs. The other person sees them too."),
        .init(id: "sharedWallpaper", icon: "ic_wallpaper", title: "Shared Wallpaper",
              subtitle: "Set a chat wallpaper both of you see.",
              detail: "Pick a wallpaper and tap Set for Both: the chat changes for you and for them, and you both see a note that it changed."),
        .init(id: "sendEffects", icon: "ic_send_effect", title: "Send Effects",
              subtitle: "Send messages with hearts, confetti, balloons or fireworks.",
              detail: "Send a message with a short animation: hearts, confetti, balloons or fireworks."),
        .init(id: "chatKey", icon: "ic_chat_key", title: "Own Chat Key",
              subtitle: "Choose your own Chat Key instead of a random one.",
              detail: "Pick your own Chat Key instead of the random 6-digit one Fariin makes for you."),
        .init(id: "gifts", icon: "gift", system: true, title: "Gift Plus",
              subtitle: "Give Fariin Plus to a friend.",
              detail: "Give Fariin Plus to a friend from their profile."),
        .init(id: "chatFolders", icon: "folder", system: true, title: "Tabs",
              subtitle: "Sort chats into tabs at the top of your list.",
              detail: "Sort your chats into tabs and switch between them at the top of your chat list."),
        // Owner 2026-11-28: "channels, to use wallpaper, make it premium".
        .init(id: "channelWallpaper", icon: "ic_wallpaper", title: "Channel Wallpaper",
              subtitle: "Give your channel a wallpaper every follower sees.",
              detail: "Pick a wallpaper for a channel you run. Everyone who follows the channel sees it behind the posts."),
        // 2026-11-29: only SENDING one is Plus; anyone can scratch one they get.
        .init(id: "scratchCard", icon: "hand.draw", system: true, title: "Scratch Card",
              subtitle: "Send a photo under a scratch-off cover.",
              detail: "Pick a cover for a photo before you send it. Your friend rubs it away with a finger to see the photo. Anyone can scratch one, with or without Plus."),
        // Tag Search left this list 2026-11-28 (owner: "Tag search hashtag is Free not premium"):
        // it is free for everyone (`TagPosts.tapsOpen`), so the Plus page must not sell it.
    ]

    private var shown: [Feature] {
        Self.all.filter { store.state($0.id) != .off }
    }

    /// The grey line under a feature's title, with the real pinned-chat limit when there is one.
    private func subtitle(_ f: Feature) -> String {
        if f.id == "morePins", let n = store.plusPinLimit {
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
                    // The list's own top gap before its first section came on top of the bar's
                    // height, leaving a big empty band over the star (owner 2026-11-20): take it away.
                    .listSectionSpacing(0)
                    if let o = liveOffer, o.kind == "code" || bannerTerms != nil {
                        Section {
                            PlusOfferBanner(endsAt: o.endsAt,
                                            terms: o.kind == "code" ? nil : bannerTerms?.terms,
                                            plan: o.kind == "code" ? nil : bannerTerms?.plan,
                                            onRedeem: o.kind == "code" ? { redeeming = true } : nil)
                        }
                    }
                    if selling { plansSection }
                    manageSection
                    if !shown.isEmpty {
                        Section {
                            ForEach(shown) { f in
                                Button {
                                    if f.id == "pictureBubbles", store.state(f.id) == .on {
                                        bubblePage = true
                                    } else {
                                        opened = f
                                    }
                                } label: { row(f) }
                                    .tint(.primary)
                            }
                        } header: {
                            Text("What's Included").textCase(nil)
                        } footer: {
                        }
                    }
                    aboutSection
                    if selling { restoreSection }
                }
                .listSectionSpacing(20)
                .contentMargins(.top, 0, for: .scrollContent)
                // The bar's title fades in only once the header's big title has scrolled under it.
                .onScrollGeometryChange(for: Bool.self) { geo in
                    geo.contentOffset.y + geo.contentInsets.top > PlusPageHeader.titleBottom
                } action: { _, past in
                    withAnimation(.easeInOut(duration: 0.2)) { titleShown = past }
                }
                // The floating Subscribe button: the list keeps a bottom inset so its last rows
                // scroll up above the button instead of staying hidden under it.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    // Owner 2026-11-20: the Subscribe button is always there for someone without Plus.
                    // While payments are off a tap says so; while the plans load it waits.
                    if !subscribed {
                        subscribeButton
                            .transition(reduceMotion ? AnyTransition.opacity
                                        : AnyTransition.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                // Both arrive from the App Store / the server after the page is up: the plans
                // (spinner row -> two plan rows, the button's spinner -> its price), and Plus itself
                // after a purchase or restore (plans and Restore go, Manage comes, the button slides
                // away). Each settles smoothly instead of the page rearranging in one frame. Neither
                // value changes on scroll or on the first frame.
                .animation(.smooth(duration: 0.25), value: buy.products.count)
                .animation(.smooth(duration: 0.3), value: subscribed)
                .alert("Not Available Yet", isPresented: $notOnSale) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("Buying Fariin Plus in the app is coming soon.")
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
            PlusFeatureSheet(features: shown, start: f.id, store: store, hasPlus: subscribed,
                             subscribeTitle: (selling && selected != nil) ? subscribeTitle : nil,
                             onSubscribe: {
                                 guard let p = selected else { return }
                                 let terms = selectedTerms
                                 Task {
                                     // Let the sheet finish going down, so the App Store's own
                                     // sheet has the screen to itself.
                                     try? await Task.sleep(nanoseconds: 450_000_000)
                                     await buy.purchase(p, terms: terms)
                                 }
                             })
        }
        .navigationDestination(isPresented: $bubblePage) { BubbleStylesPage() }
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
        // Offers: StoreKit's terms for the server's offer, again whenever the offer or the plans change.
        .task(id: offerTaskKey) { await loadOfferTerms() }
        .offerCodeRedemption(isPresented: $redeeming) { _ in store.refresh() }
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
                    // Animated so the check's symbol replace actually plays and the button's
                    // price rolls to the other plan.
                    Button { planPicked = true; withAnimation(.snappy(duration: 0.2)) { plan = p.id } } label: { planRow(p) }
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

    /// About Fariin Plus, under the features (owner 2026-11-20, the reference app's page has one):
    /// what Plus is for, in our own words, then the footnote: terms for someone without Plus,
    /// thanks and where to manage it for a member.
    private var aboutSection: some View {
        Section {
            Text(subscribed
                 ? "Thank you for supporting Fariin. All your Plus features are unlocked, and your support helps keep Fariin free for everyone."
                 : "Fariin is free, and it stays free. Fariin Plus adds extras on top for people who want more, and it helps pay for the servers that keep Fariin running for everyone.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        } header: {
            Text("About Fariin Plus").textCase(nil)
        } footer: {
            if subscribed {
                if store.subscription?.source == "appstore" {
                    Text("You can change or cancel your plan any time in [your App Store subscriptions](https://apps.apple.com/account/subscriptions).")
                }
            } else if !selling {
                Text("By subscribing to Fariin Plus you agree to the [Terms of Use](https://fariin.com/terms) and [Privacy Policy](https://fariin.com/privacy).")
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
            // Payments closed to this account: buying is not offered yet.
            guard store.purchasesOn else { notOnSale = true; return }
            guard selling else { return }
            guard let p = selected else {
                // Payments are on but the plans did not load: a tap loads them again.
                retryPlans()
                return
            }
            Task { await buy.purchase(p, terms: selectedTerms) }
        } label: {
            ZStack {
                HStack(spacing: 8) {
                    Text(subscribeTitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .contentTransition(.numericText())
                    // An offer on the button: the plan's normal price, struck through (store price).
                    if let p = selected, selectedTerms != nil {
                        Text("\(p.displayPrice)/\(PlusOfferWords.planUnit(p).short)")
                            .strikethrough()
                            .opacity(0.7)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .opacity(buttonWaiting ? 0 : 1)
                if buttonWaiting { ProgressView().tint(.white) }
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(PlusBadgeStyle.color, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PlusPressStyle())
        .disabled(buttonWaiting)
        .shadow(color: PlusBadgeStyle.color.opacity(0.35), radius: 12, y: 4)
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .accessibilityLabel(buy.busy ? "Subscribing"
                            : (loadingPlans ? "Loading plans" : subscribeAccessibility))
    }

    /// Payments are on and no plan is in hand yet because the App Store has not answered (first
    /// load, or a retry from a tap): the button shows a spinner and waits.
    private var loadingPlans: Bool {
        store.purchasesOn && selected == nil && (!buy.loaded || reloadingPlans)
    }

    /// The button shows a spinner and takes no taps: a purchase is running or the plans are loading.
    private var buttonWaiting: Bool { buy.busy || loadingPlans }

    /// After a failed load (the App Store answered with no plans), a tap asks it again. If it still
    /// has none, the person is told so instead of the button doing nothing.
    private func retryPlans() {
        guard store.purchasesOn, buy.loaded, !reloadingPlans else { return }
        reloadingPlans = true
        Task {
            await buy.loadProducts()
            reloadingPlans = false
            if store.purchasesOn, buy.products.isEmpty {
                buy.notice = "Subscriptions are not available right now. Please try again later."
            }
        }
    }

    private var subscribeTitle: String {
        guard let p = selected else { return "Subscribe" }
        if let t = selectedTerms { return PlusOfferWords.button(t) }
        let unit = months(p) >= 12 ? "year" : "month"
        return "Subscribe for \(p.displayPrice) / \(unit)"
    }

    private var subscribeAccessibility: String {
        guard let p = selected, let t = selectedTerms else { return subscribeTitle }
        return "\(PlusOfferWords.button(t)), then \(p.displayPrice) per \(PlusOfferWords.planUnit(p).word)"
    }

    // MARK: - Offers (owner 2026-11-29)

    /// The server's offer while it may show: selling, and before its real end. `offerClock` makes
    /// the page read this again at the end moment.
    private var liveOffer: PlusStore.Offer? {
        _ = offerClock
        guard selling, let o = store.offer, o.endsAt > Date() else { return nil }
        return o
    }

    /// StoreKit's terms for the plan on the button, only while the offer is live.
    private var selectedTerms: PlusPurchases.OfferTerms? {
        guard liveOffer != nil, let p = selected else { return nil }
        return offerTerms[p.id]
    }

    /// The terms the banner shows: the selected plan's, else the first plan StoreKit backs.
    private var bannerTerms: (terms: PlusPurchases.OfferTerms, plan: Product)? {
        guard liveOffer != nil else { return nil }
        if let p = selected, let t = offerTerms[p.id] { return (t, p) }
        for p in buy.products { if let t = offerTerms[p.id] { return (t, p) } }
        return nil
    }

    private var offerTaskKey: String {
        guard selling, let o = store.offer else { return "" }
        return "\(o.id)|\(o.kind)|\(o.endsAt.timeIntervalSince1970)|\(buy.products.map(\.id).joined(separator: ","))"
    }

    /// Asks StoreKit about the offer for each plan, moves the selection to an offered plan (unless
    /// the person picked one), then waits for the real end and drops the offer at that moment.
    private func loadOfferTerms() async {
        guard selling, let o = store.offer, o.endsAt > Date() else {
            if !offerTerms.isEmpty { offerTerms = [:] }
            return
        }
        var found: [String: PlusPurchases.OfferTerms] = [:]
        for p in buy.products {
            if let t = await buy.terms(for: p, offer: o) { found[p.id] = t }
        }
        guard !Task.isCancelled else { return }
        offerTerms = found
        if !planPicked, found[plan] == nil, let first = buy.products.first(where: { found[$0.id] != nil }) {
            withAnimation(.snappy(duration: 0.2)) { plan = first.id }
        }
        let wait = o.endsAt.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(min(wait, 30 * 86_400) * 1_000_000_000)) }
        guard !Task.isCancelled, o.endsAt <= Date() else { return }
        offerTerms = [:]
        offerClock += 1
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

/// The page's top: the Plus star with its glow, the title, the status line and, for someone
/// without Plus, one line on what it is. The words rise and fade in once.
/// Compact (owner 2026-11-20, build 1237: "the badge takes half the screen"): about 230pt from the
/// top of the list to "What's Included", so the list shows above the fold.
/// The star has its own frame above the title (nothing overlaps it), so the title is never cut off.
private struct PlusPageHeader: View {
    static let artHeight: CGFloat = 104
    static let topPadding: CGFloat = 4
    /// Roughly where the big title ends, from the top of the list: the bar title shows after it.
    static let titleBottom: CGFloat = topPadding + artHeight + 34
    let status: String
    let blurb: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // No entrance animation (owner 2026-11-20: the page "popped" as it opened): the page arrives
    // with the normal push, already drawn.
    @State private var appeared = true

    var body: some View {
        VStack(spacing: 0) {
            PlusHeaderArt(height: Self.artHeight, side: 92)
            VStack(spacing: 4) {
                Text("Fariin Plus")
                    .font(.system(size: 28, weight: .bold))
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

/// The feature sheet (owner 2026-11-20 redesign): a normal full-height system sheet, so the system
/// draws its own corners and nothing sits inset like a card. One page per feature, swiped sideways;
/// each opens on its live preview filling the top edge to edge, then the title and what the feature
/// does (`PlusFeaturePageView`). A short page indicator and one button: "Got It", or the page's own
/// Subscribe words while the page sells Plus (the sheet closes, then the purchase starts).
private struct PlusFeatureSheet: View {
    let features: [PlusView.Feature]
    let store: PlusStore
    /// This account has Plus: the button only closes the sheet.
    let hasPlus: Bool
    /// The Subscribe button's words while the page sells Plus; nil when it does not.
    let subscribeTitle: String?
    let onSubscribe: () -> Void
    @State private var page: String
    /// The tallest feature's words at this width and text size (all of them are measured, so the
    /// sheet keeps one height while it pages), and the dots + button under the pages.
    @State private var wordsHeight: CGFloat = 0
    @State private var chromeHeight: CGFloat = 0
    /// The sheet's own bottom safe area (the home indicator strip), read from the system.
    @State private var safeBottom: CGFloat = 0
    @Environment(\.dismiss) private var dismiss

    init(features: [PlusView.Feature], start: String, store: PlusStore, hasPlus: Bool,
         subscribeTitle: String?, onSubscribe: @escaping () -> Void) {
        self.features = features
        self.store = store
        self.hasPlus = hasPlus
        self.subscribeTitle = subscribeTitle
        self.onSubscribe = onSubscribe
        _page = State(initialValue: start)
    }

    private var index: Int { features.firstIndex { $0.id == page } ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(features) { f in
                    PlusFeaturePageView(id: f.id, title: f.title, detail: f.detail,
                                        active: f.id == page, pins: store.plusPinLimit)
                        .tag(f.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // Measures every feature's words, unseen, at the pages' own width.
            .background(alignment: .top) {
                ZStack(alignment: .top) {
                    ForEach(features) { f in
                        PlusFeaturePageView.words(title: f.title, detail: f.detail)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wordsHeight = $0 }
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .ignoresSafeArea(edges: .top)
            // The round glass X, top-left, in the paged sheet too (gate spec 2026-11-20 §3).
            .overlay(alignment: .topLeading) {
                CloseXButton(diameter: 44) { dismiss() }
                    .accessibilityLabel("Close")
                    .padding(16)
            }

            VStack(spacing: 0) {
                if features.count > 1 {
                    PlusPageIndicator(count: features.count, index: index)
                        .padding(.top, 6)
                        .padding(.bottom, 18)
                }

                // The system's prominent Liquid Glass button in the Plus blue, at the standard large size.
                Button(action: primary) {
                    Text(buttonTitle)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(PlusBadgeStyle.color)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chromeHeight = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { b in
            if abs(b - safeBottom) > 0.5 { safeBottom = b }
        }
        // owner 2026-11-28: picked pictures, no phone screens; the top of the sheet carries the
        // shown feature's colour, edge to edge, and cross-fades as the pages change.
        .background(alignment: .top) {
            PlusSheetGlow(id: page, ids: features.map(\.id))
                .ignoresSafeArea()
        }
        // Content-sized (owner 2026-11-20: the full-height sheet left a big empty gap above the dots):
        // preview + the tallest words + dots + button. The system caps a height taller than the
        // screen at full height, where the words scroll. Large until the first measure lands.
        .presentationDetents([detent])
        .presentationDragIndicator(.visible)
        // Presented like the Share Story sheet (owner 2026-11-29: "DON'T change the background,
        // make it like the share sheet"): our solid ground, the system's corners and grabber.
        .presentationBackground(Color(uiColor: .systemBackground))
    }

    private var detent: PresentationDetent {
        guard wordsHeight > 0, chromeHeight > 0 else { return .large }
        // Plus the system's bottom safe area, as `ShareStorySheet.sheetHeight` adds its
        // `bottomSafeInset`: the button sits above the home indicator by the system's own inset.
        return .height((PlusFeaturePageView.stage + wordsHeight + chromeHeight + safeBottom).rounded(.up) + 1)
    }

    private var selling: Bool { !hasPlus && subscribeTitle != nil }

    private var buttonTitle: String {
        selling ? (subscribeTitle ?? "Got It") : "Got It"
    }

    private func primary() {
        dismiss()
        if selling { onSubscribe() }
    }
}
