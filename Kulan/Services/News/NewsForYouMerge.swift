import Foundation
import CoreGraphics

/// For you's list maths (newsfeed SPEC 6.4), pure so the tests run it: merging a server batch into
/// the rows, the open-refresh rule and the fresh-posts "seen" rule.
enum NewsForYouMerge {
    /// A refresh trims the list to this many items (load more never trims: it would undo itself).
    static let memoryCap = 600
    /// The open refresh waits this long after the last one (SPEC 6.4, ours: 10 min).
    static let openInterval: TimeInterval = 600

    struct Outcome: Equatable {
        var items: [NewsItem]
        /// New posts the batch added.
        var added: Int
        /// pks of the batch's new posts from its top down to its first already known post.
        var fresh: [String]
    }

    static func isInterests(_ item: NewsItem) -> Bool {
        if case .interests = item { return true }
        return false
    }

    /// The rows without gone / hidden posts and without status rows.
    static func filtered(_ items: [NewsItem], gone: Set<String>, hiddenChannels: Set<String>,
                         hiddenPostKeys: Set<String>) -> [NewsItem] {
        items.filter { item in
            switch item {
            case .post(let p):
                return !gone.contains(p.pk) && !hiddenChannels.contains(p.channel.cid) && !hiddenPostKeys.contains(p.pk)
            case .interests, .hidden:
                return true
            case .status:
                return false
            }
        }
    }

    /// `batch` merged into `existing`. Refresh = new posts on top (posts already present take the new
    /// rec); load more = new posts at the end. The interests block: only one, and only where the server
    /// placed it (SPEC 7.3: the marker comes while fewer than 3 interests are picked); a refresh never
    /// moves an existing block (a refresh batch's block goes just after its new posts when there is
    /// none); a load-more batch's block replaces the old one. Never added while `interestsAllowed` is
    /// false. `dropOldBlock` (3 or more interests picked): a block kept from before goes unless this
    /// batch sent one.
    static func merge(existing: [NewsItem], batch: [NewsItem], gone: Set<String>, hiddenChannels: Set<String>,
                      hiddenPostKeys: Set<String>, refresh: Bool, interestsAllowed: Bool,
                      dropOldBlock: Bool = false) -> Outcome {
        var kept = filtered(existing, gone: gone, hiddenChannels: hiddenChannels, hiddenPostKeys: hiddenPostKeys)
        var known: [String: Int] = [:]
        for (i, item) in kept.enumerated() {
            switch item {
            case .post(let p): known[p.pk] = i
            case .hidden(let h): known[h.post.pk] = i
            default: break
            }
        }
        var newItems: [NewsItem] = []
        var seen = Set<String>()
        var fresh: [String] = []
        var freshOpen = true
        var batchMarker = false
        var markerAfter = 0
        for item in batch {
            switch item {
            case .post(let p):
                guard !gone.contains(p.pk), !hiddenChannels.contains(p.channel.cid), !hiddenPostKeys.contains(p.pk),
                      seen.insert(p.pk).inserted else { continue }
                if let i = known[p.pk] {
                    if refresh, case .post(var old) = kept[i], let rec = p.rec {
                        old.rec = rec
                        kept[i] = .post(old)
                    }
                    freshOpen = false
                    continue
                }
                if freshOpen { fresh.append(p.pk) }
                newItems.append(.post(p))
            case .interests:
                if !batchMarker {
                    batchMarker = true
                    markerAfter = newItems.count
                }
            case .status, .hidden:
                continue
            }
        }
        let added = newItems.count
        if dropOldBlock, !batchMarker { kept.removeAll(where: isInterests) }
        var result: [NewsItem]
        if refresh {
            var top = newItems
            if interestsAllowed, batchMarker, !kept.contains(where: isInterests) { top.append(.interests) }
            result = top + kept
            if result.count > memoryCap { result = Array(result.prefix(memoryCap)) }
        } else {
            var tail = newItems
            if interestsAllowed, batchMarker {
                kept.removeAll(where: isInterests)
                tail.insert(.interests, at: min(markerAfter, tail.count))
            }
            result = kept + tail
        }
        return Outcome(items: result, added: added, fresh: refresh ? fresh : [])
    }

    enum OpenAction: Equatable {
        /// The disk copy is not read yet.
        case wait
        /// No posts: the first load (it counts as a refresh).
        case firstLoad
        case skip
        case refresh
    }

    /// The open refresh rule (SPEC 6.4): cache not read -> wait; no posts -> first load; a refresh in
    /// flight -> skip; the last refresh under 10 min ago (and not in the future) -> skip; else refresh.
    static func openAction(snapshotRead: Bool, postCount: Int, refreshing: Bool, lastRefreshAt: Date?,
                           now: Date) -> OpenAction {
        guard snapshotRead else { return .wait }
        if refreshing { return .skip }
        if postCount == 0 { return .firstLoad }
        if let last = lastRefreshAt {
            let d = now.timeIntervalSince(last)
            if d >= 0 && d < openInterval { return .skip }
        }
        return .refresh
    }

    /// Fresh posts the user has seen (SPEC 6.4): `rows` are the post rows on the list in order with
    /// their frames. When the list's first post's top is on screen (+-0.5) every fresh post is seen;
    /// else every fresh post at or below the topmost wholly visible row.
    static func seen(fresh: Set<String>, rows: [(pk: String, frame: CGRect)], viewport: CGRect) -> Set<String> {
        guard !fresh.isEmpty, let first = rows.first else { return [] }
        if first.frame.minY >= viewport.minY - 0.5, first.frame.minY <= viewport.maxY + 0.5 { return fresh }
        guard let top = rows.firstIndex(where: {
            $0.frame.minY >= viewport.minY - 0.5 && $0.frame.maxY <= viewport.maxY + 0.5
        }) else { return [] }
        var out = Set<String>()
        for row in rows[top...] where fresh.contains(row.pk) { out.insert(row.pk) }
        return out
    }
}
