import Foundation
import Observation
import FirebaseFunctions

/// Where a channel stands for me after a News change (newsfeed SPEC 5.2, 8.8).
enum NewsChannelStatus: String, Codable, Equatable {
    /// Not followed at all.
    case none
    /// A light follow: in Added, not in Chats.
    case newsOnly
    /// A normal follow (in Chats).
    case chats

    /// The `setChannelNews` answer's `status` (SPEC 5.2) as a place. `news`, `demoted`, `already` (for
    /// an On call): News only. `member`: a member or admin, or (for an Off call) a racing Add to
    /// Chats won: Chats. `removed`, `none`: not followed. Anything else: nil (the listener decides).
    static func fromServer(_ status: String, on: Bool) -> NewsChannelStatus? {
        switch status {
        case "news", "demoted": return .newsOnly
        case "already": return on ? .newsOnly : nil
        case "member", "following": return .chats
        case "removed", "none": return NewsChannelStatus.none
        default: return nil
        }
    }
}

extension NewsError {
    /// A callable failure in the server's words (`details.reason`, SPEC 5.1/5.2). No reason: the
    /// network (unreachable, deadline) or a retry.
    init(channelError error: Error) {
        if let e = error as? NewsError { self = e; return }
        self = NewsError(reason: Self.channelReason(for: error as NSError))
    }

    private static func channelReason(for ns: NSError) -> Reason {
        if ns.domain == FunctionsErrorDomain {
            let d = ns.userInfo[FunctionsErrorDetailsKey] as? [String: Any] ?? [:]
            switch d["reason"] as? String {
            case "NEWS_OFF": return .off
            case "NEWS_PRIVATE": return .private
            case "NEWS_BANNED": return .banned
            case "NEWS_GONE": return .gone
            case "NEWS_RATE": return .rate
            case "NEWS_RETRY": return .retry
            default:
                // No reason named: the same mapping as `NewsError(_:)` (lane D3, NewsAPI), so the bar
                // and the feed say the same thing for the same refusal.
                switch FunctionsErrorCode(rawValue: ns.code) {
                case .unavailable?, .deadlineExceeded?, .internal?, .unknown?, .aborted?, .cancelled?: return .network
                case .resourceExhausted?: return .rate
                case .permissionDenied?, .unauthenticated?: return .off
                case .notFound?: return .gone
                default: return .retry
                }
            }
        }
        return ns.domain == NSURLErrorDomain ? .network : .retry
    }

    /// The channel bar's toast for this failure (SPEC 8.8).
    var barWords: String {
        switch reason {
        case .private: return "This channel can't be added to News"
        case .banned: return "You're banned from this channel."
        case .gone: return "This channel is no longer available."
        case .rate: return "Try again later"
        case .off: return "News isn't available."
        case .network: return "No internet connection. Try again."
        case .retry: return "Couldn't change that. Try again."
        }
    }
}

/// "Added to News" light follows (newsfeed SPEC 5.2, 6.8). Stage 4.
@MainActor @Observable final class NewsChannelNews {
    static let shared = NewsChannelNews()

    private var fn: Functions { Functions.functions(region: "me-central1") }

    /// Channel ids followed for News only, live from ChannelFollows.
    var newsOnly: Set<String> { ChannelFollows.shared.newsOnly }

    /// Where `cid` stands now, from the follow listener (the server's yes may be a moment ahead).
    func status(_ cid: String) -> NewsChannelStatus {
        guard let e = ChannelFollows.shared.allIncludingNews[cid] else { return NewsChannelStatus.none }
        return e.news ? .newsOnly : .chats
    }

    /// `on`: Move to News (a normal follower: demote). Off: Remove from News (a News-only follower
    /// only; the server leaves a racing Add to Chats alone). "+ Add to News" goes through
    /// `addToNews` instead, which can never demote.
    /// Throws `NewsError`. The follow list's listener brings the change; the bar waits for it
    /// (`NewsBarState`).
    func setNews(cid: String, on: Bool) async throws -> NewsChannelStatus {
        let before = status(cid)
        // A removed follower is one less; a demote moves nobody.
        let delta = on ? (before == .none ? 1 : 0) : (before == .newsOnly ? -1 : 0)
        let s = try await call("setChannelNews", ["cid": cid, "news": on], cid: cid, delta: delta)
        return NewsChannelStatus.fromServer(s, on: on) ?? (on ? .newsOnly : NewsChannelStatus.none)
    }

    /// "+ Add to News" (SPEC 5.1): `followChannel {cid, news: true}`, a new light follow or nothing.
    /// Unlike `setChannelNews` it never demotes: a follower the listener has not shown yet (the
    /// Follow went through, its entry is still on the way) is "already" and stays in Chats.
    /// Nil: "already" (any follow or a member; the listener says which). Throws `NewsError`.
    func addToNews(cid: String) async throws -> NewsChannelStatus? {
        let delta = status(cid) == .none ? 1 : 0
        let s = try await call("followChannel", ["cid": cid, "news": true], cid: cid, delta: delta)
        return s == "news" ? .newsOnly : nil
    }

    /// One gated call. A brand-new follower is one more on the channel's count, a removed one is one
    /// less: shown at once the way Follow does it, taken back on a failure; the answer's own numbers
    /// (`countNow`) replace the guess, an "already" included.
    private func call(_ name: String, _ payload: [String: Any], cid: String, delta: Int) async throws -> String {
        guard NewsFeature.isOn else { throw NewsError(reason: .off) }
        guard NetworkState.shared.isOnline else { throw NewsError(reason: .network) }
        let base = ChannelFollows.shared.liveDoc(cid)?.followerCount
            ?? GroupDirectory.cachedPreview(name: nil, cid: cid)?.followerCount
        if delta != 0 { ChannelCountBias.note(cid, base: base, delta: delta) }
        do {
            let r = try await fn.httpsCallable(name).call(payload)
            let data = r.data as? [String: Any] ?? [:]
            await ChannelService.adoptServerCount(cid, r: data)
            return (data["status"] as? String) ?? ""
        } catch {
            if delta != 0 { ChannelCountBias.note(cid, base: base, delta: -delta) }
            throw NewsError(channelError: error)
        }
    }
}
