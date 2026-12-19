import Foundation
import SwiftUI
import UIKit
import FirebaseFunctions
import FirebaseCore
import FirebaseAuth

/// FARIIN PLUS, WHAT THE SERVER SAYS FOR THIS ACCOUNT (contract v1, stage 1, 2026-11-19).
///
/// The callable `plusState` (functions-admin, me-central1) answers `{visible: false}` and nothing
/// else for every account that may not see Plus yet. Only while `visible` is true does anything of
/// Plus exist in the app: the Settings row, the Plus page, the badge beside names. Nothing here
/// logs. The one thing kept on disk is the badge snapshot (below), written only after the server
/// said `visible` with the badge on, and removed on a "not for you" answer or sign-out, so an
/// account that is not allowed leaves no trace of it.
///
/// When it asks: at sign-in (RootView, with the account's other listeners), on return to the app,
/// and every 10 minutes while the app is open. Signing out or switching account drops everything.
///
/// Badges: `plusBadges({uids})` answers which of up to 100 people have Plus. A row asks through
/// `showsBadge(uid)` while it draws; new uids are gathered for a moment and sent in one batch.
///
/// THE BADGE IS ON THE FIRST FRAME (owner 2026-11-21: names drew bare at launch, then the star
/// popped in). The reference app keeps the Plus flag in the cached user record, so a list draws it
/// from its very first frame. Here: the badge switch, my own Plus and every "has Plus" answer
/// (uid -> until) are saved on disk and read back in `init`, before any row draws; this launch's
/// answers then correct them in the background. No extra server reads: rows still ask once per
/// launch, as before.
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
    /// Uids known to have Plus, from `plusBadges` (seeded from the disk snapshot at launch).
    private(set) var badges: Set<String> = []
    /// The badge switch as saved at the last good answer, standing in only until this launch's
    /// first answer (any answer turns it off; a "yes" then shows the badge on its own `visible`).
    private(set) var savedBadgeOn = false
    /// The server's payments switch (plusConfig purchases) is "on" for this account: the Plus page
    /// may show the plans. Off (the default, and while 1.0 is in review): nothing is sold.
    private(set) var purchasesOn = false
    /// This account's store subscription as the server knows it; nil when there is none.
    private(set) var subscription: Subscription?

    /// A limited-time offer the server picked for this account (plusState `offer`, owner 2026-11-29,
    /// fariin-plans/PLUS-OFFERS-1129.md). Only sent while purchases AND the panel's offers switch are
    /// on. It carries NO price: the Plus page asks StoreKit for the offer's price and eligibility and
    /// shows nothing when StoreKit does not back it. nil when there is none.
    private(set) var offer: Offer?

    struct Offer: Equatable {
        let id: String
        /// "intro" (the store's introductory offer), "promo" (signed by plusOfferSign) or "code".
        let kind: String
        /// The App Store offer id for "promo" / "code"; nil for "intro".
        let storeOfferId: String?
        /// App Store product ids the offer is for.
        let products: [String]
        /// The real end the owner set in the panel, moved onto this phone's clock with the
        /// server's `serverNow` so a phone whose clock is off still counts to the right moment.
        let endsAt: Date

        static func from(_ raw: Any?) -> Offer? {
            guard let d = raw as? [String: Any],
                  let id = d["id"] as? String, !id.isEmpty,
                  let kind = d["kind"] as? String, ["intro", "promo", "code"].contains(kind),
                  let end = (d["endsAt"] as? NSNumber)?.doubleValue else { return nil }
            let products = ((d["products"] as? [Any]) ?? []).compactMap { $0 as? String }
                .filter { PlusPurchases.productIDs.contains($0) }
            guard !products.isEmpty else { return nil }
            let storeId = (d["storeOfferId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if kind != "intro", storeId == nil { return nil }
            // serverNow - our now = how far ahead the server's clock is. A wild value (more than a
            // day) is ignored rather than trusted.
            var skew: TimeInterval = 0
            if let srv = (d["serverNow"] as? NSNumber)?.doubleValue {
                let s = srv / 1000 - Date().timeIntervalSince1970
                if abs(s) < 86_400 { skew = s }
            }
            let endsAt = Date(timeIntervalSince1970: (end / 1000 - skew).rounded())   // whole seconds: steady across answers
            guard endsAt > Date() else { return nil }
            return Offer(id: id, kind: kind, storeOfferId: storeId, products: products, endsAt: endsAt)
        }
    }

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
    /// The badge snapshot read from disk: whose it is, my own Plus in it, and when each saved
    /// "has Plus" answer stops counting (seconds since 1970).
    @ObservationIgnored private var savedAccount: String?
    @ObservationIgnored private var savedMinePlus = false
    @ObservationIgnored private var savedMyUntil: Date?
    @ObservationIgnored private var badgeUntil: [String: Double] = [:]
    /// The account whose Plus state was read from disk (`loadState`), and whether what is showing
    /// now still came from there (no live answer since).
    @ObservationIgnored private var stateAccount: String?
    @ObservationIgnored private var stateFromDisk = false

    private init() {
        // Before the first chat-list frame: the stars it should draw.
        loadSaved(for: nil)
        // Before the first Settings frame: the Subscription row and the Plus feature rows.
        loadState(for: nil)
    }

    // MARK: - Account

    /// With the account's other listeners (RootView). A different account starts from nothing.
    func start(uid: String) {
        // No account: the same as signing out.
        guard !uid.isEmpty else { stop(); return }
        let same = self.uid == uid
        if !same {
            // The account whose badges were read from disk at launch, nothing asked yet: keep them.
            let seededOnly = self.uid == nil && lastAskAt == nil
                && (savedAccount == uid || stateAccount == uid)
            if !seededOnly {
                clear()
                loadSaved(for: uid)
                loadState(for: uid)
            }
        }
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
        forgetSaved()
        forgetState()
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
        stateFromDisk = false
        expiryTask?.cancel(); expiryTask = nil
        serverPlus = false
        if visible { visible = false }
        if isPlus { isPlus = false }
        FeatureRollout.plusChanged(false)
        if until != nil { until = nil }
        if !features.isEmpty { features = [:] }
        if pinnedChats != nil { pinnedChats = nil }
        if pinnedChatsFree != nil { pinnedChatsFree = nil }
        if pinnedChatsPlus != nil { pinnedChatsPlus = nil }
        if !giftMonths.isEmpty { giftMonths = [] }
        if purchasesOn { purchasesOn = false }
        if offer != nil { offer = nil }
        if subscription != nil { subscription = nil }
        PlusPurchases.shared.deactivate()
        if savedBadgeOn { savedBadgeOn = false }
        savedMinePlus = false
        savedMyUntil = nil
        clearBadges()
    }

    private func clearBadges() {
        batchTask?.cancel(); batchTask = nil
        pending = []
        asked = []
        if !badges.isEmpty { badges = [] }
        badgeUntil = [:]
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
        guard !uid.isEmpty else { return false }
        // The Plus feature previews' sample people (`PlusPreviewPeople`): answered here, never
        // asked of the server.
        if PlusPreviewPeople.isSample(uid) { return PlusPreviewPeople.plusUids.contains(uid) }
        let live = visible && features["badge"] != nil && features["badge"] != .off
        // Before this launch's first answer the saved snapshot stands in, so the star is there
        // on the first frame instead of popping in a moment later.
        guard live || savedBadgeOn else { return false }
        // Me: my own entitlement is already in hand (owner 2026-11-20: everyone else saw my star but
        // my own screens did not, because my uid was never in the badge batch answer).
        if uid == (self.uid ?? savedAccount) {
            if live { return isPlus }
            guard savedMinePlus else { return false }
            if let end = savedMyUntil { return end > Date() }
            return true
        }
        if live, !asked.contains(uid) { want(uid) }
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
                self.forgetSaved()
                self.forgetState()
                PlusAppIcons.enforce()
            } else if self.stateFromDisk {
                // No answer yet this launch, and what shows came from the last good answer on disk
                // (at most `stateLife` old): keep it until a real answer, the way the badges do.
            } else if let at = self.lastFetchAt, Date().timeIntervalSince(at) < PlusStore.staleAfter {
                // No answer (offline, a server error): keep what we have for now.
            } else {
                // No good answer for 30 minutes (or ever): do not keep showing Plus on old news.
                // The badges fall back to the disk snapshot (each answer there expires on its own
                // `until`), the way names keep their stars offline.
                self.hide()
                self.loadSaved(for: uid)
            }
        }
    }

    private func apply(_ reply: [String: Any]) {
        guard (reply["visible"] as? Bool) == true else {
            // Not allowed (or no longer): Plus does not exist on this phone.
            hide()
            forgetSaved()
            forgetState()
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
        // The offer only while purchases are on (the server sends none otherwise; checked again here).
        let newOffer = buyOn ? Offer.from(reply["offer"]) : nil
        if offer != newOffer { offer = newOffer }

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
        // A live answer: the saved snapshot has done its job (the badges seeded from it stay in
        // `badges` until each row's own answer replaces them).
        if savedBadgeOn { savedBadgeOn = false }
        stateFromDisk = false
        saveState(features: feats, pins: pins, pinsFree: pinsFree, pinsPlus: pinsPlus, gifts: gifts)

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
        saveSnapshot()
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
        FeatureRollout.plusChanged(now)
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
                // A newer server may say when each one's Plus ends (ms); otherwise a saved yes
                // counts for `savedLife`, and every launch asks again anyway.
                let ends = (reply?["until"] as? [String: Any]) ?? [:]
                let now = Date().timeIntervalSince1970
                var next = self.badges
                for u in chunk {
                    if yes.contains(u) {
                        next.insert(u)
                        var end = now + PlusStore.savedLife
                        if let ms = (ends[u] as? NSNumber)?.doubleValue, ms > 0 { end = min(end, ms / 1000) }
                        self.badgeUntil[u] = end
                    } else {
                        next.remove(u)
                        self.badgeUntil[u] = nil
                    }
                }
                if next != self.badges { self.badges = next }
                self.saveSnapshot()
            }
        }
    }

    // MARK: - Plus state snapshot (disk)

    // ⛔ THE SUBSCRIPTION ROW IS ON THE FIRST FRAME (owner 2026-11-29: Settings drew without the
    // Fariin Plus row and the Plus feature rows, then they popped in once `plusState` answered).
    // The last good `visible: true` answer is kept on disk for its account and read back in `init`,
    // before any screen draws; this launch's answer then corrects it in the background. Removed on
    // a "not for you" answer and at sign-out, like the badge snapshot. Payments and the store
    // subscription are NOT taken from here: those wait for the live answer.

    private static let stateKey = "plus.stateSnapshot.v1"
    /// How old a saved answer may be and still stand in at launch.
    private static let stateLife: TimeInterval = 7 * 86_400

    private func saveState(features feats: [String: State], pins: Int?, pinsFree: Int?, pinsPlus: Int?,
                           gifts: [Int]) {
        guard let account = uid else { return }
        var d: [String: Any] = [
            "a": account,
            "at": Date().timeIntervalSince1970,
            "p": serverPlus,
            "f": feats.mapValues(\.rawValue),
            "g": gifts,
        ]
        if let until { d["u"] = until.timeIntervalSince1970 }
        if let pins { d["pc"] = pins }
        if let pinsFree { d["pf"] = pinsFree }
        if let pinsPlus { d["pp"] = pinsPlus }
        UserDefaults.standard.set(d, forKey: PlusStore.stateKey)
        stateAccount = account
    }

    /// Reads the saved answer back into the live fields. `account` nil (launch, before `start`):
    /// the signed-in Firebase user must be the snapshot's owner.
    private func loadState(for account: String?) {
        guard let d = UserDefaults.standard.dictionary(forKey: PlusStore.stateKey),
              let owner = d["a"] as? String, !owner.isEmpty else { return }
        if let account {
            guard account == owner else { return }
        } else if FirebaseApp.app() != nil {
            guard Auth.auth().currentUser?.uid == owner else { return }
        } else {
            return   // no way to tell whose phone this is yet
        }
        guard let at = (d["at"] as? NSNumber)?.doubleValue,
              Date().timeIntervalSince1970 - at < PlusStore.stateLife else { forgetState(); return }
        var feats: [String: State] = [:]
        for (id, value) in (d["f"] as? [String: Any]) ?? [:] {
            if let s = value as? String, let st = State(rawValue: s) { feats[id] = st }
        }
        stateAccount = owner
        serverPlus = (d["p"] as? Bool) ?? false
        until = (d["u"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        refreshPlus()
        features = feats
        pinnedChats = (d["pc"] as? NSNumber)?.intValue
        pinnedChatsFree = (d["pf"] as? NSNumber)?.intValue
        pinnedChatsPlus = (d["pp"] as? NSNumber)?.intValue
        giftMonths = ((d["g"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.intValue }
        visible = true
        stateFromDisk = true
    }

    private func forgetState() {
        UserDefaults.standard.removeObject(forKey: PlusStore.stateKey)
        stateAccount = nil
        stateFromDisk = false
    }

    // MARK: - Badge snapshot (disk)

    private static let savedKey = "plus.badgeSnapshot.v1"
    /// How long a saved "has Plus" answer counts without a newer one.
    private static let savedLife: TimeInterval = 7 * 86_400
    /// At most this many people kept (the ones whose answer counts longest).
    private static let savedMax = 3000

    /// Writes this account's badge state as the last good answer left it. Badge off (or Plus not
    /// visible): nothing stays on disk.
    private func saveSnapshot() {
        guard let account = uid else { return }
        let on = visible && features["badge"] != nil && features["badge"] != .off
        guard on else { forgetSaved(); return }
        let now = Date().timeIntervalSince1970
        var others: [String: Double] = [:]
        for u in badges {
            if let end = badgeUntil[u], end > now { others[u] = end }
        }
        if others.count > PlusStore.savedMax {
            let keep = others.sorted { $0.value > $1.value }.prefix(PlusStore.savedMax)
            others = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        var d: [String: Any] = ["a": account, "m": serverPlus, "o": others]
        if let until { d["mu"] = until.timeIntervalSince1970 }
        UserDefaults.standard.set(d, forKey: PlusStore.savedKey)
        savedAccount = account
    }

    /// Reads the snapshot back into `badges` and the stand-in switch. `account` nil (launch, before
    /// `start`): the signed-in Firebase user must be the snapshot's owner.
    private func loadSaved(for account: String?) {
        guard let d = UserDefaults.standard.dictionary(forKey: PlusStore.savedKey),
              let owner = d["a"] as? String, !owner.isEmpty else { return }
        if let account {
            guard account == owner else { return }
        } else if FirebaseApp.app() != nil {
            guard Auth.auth().currentUser?.uid == owner else { return }
        }
        let now = Date().timeIntervalSince1970
        var seeds: [String: Double] = [:]
        for (u, value) in (d["o"] as? [String: Any]) ?? [:] {
            if let end = (value as? NSNumber)?.doubleValue, end > now { seeds[u] = end }
        }
        savedAccount = owner
        savedMinePlus = (d["m"] as? Bool) ?? false
        savedMyUntil = (d["mu"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        badgeUntil = seeds
        let seeded = Set(seeds.keys)
        if badges != seeded { badges = seeded }
        if !savedBadgeOn { savedBadgeOn = true }
    }

    /// A "not for you" answer, the badge switched off, or sign-out: the snapshot goes.
    private func forgetSaved() {
        UserDefaults.standard.removeObject(forKey: PlusStore.savedKey)
        savedAccount = nil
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
    /// ⛔ ONE SIZE WITH THE VERIFIED TICK (owner 2026-11-20, again 2026-12-02: "plus badge looks
    /// small, make it the size you already used for the verify badge"). The star's art is wide and
    /// short inside its 24pt square (22 x 15.04, centred, see ic_plus_badge.svg), so drawn in the
    /// tick's square it stood a third shorter than the seal, and a fixed 1.35x was still short.
    /// Now the star's own height IS the seal's drawn height in the same slot
    /// (`VerifiedMark.drawnHeight`), and its row space is the art's width, so the gap after it
    /// matches the gap after the tick. Every name badge (SwiftUI `PlusBadge`, the UIKit chat
    /// header) reads these, so they cannot drift.
    static let artWidth: CGFloat = 22.0 / 24
    static let artHeight: CGFloat = 15.04 / 24

    /// The side of the star's square picture for a name badge in a `slot`-point slot.
    /// Owner 2026-12-02 (twice): seal-height made it too big next to the name (22 pt wide), the old
    /// square fit too small (11.5 pt tall). Middle: the star is 1.3 seal-heights WIDE (about 19.5 x
    /// 13.3 pt beside a 15 pt seal), so it reads as the same weight as the verified tick.
    // Owner 2026-12-19 ("premium badges looks big", chat list ringed): 1.3 -> 1.15.
    static let widthPerSeal: CGFloat = 1.15
    static func side(slot: CGFloat) -> CGFloat { VerifiedMark.drawnHeight(slot: slot) * widthPerSeal / artWidth }

    /// The width the star takes beside a name: its art, without the square's empty sides.
    static func width(slot: CGFloat) -> CGFloat { (side(slot: slot) * artWidth).rounded(.up) }

    /// The star cropped to its art, flat in the badge colour, for a UIKit name badge (the chat
    /// header): `width(slot:)` wide and the seal's height tall.
    static func nameImage(slot: CGFloat) -> UIImage? {
        guard let star = UIImage(named: "ic_plus_badge") else { return nil }
        let square = side(slot: slot)
        let size = CGSize(width: width(slot: slot), height: (square * artHeight).rounded(.up))
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = false
        let tinted = star.withTintColor(uiColor, renderingMode: .alwaysOriginal)
        let rect = CGRect(x: (size.width - square) / 2, y: (size.height - square) / 2,
                          width: square, height: square)
        return UIGraphicsImageRenderer(size: size, format: fmt)
            .image { _ in tinted.draw(in: rect) }
            .withRenderingMode(.alwaysOriginal)
    }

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
            // The verified mark's measure: the star as tall as the seal in a `size` slot, centred
            // on the same line, and as wide as its art (see `PlusBadgeStyle.side(slot:)`).
            PlusBadgeImage(size: PlusBadgeStyle.side(slot: size))
                .frame(width: PlusBadgeStyle.width(slot: size), height: size)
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
