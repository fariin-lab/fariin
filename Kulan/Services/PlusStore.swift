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
    private(set) var isPlus = false
    /// When Plus ends; nil when there is none.
    private(set) var until: Date?
    /// Feature id -> state. Ids the server sends as "off" are kept as `.off`, never listed.
    private(set) var features: [String: State] = [:]
    /// How many chats may be pinned.
    private(set) var pinnedChats: Int?
    /// Uids known to have Plus, from `plusBadges`.
    private(set) var badges: Set<String> = []

    @ObservationIgnored private var uid: String?
    @ObservationIgnored private var fetchSeq = 0
    @ObservationIgnored private var lastFetchAt: Date?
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
        guard !uid.isEmpty else { return }
        if self.uid != uid { clear() }
        self.uid = uid
        watchApp()
        startTicker()
        fetch()
    }

    /// Sign-out (SessionWipe): nothing of the last account's Plus outlives it.
    func stop() {
        uid = nil
        clear()
        ticker?.cancel(); ticker = nil
    }

    private func clear() {
        fetchSeq += 1
        lastFetchAt = nil
        visible = false
        isPlus = false
        until = nil
        features = [:]
        pinnedChats = nil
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
        if !asked.contains(uid) { want(uid) }
        return badges.contains(uid)
    }

    // MARK: - plusState

    private func watchApp() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.uid != nil else { return }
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

    private func fetch() {
        guard let uid else { return }
        fetchSeq += 1
        let mine = fetchSeq
        Task { @MainActor [weak self] in
            var reply: [String: Any]?
            do {
                let r = try await Functions.functions(region: "me-central1").httpsCallable("plusState").call([String: Any]())
                reply = r.data as? [String: Any]
            } catch {
                reply = nil
            }
            // An older ask, or another account by now: drop it.
            guard let self, mine == self.fetchSeq, self.uid == uid else { return }
            // No answer (offline, an error): keep what we have.
            guard let reply else { return }
            self.lastFetchAt = Date()
            self.apply(reply)
        }
    }

    private func apply(_ reply: [String: Any]) {
        guard (reply["visible"] as? Bool) == true else {
            // Not allowed (or no longer): Plus does not exist on this phone.
            if visible || !features.isEmpty || !badges.isEmpty {
                visible = false
                isPlus = false
                until = nil
                features = [:]
                pinnedChats = nil
            }
            clearBadges()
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

        if isPlus != plus { isPlus = plus }
        let newUntil = untilMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        if until != newUntil { until = newUntil }
        if features != feats { features = feats }
        if pinnedChats != pins { pinnedChats = pins }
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
                guard let reply else {
                    // Failed: let a later draw ask again.
                    for u in chunk { self.asked.remove(u) }
                    return
                }
                let yes = Set((reply["plus"] as? [String]) ?? [])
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
            PlusBadgeImage(size: size)
                .accessibilityLabel("Fariin Plus")
                .accessibilityAddTraits(opensPage ? .isButton : [])
                .contentShape(Rectangle())
                .onTapGesture { if opensPage { showingPage = true } }
                .allowsHitTesting(opensPage)
                .sheet(isPresented: $showingPage) {
                    NavigationStack { PlusView() }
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
