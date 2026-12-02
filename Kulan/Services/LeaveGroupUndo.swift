import Foundation
import UIKit
import Observation

/// ⛔ LEAVING A GROUP HAS AN UNDO (owner 2026-10-25, from the reference app's "You left the group.
/// Undo" bar). Tapping Leave used to run the leave at once and close only the info page, so he sat in
/// the chat of a group he had just left. Now: the group leaves the list and the screen at once, a bar
/// says so for 5 s, and the REAL leave only runs when that time is up, or the moment the app leaves
/// the screen, so an Undo costs nothing and a close within the window cannot lose the leave.
///
/// Why delayed and not "leave now, rejoin on Undo": a private group cannot be re-entered by its
/// ex-member (only an admin adds people), so a rejoin would fail for most groups.
///
/// ⛔ DELETING HAS THE SAME UNDO (owner 2026-10-31: "it takes a bit late to delete, and there is no
/// way to undo if you change your mind within seconds"). Delete Group / Delete Channel ride the same
/// path: gone from the screen and the list at the tap, "Group deleted. Undo" for 5 s, and the real
/// delete only after that, so Undo never has anything to put back on the server.
@MainActor @Observable
final class LeaveGroupUndo {
    static let shared = LeaveGroupUndo()

    /// `unfollow`: a channel I only follow (owner 2026-11-16: leaving one showed no Undo bar; it
    /// unfollowed at the tap). Same 5 s window, then `ChannelService.unfollow`.
    /// `clearAll`: the owner's Clear Messages (owner 2026-11-21: "the undo bar counting 5 seconds,
    /// working exactly like when I leave a channel"). The chat STAYS open and in the list; only its
    /// messages are hidden (`ThreadRepository.hideForClear`), then `ChatService.clearGroupMessages`.
    /// `newsUnfollow`: News' "Remove from Chats" on a channel page (newsfeed SPEC 8.8, owner-only): the
    /// same 5 s unfollow, but the page STAYS open (its bar turns into "+ Add to News", which takes the
    /// unfollow back and moves the channel to News instead).
    enum Kind: String {
        case leave, deleteGroup, deleteChannel, unfollow, clearAll, newsUnfollow
        var isClear: Bool { self == .clearAll }
        /// The chat stays on screen and in the list while it waits (nothing is hidden).
        var keepsChat: Bool { self == .clearAll || self == .newsUnfollow }
    }

    /// Groups hidden from my lists and screens while their leave is waiting, each with the ACCOUNT that
    /// hid it.
    /// ⛔ PER ACCOUNT (owner 2026-11-05: account 2 left account 1's channel on the same phone, and after
    /// switching back to account 1 the channel was gone from its chat list for good). This used to be
    /// one set for the whole app, never cleared on an account switch, so one account's leave hid the
    /// chat from every account on the phone until the app was killed.
    private(set) var hiddenByUid: [String: String] = [:]
    /// What the signed-in account has hidden. Another account's leave never hides anything here.
    var hiddenIds: Set<String> {
        let me = AuthService.shared.uid ?? ""
        return Set(hiddenByUid.compactMap { $0.value == me ? $0.key : nil })
    }
    private func hide(_ cid: String, for uid: String? = nil) {
        hiddenByUid[cid] = uid ?? AuthService.shared.uid ?? ""
    }
    private func unhide(_ cid: String) { hiddenByUid[cid] = nil }
    /// The bar: the group that was left and can still be taken back.
    private(set) var barTitle: String?
    /// What the bar is about: a leave or a delete.
    private(set) var barKind: Kind = .leave
    /// The group's photo on the bar, so it says WHAT went (owner 2026-10-31); nil draws its initials.
    private(set) var barPhoto: String?
    /// The bar's thing is a channel: "You left the channel." (owner 2026-11-16: both said group).
    private(set) var barIsChannel = false
    /// When the bar's time runs out, for its countdown ring.
    private(set) var barEnds = Date()
    /// The chat the bar is about, so an open chat shows only its own clear's bar (`LeaveUndoBar.onlyChat`).
    private(set) var barCid: String?
    /// News "Remove from Chats" waiting or on its way, per channel (SPEC 8.8): the channel bar shows
    /// "+ Add to News" through it. Let go on Undo, on a failure, or once the unfollow has landed.
    private(set) var newsUnfollowing: Set<String> = []
    /// A News "Remove from Chats" of `cid` still inside its 5 s (it can be taken back).
    func newsUnfollowWaiting(_ cid: String) -> Bool { pending?.cid == cid && pending?.kind == .newsUnfollow }

    /// 5 s, the reference app's time (owner 2026-10-31: 8 felt long). The bar is now solid with a
    /// countdown, so it is seen at once; a swipe down sends it away early (`commit`).
    static let window: TimeInterval = 5
    /// A leave that failed when it finally ran: shown so it is never silent.
    var failure: String?
    /// The chat of a failed clear: its own open chat says it (`LeaveUndoBar.onlyChat`). Nil for the rest.
    var failureCid: String?

    @ObservationIgnored private var pending: (cid: String, title: String, kind: Kind)?
    /// A waiting clear's cut (server ms): what it hides now and what the server deletes.
    @ObservationIgnored private var pendingCut: Double = 0
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var resign: NSObjectProtocol?

    private init() {
        resign = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.commit() }
        }
        resumeLeftover()
    }

    // ⛔ A LEAVE IS NEVER LOST (audit 2026-10-25): the waiting leave is written down on the phone, so a
    // crash or a force-quit inside the 5 s runs it at the next launch, for the same account.
    private static let savedKey = "leaveGroupPending.v1"

    private func save(_ p: (cid: String, title: String, kind: Kind)?) {
        if let p, let uid = AuthService.shared.uid {
            UserDefaults.standard.set(["uid": uid, "cid": p.cid, "title": p.title, "kind": p.kind.rawValue,
                                       "cut": String(Int64(pendingCut))],
                                      forKey: Self.savedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
        }
    }

    private func resumeLeftover() {
        guard let d = UserDefaults.standard.dictionary(forKey: Self.savedKey) as? [String: String],
              let uid = d["uid"], let cid = d["cid"] else { return }
        let title = d["title"] ?? "the group"
        let kind = Kind(rawValue: d["kind"] ?? "") ?? .leave
        // A clear keeps the chat; only its messages up to the saved cut stay hidden.
        let cut = Double(d["cut"] ?? "") ?? 0
        if kind.isClear { ThreadRepository.hideForClear(cid, upToMillis: cut > 0 ? cut : nil) }
        else if kind == .newsUnfollow { newsUnfollowing.insert(cid) }
        else { hide(cid, for: uid) }
        Task { @MainActor [weak self] in
            // Signed in as that account first (up to 30 s); another account never runs it.
            for _ in 0..<60 where AuthService.shared.uid == nil {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let self else { return }
            guard AuthService.shared.uid == uid else {
                self.newsUnfollowing.remove(cid)
                if kind.isClear { ThreadRepository.showAfterClearUndo(cid) } else { self.unhide(cid) }
                if AuthService.shared.uid != nil { self.save(nil) }
                return
            }
            self.pending = (cid, title, kind)
            self.pendingCut = cut
            self.commit()
        }
    }

    /// A group or channel I deleted (owner 2026-10-29): off my list and screens at once, which closes
    /// its chat (ThreadView watches `hiddenIds`). Nothing to undo; the server already removed it.
    func closeChat(_ cid: String) { hide(cid) }
    /// Back in it (a channel followed again): it shows in the list again.
    func reopen(_ cid: String) { if pending?.cid != cid { unhide(cid) } }

    /// Hide the group now; leave for real in 5 s unless `undo()` comes first. A second leave while one
    /// is waiting commits the first straight away, so two bars never stack.
    func start(cid: String, title: String, kind: Kind = .leave) {
        if pending != nil { commit() }
        pending = (cid, title, kind)
        // A clear: the chat stays, its messages go from the screen at once (nothing dropped yet).
        pendingCut = kind.isClear ? ThreadRepository.hideForClear(cid) : 0
        save(pending)
        if kind == .newsUnfollow { newsUnfollowing.insert(cid) }
        if !kind.keepsChat { hide(cid) }
        barCid = cid
        barKind = kind
        barIsChannel = kind == .unfollow || kind == .newsUnfollow || kind == .deleteChannel
            || Conversation.Right.isChannel(cid)
        let me = AuthService.shared.uid ?? ""
        barPhoto = ConversationsRepository.shared.conversations.first { $0.id == cid }?.displayPhoto(me)
        barEnds = Date().addingTimeInterval(Self.window)
        barTitle = title
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.window * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.commit()
        }
    }

    /// Taken back: nothing was ever sent to the server, so the group simply comes back.
    func undo() {
        timer?.cancel(); timer = nil
        if let p = pending {
            // A clear: the messages come straight back, nothing was sent.
            if p.kind.isClear { ThreadRepository.showAfterClearUndo(p.cid) } else { unhide(p.cid) }
            if p.kind == .newsUnfollow { newsUnfollowing.remove(p.cid) }
        }
        pending = nil
        save(nil)
        barTitle = nil
        barCid = nil
    }

    /// The chat on screen is being left: its waiting clear runs now, as on backgrounding (owner
    /// 2026-11-21). Nothing else waiting is touched.
    func commitClear(of cid: String) {
        guard let p = pending, p.kind.isClear, p.cid == cid else { return }
        commit()
    }

    /// Run the leave. The group stays hidden through it; on a failure it comes back, with the reason.
    func commit() {
        timer?.cancel(); timer = nil
        guard let p = pending else { return }
        let cut = pendingCut
        pending = nil
        pendingCut = 0
        barTitle = nil
        barCid = nil
        // Time to finish when this runs because the app is going away (audit 2026-10-25).
        let bg = BackgroundTime(name: "group-leave")
        Task { @MainActor [weak self] in
            defer { bg.end() }
            do {
                switch p.kind {
                case .leave: try await ChatService.leaveGroup(cid: p.cid)
                case .unfollow, .newsUnfollow: try await ChannelService.unfollow(cid: p.cid)
                case .deleteGroup, .deleteChannel: try await GroupInviteService.deleteGroup(cid: p.cid)
                case .clearAll:
                    // The clear that ran at the tap before (owner 2026-11-08): the server deletes up
                    // to the cut, then this phone's copies go (`clearedOnServer`, inside the call).
                    // The cut stays on the screen, so nothing old is drawn again meanwhile.
                    try await ChatService.clearGroupMessages(cid: p.cid, before: cut)
                    ThreadRepository.clearedForMe(p.cid, atMillis: cut > 0 ? cut : ServerClock.now.timeIntervalSince1970 * 1000)
                    self?.save(nil)
                    return
                }
                self?.save(nil)
                // A channel left or deleted: its stored posts leave this phone (audit C5; a
                // follower's unfollow goes the same way through `ChannelFollows`).
                ThreadRepository.channelLeft(p.cid)
                // Leave it hidden a moment longer: the list drops it when the server's copy arrives.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.unhide(p.cid)
                self?.newsUnfollowing.remove(p.cid)
            } catch {
                // Shown and given back; not retried at every launch.
                self?.save(nil)
                if p.kind.isClear { ThreadRepository.showAfterClearUndo(p.cid) } else { self?.unhide(p.cid) }
                self?.newsUnfollowing.remove(p.cid)
                let what = p.kind.isClear ? "clear"
                    : p.kind == .newsUnfollow ? "remove"
                    : p.kind == .leave || p.kind == .unfollow ? "leave" : "delete"
                self?.failureCid = p.kind.isClear ? p.cid : nil
                self?.failure = "Couldn't \(what) \"\(p.title)\". Check your connection and try again."
            }
        }
    }
}

/// One stretch of background time, ended once whichever comes first: the work or the system's limit.
@MainActor private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
