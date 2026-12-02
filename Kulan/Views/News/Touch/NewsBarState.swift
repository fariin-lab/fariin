import Foundation

/// What the channel page's News bar knows from the listeners (newsfeed SPEC 8.8). Built by
/// `NewsChannelBar`; pure, so `NewsBarState` can be unit-tested without Firebase.
struct NewsBarFacts: Equatable {
    enum Follow: Equatable {
        /// Not following.
        case none
        /// A light follow (in News, not in Chats).
        case newsOnly
        /// A normal follow (in Chats).
        case chats
        /// In `users` (a member or admin of the channel).
        case member
    }

    var follow: Follow
    /// A public broadcast channel opened without an invite code and needing no approval: the only kind
    /// that can be added to News (SPEC 5.1, M40). Everything else keeps today's Follow / Apply bar.
    var canAddToNews: Bool
    /// Banned or kicked: today's bar (it says so).
    var banned: Bool
    var muted: Bool
    var archived: Bool
    /// A News "Remove from Chats" waiting in its 5 s or on its way (`LeaveGroupUndo.newsUnfollowing`).
    var removingFromChats: Bool
}

/// The bar's label, words only (owner 2026-11-16: no icons in the label).
enum NewsBarLabel: Equatable {
    /// Not a News case: today's bar, exactly.
    case legacy
    case addToNews
    case addedToNews
    case addedToChats

    var text: String {
        switch self {
        case .legacy: return ""
        case .addToNews: return "+ Add to News"
        case .addedToNews: return "Added to News \u{203A}"
        case .addedToChats: return "Added to Chats \u{203A}"
        }
    }

    /// "+ Add to News" is the filled call to action; the Added states are plain glass.
    var filled: Bool { self == .addToNews }
}

/// What a tap asked for. Each has its own settle rule (SPEC 8.8, the reference app's priority order).
enum NewsBarIntent: Equatable {
    case addNews
    case addChats
    case removeNews
    case demote

    /// The label shown from the tap until the listener agrees (or the wait runs out).
    var shows: NewsBarLabel {
        switch self {
        case .addNews, .demote: return .addedToNews
        case .addChats: return .addedToChats
        case .removeNews: return .addToNews
        }
    }

    /// The listener now agrees with what was asked.
    func settled(by f: NewsBarFacts) -> Bool {
        switch self {
        case .addNews, .demote: return f.follow == .newsOnly
        case .addChats: return f.follow == .chats || f.follow == .member
        case .removeNews: return f.follow == .none
        }
    }
}

/// THE CHANNEL BAR'S STATE MACHINE (newsfeed SPEC 8.8, M73). Pure, with the clock passed in.
///   • A tap starts one request; further taps are ignored until it answers (`isBusy`).
///   • From the tap the label shows what was asked. After a yes it keeps showing it until the follow
///     listener agrees, or `settleWait` (5 s) after the answer, then the listener's truth.
///   • A no drops the request at once (the truth again; the caller shows the toast).
struct NewsBarState: Equatable {
    struct Pending: Equatable {
        var intent: NewsBarIntent
        var startedAt: Date
        /// When the server answered yes; nil while the request runs.
        var answeredAt: Date?
    }

    static let settleWait: TimeInterval = 5

    private(set) var pending: Pending?

    init() {}

    /// A request is on its way: taps do nothing.
    var isBusy: Bool { pending != nil && pending?.answeredAt == nil }

    /// What the listeners alone say.
    static func truth(_ f: NewsBarFacts) -> NewsBarLabel {
        if f.banned { return .legacy }
        switch f.follow {
        case .member: return .addedToChats
        case .chats: return f.removingFromChats ? .addToNews : .addedToChats
        case .newsOnly: return .addedToNews
        case .none: return f.canAddToNews ? .addToNews : .legacy
        }
    }

    /// The label to draw now.
    func label(_ f: NewsBarFacts) -> NewsBarLabel {
        if let p = pending { return p.intent.shows }
        return Self.truth(f)
    }

    /// A tap. False (and nothing changes) while another request runs.
    @discardableResult
    mutating func begin(_ intent: NewsBarIntent, now: Date) -> Bool {
        guard !isBusy else { return false }
        pending = Pending(intent: intent, startedAt: now, answeredAt: nil)
        return true
    }

    /// The server answered the running request.
    mutating func answered(ok: Bool, facts: NewsBarFacts, now: Date) {
        guard var p = pending, p.answeredAt == nil else { return }
        guard ok else { pending = nil; return }
        p.answeredAt = now
        pending = p
        observe(facts, now: now)
    }

    /// The listeners moved, or the clock did: let go of an answered request once they agree or the
    /// wait is over.
    mutating func observe(_ f: NewsBarFacts, now: Date) {
        guard let p = pending, let at = p.answeredAt else { return }
        if p.intent.settled(by: f) || now.timeIntervalSince(at) >= Self.settleWait { pending = nil }
    }

    /// When `observe` must run again even if nothing else changes (nil: no wait running).
    var nextDeadline: Date? {
        pending?.answeredAt.map { $0.addingTimeInterval(Self.settleWait) }
    }
}
