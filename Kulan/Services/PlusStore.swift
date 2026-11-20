import Foundation
import SwiftUI
import UIKit
import FirebaseFunctions

/// FARIIN PLUS, WHAT THE SERVER SAYS FOR THIS ACCOUNT (contract v1, stage 1, 2026-11-19).
///
/// The callable `plusState` (functions-admin, me-central1) answers `{visible: false}` and nothing
/// else for every account that may not see Plus yet. Only while `visible` is true does anything of
/// Plus exist in the app: the Settings row, the Plus page, the badge beside names. Nothing here
/// logs, and nothing is kept on disk, so an account that is not allowed leaves no trace of it.
///
/// When it asks: at sign-in (RootView, with the account's other listeners), on return to the app,
/// and every 10 minutes while the app is open. Signing out or switching account drops everything.
///
/// Badges: `plusBadges({uids})` answers which of up to 100 people have Plus. A row asks through
/// `showsBadge(uid)` while it draws; new uids are gathered for a moment and sent in one batch.
@MainActor @Observable
final class PlusStore {
    static let shared = PlusStore()

    enum State: String { case off, locked, on }

    private(set) var visible = false
    /// The server said yes AND `until` (when set) is still ahead. Worked out here, not taken as
    /// sent, so Plus that runs out while the phone is offline stops showing Active on time.
    private(set) var isPlus = false
    /// When Plus ends; nil when there is none.
    private(set) var until: Date?
    /// Feature id -> state. Ids the server sends as "off" are kept as `.off`, never listed.
    private(set) var features: [String: State] = [:]
    /// How many chats may be pinned (this account's allowance now).
    private(set) var pinnedChats: Int?
    /// The plusConfig pin numbers without and with Plus (server 2026-11-20 sends both; nil from an
    /// older server). A locked account's `pinnedChats` is the free number, so the Plus number for
    /// the limit sheet and the Plus page comes from here.
    private(set) var pinnedChatsFree: Int?
    private(set) var pinnedChatsPlus: Int?
    /// The number of chats Plus lets this account pin, never below the panel's free limit; nil when
    /// not known (an older server and the feature not on for this account).
    var plusPinLimit: Int? {
        let n = pinnedChatsPlus ?? (state("morePins") == .on ? pinnedChats : nil)
        return n.map { Swift.max($0, AppLimits.shared.pinnedChatsMax) }
    }
    /// Gift lengths in months the panel offers (plusConfig giftMonths), smallest first.
    private(set) var giftMonths: [Int] = []
    /// Uids known to have Plus, from `plusBadges`.
    private(set) var badges: Set<String> = []
    /// The server's payments switch (plusConfig purchases) is "on" for this account: the Plus page
    /// may show the plans. Off (the default, and while 1.0 is in review): nothing is sold.
    private(set) var purchasesOn = false
    /// This account's store subscription as the server knows it; nil when there is none.
    private(set) var subscription: Subscription?

    struct Subscription: Equatable {
        /// "appstore" or "play".
        let source: String
        let status: String?
        let autoRenew: Bool?
        let until: Date?
    }

    @ObservationIgnored private var uid: String?
    /// Bumped only when the account changes: an answer asked for under another account is dropped.
    @ObservationIgnored private var accountSeq = 0
    /// Every ask gets the next number; `appliedSeq` is the newest one whose answer was used, so an
    /// older answer never overwrites a newer one, and a failed ask never throws away a good answer.
    @ObservationIgnored private var requestSeq = 0
    @ObservationIgnored private var appliedSeq = 0
    /// The last time the server gave an answer (yes, no, or a "not for you" error).
    @ObservationIgnored private var lastFetchAt: Date?
    /// The last time an ask went out, answered or not.
    @ObservationIgnored private var lastAskAt: Date?
    /// The server's own isPlus, before `until` is checked against the clock.
    @ObservationIgnored private var serverPlus = false
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// Uids already asked about (or waiting to be), so a row that redraws does not ask again.
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var badgesAskedAt = Date.distantPast

    private init() {}

    // MARK: - Account

    /// With the account's other listeners (RootView). A different account starts from nothing.
    func start(uid: String) {
        // No account: the same as signing out.
        guard !uid.isEmpty else { stop(); return }
        let same = self.uid == uid
        if !same { clear() }
        self.uid = uid
        watchApp()
        startTicker()
        // Started again for the same account a moment ago: that ask is enough.
        if same, let at = lastAskAt, Date().timeIntervalSince(at) < 60 { return }
        fetch()
    }

    /// Sign-out (SessionWipe): nothing of the last account's Plus outlives it.
    func stop() {
        uid = nil
        clear()
        ticker?.cancel(); ticker = nil
    }

    private func clear() {
        accountSeq += 1
        lastFetchAt = nil
        lastAskAt = nil
        hide()
    }

    /// Plus does not exist on this phone: the state a `visible: false` answer leaves.
    private func hide() {
        expiryTask?.cancel(); expiryTask = nil
        serverPlus = false
        if visible { visible = false }
        if isPlus { isPlus = false }
        if until != nil { until = nil }
        if !features.isEmpty { features = [:] }
        if pinnedChats != nil { pinnedChats = nil }
        if pinnedChatsFree != nil { pinnedChatsFree = nil }
        if pinnedChatsPlus != nil { pinnedChatsPlus = nil }
        if !giftMonths.isEmpty { giftMonths = [] }
        if purchasesOn { purchasesOn = false }
        if subscription != nil { subscription = nil }
        PlusPurchases.shared.deactivate()
        clearBadges()
    }

    private func clearBadges() {
        batchTask?.cancel(); batchTask = nil
        pending = []
        asked = []
        if !badges.isEmpty { badges = [] }
        badgesAskedAt = .distantPast
    }

    // MARK: - Reading

    func state(_ feature: String) -> State {
        guard visible else { return .off }
        return features[feature] ?? .off
    }

    /// True when the Plus badge belongs beside `uid`'s name. Safe to call while a view draws: a uid
    /// not asked about yet is queued for the next batch, and the badge appears when the answer lands.
    func showsBadge(_ uid: String) -> Bool {
        guard visible, !uid.isEmpty, features["badge"] != nil, features["badge"] != .off else { return false }
        // Me: my own entitlement is already in hand (owner 2026-11-20: everyone else saw my star but
        // my own screens did not, because my uid was never in the badge batch answer).
        if uid == self.uid { return isPlus }
        if !asked.contains(uid) { want(uid) }
        return badges.contains(uid)
    }

    // MARK: - Gifts

    /// The "Gift Fariin Plus" row and menu item: only while Plus is visible, gifts are not "off",
    /// and the panel offers at least one length. Never on your own profile (the caller checks).
    var giftsShown: Bool {
        visible && state("gifts") != .off && !giftMonths.isEmpty
    }

    enum GiftError: Error {
        /// The server's own plain words (refused for a reason the person can act on).
        case refused(String)
        /// Offline, a server error, or gifts gone for this account: nothing to explain.
        case failed
    }

    /// `plusGift({to, months})`. The server checks everything again (allowed, gifts on, months in the
    /// list, the recipient may see Plus, blocks, the daily limit); this only carries its answer.
    func gift(to: String, months: Int) async throws {
        do {
            _ = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusGift").call(["to": to, "months": months])
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            // Refusals carry `details.code`; the hidden answer (not allowed / gifts off) carries none.
            let details = e.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            if details?["code"] is String, !e.localizedDescription.isEmpty {
                throw GiftError.refused(e.localizedDescription)
            }
            throw GiftError.failed
        } catch {
            throw GiftError.failed
        }
        // Their badge: asked again the next time their name is drawn.
        asked.remove(to)
    }

    // MARK: - plusState

    /// Ask the server again now (after a purchase, a restore, or the manage-subscription sheet).
    func refresh() {
        guard uid != nil else { return }
        fetch()
    }

    private func watchApp() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.uid != nil else { return }
                // A sleeping timer may have missed `until` while the app was away.
                self.refreshPlus()
                self.fetch()
            }
        })
    }

    /// Every 10 minutes while the app is in front.
    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.uid != nil, UIApplication.shared.applicationState == .active else { continue }
                if let at = self.lastFetchAt, Date().timeIntervalSince(at) < 540 { continue }
                self.fetch()
            }
        }
    }

    /// Error codes that mean "Plus is not for this account" and count as a `visible: false` answer.
    private static let hidingCodes: Set<Int> = [
        FunctionsErrorCode.permissionDenied.rawValue,
        FunctionsErrorCode.unauthenticated.rawValue,
        FunctionsErrorCode.notFound.rawValue,
        FunctionsErrorCode.unimplemented.rawValue,
    ]

    /// How long a good answer stands while every later ask fails (offline, server trouble).
    private static let staleAfter: TimeInterval = 1800

    private func fetch() {
        guard let uid else { return }
        requestSeq += 1
        let mine = requestSeq
        let account = accountSeq
        lastAskAt = Date()
        Task { @MainActor [weak self] in
            var reply: [String: Any]?
            var notForUs = false
            do {
                let r = try await Functions.functions(region: "me-central1").httpsCallable("plusState").call([String: Any]())
                reply = r.data as? [String: Any]
            } catch let e as NSError where e.domain == FunctionsErrorDomain
                                        && PlusStore.hidingCodes.contains(e.code) {
                notForUs = true
            } catch {
                reply = nil
            }
            // Another account by now: drop it.
            guard let self, account == self.accountSeq, self.uid == uid else { return }
            // A newer ask has already been answered: this one is older news.
            guard mine > self.appliedSeq else { return }
            if let reply {
                self.appliedSeq = mine
                self.lastFetchAt = Date()
                self.apply(reply)
                // A real answer: a Plus icon kept after Plus ended goes back to the default.
                PlusAppIcons.enforce()
            } else if notForUs {
                self.appliedSeq = mine
                self.lastFetchAt = Date()
                self.hide()
                PlusAppIcons.enforce()
            } else if let at = self.lastFetchAt, Date().timeIntervalSince(at) < PlusStore.staleAfter {
                // No answer (offline, a server error): keep what we have for now.
            } else {
                // No good answer for 30 minutes (or ever): do not keep showing Plus on old news.
                self.hide()
            }
        }
    }

    private func apply(_ reply: [String: Any]) {
        guard (reply["visible"] as? Bool) == true else {
            // Not allowed (or no longer): Plus does not exist on this phone.
            hide()
            return
        }
        let plus = (reply["isPlus"] as? Bool) ?? false
        let untilMs = (reply["until"] as? NSNumber)?.doubleValue
        var feats: [String: State] = [:]
        if let raw = reply["features"] as? [String: Any] {
            for (id, value) in raw {
                if let s = value as? String, let st = State(rawValue: s) { feats[id] = st }
            }
        }
        let limits = reply["limits"] as? [String: Any]
        let pins = (limits?["pinnedChats"] as? NSNumber)?.intValue
        let pinsFree = (limits?["pinnedChatsFree"] as? NSNumber)?.intValue
        let pinsPlus = (limits?["pinnedChatsPlus"] as? NSNumber)?.intValue
        let months = ((reply["giftMonths"] as? [Any]) ?? [])
            .compactMap { ($0 as? NSNumber)?.intValue }
            .filter { $0 >= 1 && $0 <= 36 }
        let gifts = Array(Set(months)).sorted()
        let buyOn = (reply["purchases"] as? String) == "on"
        var sub: Subscription?
        if let raw = reply["sub"] as? [String: Any], let source = raw["source"] as? String {
            sub = Subscription(source: source, status: raw["status"] as? String,
                               autoRenew: raw["autoRenew"] as? Bool,
                               until: ((raw["until"] as? NSNumber)?.doubleValue).map { Date(timeIntervalSince1970: $0 / 1000) })
        }
        // Payments: StoreKit is touched only from here, and only while the server says so (or an
        // App Store subscription is already tied to this account, so its renewals still reach us).
        if buyOn || sub?.source == "appstore" {
            PlusPurchases.shared.activate()
        } else {
            PlusPurchases.shared.deactivate()
        }
        if subscription != sub { subscription = sub }
        if purchasesOn != buyOn { purchasesOn = buyOn }

        serverPlus = plus
        if giftMonths != gifts { giftMonths = gifts }
        let newUntil = untilMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        if until != newUntil { until = newUntil }
        refreshPlus()
        if features != feats { features = feats }
        if pinnedChats != pins { pinnedChats = pins }
        if pinnedChatsFree != pinsFree { pinnedChatsFree = pinsFree }
        if pinnedChatsPlus != pinsPlus { pinnedChatsPlus = pinsPlus }
        if !visible { visible = true }

        // Badge answers age: after 30 minutes the next draw asks again (the badges on screen stay
        // until the new answer replaces them). Badge switched off: drop them now.
        if feats["badge"] == nil || feats["badge"] == .off {
            clearBadges()
        } else if Date().timeIntervalSince(badgesAskedAt) > 1800 {
            batchTask?.cancel(); batchTask = nil
            pending = []
            asked = []
            badgesAskedAt = Date()
        }
    }

    /// `isPlus` from the server's answer and the clock: false once `until` has passed. While Plus
    /// is still running, a timer wakes at `until` (re-armed at most every 30 days) to turn it off;
    /// coming back to the app checks again in case the timer slept through it.
    private func refreshPlus() {
        expiryTask?.cancel(); expiryTask = nil
        var now = serverPlus
        if now, let until {
            let left = until.timeIntervalSinceNow
            if left <= 0 {
                now = false
            } else {
                let wait = min(left, 30 * 86_400) + 0.5
                expiryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    self.refreshPlus()
                }
            }
        }
        if isPlus != now { isPlus = now }
    }

    // MARK: - plusBadges

    private func want(_ uid: String) {
        asked.insert(uid)
        pending.append(uid)
        guard batchTask == nil else { return }
        // A short wait so a whole screen of rows goes out as one ask.
        batchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.batchTask = nil
            self.sendPending()
        }
    }

    private func sendPending() {
        guard visible, let me = uid, !pending.isEmpty else { pending = []; return }
        let all = pending
        pending = []
        var start = 0
        while start < all.count {
            let chunk = Array(all[start..<min(start + 100, all.count)])
            start += 100
            Task { @MainActor [weak self] in
                var reply: [String: Any]?
                do {
                    let r = try await Functions.functions(region: "me-central1").httpsCallable("plusBadges").call(["uids": chunk])
                    reply = r.data as? [String: Any]
                } catch {
                    reply = nil
                }
                guard let self, self.uid == me, self.visible else { return }
                // Failed (offline, `unavailable` from the server, a reply without a list): the
                // badges already known stay as they are, and a later draw asks again.
                guard let list = reply?["plus"] as? [String] else {
                    for u in chunk { self.asked.remove(u) }
                    return
                }
                let yes = Set(list)
                var next = self.badges
                for u in chunk {
                    if yes.contains(u) { next.insert(u) } else { next.remove(u) }
                }
                if next != self.badges { self.badges = next }
            }
        }
    }
}

/// The badge's look. The colour is the owner's one constant (Fariin blue); change it here only.
enum PlusBadgeStyle {
    static let hex: UInt = 0x0590F7
    static var color: Color { Color(hex: hex) }
    static var uiColor: UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    /// The star as a flat picture in the badge colour, for UIKit places a navigation bar might
    /// recolour (the chat header, see `ChatHeaderModel.verifiedMark`).
    /// ⛔ The star's art is wide and short inside its square, so at the tick's size it read clearly
    /// smaller than the round verified tick beside it (owner 2026-11-20, chat list, chat header,
    /// profile). Every name badge draws the art this much larger in the same slot, so the star and
    /// the tick read as one size and nothing beside them moves.
    static let artScale: CGFloat = 1.35

    static func flatImage(side: CGFloat) -> UIImage? {
        guard let star = UIImage(named: "ic_plus_badge") else { return nil }
        let size = CGSize(width: side, height: side)
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = false
        let tinted = star.withTintColor(uiColor, renderingMode: .alwaysOriginal)
        return UIGraphicsImageRenderer(size: size, format: fmt)
            .image { _ in tinted.draw(in: CGRect(origin: .zero, size: size)) }
            .withRenderingMode(.alwaysOriginal)
    }
}

/// The Plus badge, the owner's shooting star, tinted the one Plus colour. Draws nothing unless Plus
/// is visible to this account and `uid` has it, so it can sit beside any name without an `if`.
/// `opensPage`: a tap opens the Plus page (a profile, where the tap means nothing else).
struct PlusBadge: View {
    let uid: String
    var size: CGFloat = 15
    var opensPage = false

    @State private var showingPage = false

    var body: some View {
        if PlusStore.shared.showsBadge(uid) {
            // The verified mark's measure: the picture at `VerifiedMark.scale` of the slot, the
            // slot itself `size`, so the star and the tick beside it read as one size.
            PlusBadgeImage(size: size * VerifiedMark.scale * PlusBadgeStyle.artScale)
                .frame(width: size, height: size)
                .accessibilityLabel("Fariin Plus")
                .accessibilityAddTraits(opensPage ? .isButton : [])
                .contentShape(Rectangle())
                .onTapGesture { if opensPage { showingPage = true } }
                .allowsHitTesting(opensPage)
                .sheet(isPresented: $showingPage) {
                    NavigationStack { PlusView(asSheet: true) }
                }
        }
    }
}

/// The star alone, for places that draw it whatever the uid (the Settings row, the Plus page).
struct PlusBadgeImage: View {
    var size: CGFloat = 15
    var body: some View {
        Image("ic_plus_badge")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(PlusBadgeStyle.color)
            .frame(width: size, height: size)
    }
}

// MARK: - Locked features (the account can see Plus but does not have it)

/// ⛔ A LOCKED PLUS FEATURE IS SHOWN, NEVER HIDDEN (owner 2026-11-20, @waraa1 "can't see many Fariin
/// Plus features"). The reference app's way: `.off` hides the entry point; `.locked` shows it where a
/// Plus member finds it, with a small lock, and a tap opens that feature's sheet (`presentLocked`);
/// `.on` works. The server
/// still refuses a locked account on its own; this only decides what the screen shows.
extension PlusStore {
    /// True when the feature's entry point belongs on screen (`.locked` or `.on`).
    func shows(_ feature: String) -> Bool { state(feature) != .off }

    /// The Plus page as a sheet over whatever is on top (a sheet, a full-screen editor, a menu that
    /// is closing). `delay` lets a context menu finish closing first, or the present is dropped.
    static func presentUpsell(after delay: TimeInterval = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let top = WebLink.topViewController() else { return }
            // Already showing the Plus page: a second one would stack on it.
            if top.view.tag == PlusUpsellTag.value { return }
            let host = UIHostingController(rootView: AnyView(NavigationStack { PlusView(asSheet: true) }))
            host.view.tag = PlusUpsellTag.value
            host.modalPresentationStyle = .pageSheet
            top.present(host, animated: true)
        }
    }

    /// THE ONE WAY A LOCKED FEATURE ANSWERS A TAP (owner 2026-11-20): that feature's gate sheet
    /// (`PlusGate.present`: live preview, title, words, a round X), whose button closes it and opens
    /// the Plus page. Not an alert, not the whole Plus page at once. `delay` lets a menu, alert or
    /// sheet finish closing first.
    static func presentLocked(feature: String, after delay: TimeInterval = 0) {
        PlusGate.present(feature: feature, source: feature, after: delay)
    }
}

private enum PlusUpsellTag { static let value = 0x504C5553 }

/// ⛔ THE ONE MARK ON A LOCKED PLUS FEATURE (owner 2026-11-20): the Plus star beside the feature's
/// label, never a lock, never the words "Plus" / "Fariin Plus". Only for `.locked`: a Plus member
/// (`.on`) sees no mark on the entry points, `.off` hides the entry point itself.
/// `size` follows the text beside it: 17 for list rows, 14-16 for small chips.
struct PlusLockedMark: View {
    var size: CGFloat = 17
    var body: some View {
        PlusBadgeImage(size: size)
            .accessibilityLabel("Fariin Plus")
    }
}

/// The star in a tile's corner, on a small round backing so it stays clear on artwork
/// (app icons, wallpaper and bubble thumbnails).
struct PlusCornerMark: View {
    var size: CGFloat = 18
    var body: some View {
        PlusBadgeImage(size: size * 0.78)
            .frame(width: size, height: size)
            .background(Circle().fill(.regularMaterial))
            .accessibilityLabel("Fariin Plus")
    }
}

extension PlusBadgeStyle {
    /// The star for a UIKit menu row or button image (`UIAction.image`), at the row's icon size.
    static var menuImage: UIImage? { flatImage(side: 22) }
}
