import Foundation

// ADDED's merge engine (newsfeed SPEC 6.2, "ChannelCursorMerge"): one page of the newest-first
// timeline across every channel I follow or run, read lazily, a few posts per channel at a time.
//
// The trick that keeps it cheap: each channel's newest post time (`postPreview`) is already on the
// channel document the app listens to, so a channel is only asked for posts while its head can still
// beat what the merge would hand out next. Pages of 5 per channel; 100 posts over 40 channels is
// about 110-140 reads, not 400.
//
// Pure apart from the fetcher, which is a protocol so the tests drive it with fake channels.

enum NewsMergeDirection: Equatable { case older, newer }

/// One channel's answer: the posts the filter kept (built rows, strictly beyond the asked boundary,
/// in the asked direction's order: newest first for `.older`, oldest first for `.newer`), how many
/// documents the query returned (filtered ones too) and the farthest of those (the next cursor).
struct NewsChannelPage: Equatable {
    var posts: [NewsPost]
    var rawCount: Int
    var lastRaw: NewsPosition?
}

enum NewsPageFailure: Error, Equatable {
    /// permission-denied / not-found: this channel is skipped for this window (retried on reload).
    case blocked
    /// Network, a server hiccup, or an answer that came from the cache (never "exhausted").
    case network
}

protocol NewsPageFetching: Sendable {
    /// `.older`: posts with pk < `boundary` (nil = from the newest), newest first.
    /// `.newer`: posts with pk > `boundary`, oldest first. At most `limit` documents read.
    func page(cid: String, direction: NewsMergeDirection, boundary: NewsPosition?, limit: Int) async
        -> Result<NewsChannelPage, NewsPageFailure>
}

/// A channel the merge may read: its id and its head (`postPreview` position), nil when unknown.
struct NewsMergeSource: Equatable {
    let cid: String
    let top: NewsPosition?
}

struct NewsMergeOutcome: Equatable {
    /// In list order (newest first) for both directions.
    var posts: [NewsPost] = []
    /// The page failed (a network error, or every channel touched was refused): keep the old window.
    var failed = false
    /// Channels refused this window (their rows drop).
    var blocked: Set<String> = []
    /// `.newer`: channels whose posts past the boundary were ALL read and handed out (SPEC 6.2
    /// checkedTop). `.older`: channels with nothing older left.
    var exhausted: Set<String> = []
    /// Something is left past the page (more older / more newer).
    var moreRemain = false
    /// The page stopped at a cap (refills or read budget) rather than running dry.
    var capped = false
    /// Documents billed (an empty answer bills 1).
    var reads = 0
}

enum ChannelCursorMerge {
    /// Documents asked per channel per query (ref uses small pages too).
    static let perChannelLimit = 5
    /// The first read plus 3 refills per channel per page. A refill that kept nothing while the page
    /// is still empty (a run of deleted posts or pin notices) is not counted: the read budget alone
    /// ends that, so a page never comes back empty while posts are still below.
    static let maxFetchesPerChannel = 4
    /// Reads per page; at the cap the page ends with what it has.
    static let readBudget = 300
    /// Queries in flight at once.
    static let maxInFlight = 6

    private struct Lane {
        let cid: String
        let top: NewsPosition?
        var buf: [NewsPost] = []
        var cursor: NewsPosition?      // the farthest raw doc read so far (nil = not read yet)
        var fetched = 0
        /// Fetches counted toward `maxFetchesPerChannel`.
        var charged = 0
        var exhausted = false
        var dead = false
    }

    /// nil = +infinity (older from the newest).
    private static func less(_ a: NewsPosition?, _ b: NewsPosition?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case (nil, _): return false
        case (_, nil): return true
        case let (x?, y?): return x < y
        }
    }

    static func run(direction: NewsMergeDirection, boundary: NewsPosition?, limit: Int,
                    sources: [NewsMergeSource], fetcher: NewsPageFetching) async -> NewsMergeOutcome {
        var out = NewsMergeOutcome()
        guard limit > 0 else { return out }
        if direction == .newer, boundary == nil { return out }   // nothing is newer than +infinity
        // One lane per channel, each cid once. `.newer` only asks channels whose head is past the
        // boundary (or unknown); `.older` skips channels whose known head is not below... nothing:
        // a head at or above the boundary still has older posts.
        var seen = Set<String>()
        var lanes: [Lane] = []
        for s in sources where !s.cid.isEmpty && seen.insert(s.cid).inserted {
            if direction == .newer, let top = s.top, let b = boundary, !(b < top) { continue }
            lanes.append(Lane(cid: s.cid, top: s.top))
        }
        guard !lanes.isEmpty else { return out }

        var picked: [NewsPost] = []
        var touched = 0, refused = 0
        var pickedIds = Set<String>()

        while picked.count < limit {
            // The best known post across buffers, and the lanes that could still beat it.
            var bestIdx: Int? = nil
            for i in lanes.indices where !lanes[i].dead {
                guard let head = lanes[i].buf.first else { continue }
                if let b = bestIdx {
                    let cur = lanes[b].buf[0].pos
                    let better = direction == .older ? (cur < head.pos) : (head.pos < cur)
                    if better { bestIdx = i }
                } else { bestIdx = i }
            }
            let bestPos = bestIdx.map { lanes[$0].buf[0].pos }
            // An unread lane's bound: `.older` = min(head, boundary) (nil = +inf); a read lane with an
            // empty buffer: its cursor. `.newer`: the boundary / cursor (the next post is just past it).
            var needs: [(idx: Int, bound: NewsPosition?)] = []
            for i in lanes.indices {
                let l = lanes[i]
                guard !l.dead, l.buf.isEmpty, !l.exhausted else { continue }
                let bound: NewsPosition?
                if direction == .older {
                    if l.fetched == 0 {
                        if let t = l.top { bound = less(t, boundary) ? t : boundary } else { bound = boundary }
                    } else { bound = l.cursor }
                    if let bp = bestPos, !less(bp, bound) { continue }   // cannot beat the best: wait
                } else {
                    bound = l.fetched == 0 ? boundary : l.cursor
                    if let bp = bestPos, let bd = bound, !(bd < bp) { continue }
                }
                needs.append((i, bound))
            }
            if needs.isEmpty {
                guard let b = bestIdx else { break }   // every lane dry
                let p = lanes[b].buf.removeFirst()
                if pickedIds.insert(p.pk).inserted { picked.append(p) }
                continue
            }
            // Read the lanes that matter most first (closest to the front of the page).
            let open = needs.filter { lanes[$0.idx].charged < maxFetchesPerChannel }
            if open.count < needs.count || out.reads >= readBudget {
                out.capped = true
                break
            }
            let ordered = open.sorted { a, b in
                direction == .older ? less(b.bound, a.bound) : less(a.bound, b.bound)
            }
            // Nothing in hand yet: only as many lanes as the page could need at 5 a read (the best
            // heads first), so a few busy channels fill a page without asking every quiet one.
            let need = limit - picked.count
            let width = bestPos == nil
                ? max(1, min(maxInFlight, (need + perChannelLimit - 1) / perChannelLimit)) : maxInFlight
            let batch = Array(ordered.prefix(width))
            let asks: [(idx: Int, cid: String, from: NewsPosition?)] = batch.map {
                (idx: $0.idx, cid: lanes[$0.idx].cid, from: lanes[$0.idx].fetched == 0 ? boundary : lanes[$0.idx].cursor)
            }
            let answers = await withTaskGroup(of: (Int, Result<NewsChannelPage, NewsPageFailure>).self,
                                              returning: [(Int, Result<NewsChannelPage, NewsPageFailure>)].self) { group in
                for a in asks {
                    group.addTask {
                        (a.idx, await fetcher.page(cid: a.cid, direction: direction, boundary: a.from, limit: ChannelCursorMerge.perChannelLimit))
                    }
                }
                var got: [(Int, Result<NewsChannelPage, NewsPageFailure>)] = []
                for await r in group { got.append(r) }
                return got
            }
            var networkDown = false
            for (idx, res) in answers {
                touched += lanes[idx].fetched == 0 ? 1 : 0
                switch res {
                case .failure(.blocked):
                    lanes[idx].dead = true
                    lanes[idx].buf = []
                    out.blocked.insert(lanes[idx].cid)
                    refused += 1
                case .failure(.network):
                    networkDown = true
                case .success(let page):
                    let from = lanes[idx].fetched == 0 ? boundary : lanes[idx].cursor
                    lanes[idx].fetched += 1
                    out.reads += max(1, page.rawCount)
                    // Only rows strictly past where this lane stands (the fetcher's ms bound is loose).
                    let fresh = page.posts.filter { p in
                        guard !pickedIds.contains(p.pk) else { return false }
                        if direction == .older { return from == nil || p.pos < from! }
                        return from.map { $0 < p.pos } ?? false
                    }
                    lanes[idx].buf.append(contentsOf: fresh)
                    lanes[idx].buf.sort { direction == .older ? $1.pos < $0.pos : $0.pos < $1.pos }
                    // Progress: the farthest raw doc moved past the lane's cursor. A full page that did
                    // not move (posts piled in one millisecond) ends the lane rather than looping.
                    let moved: Bool = {
                        guard let last = page.lastRaw else { return false }
                        if direction == .older { return from == nil || last < from! }
                        return from.map { $0 < last } ?? false
                    }()
                    if moved { lanes[idx].cursor = page.lastRaw }
                    lanes[idx].exhausted = page.rawCount < perChannelLimit || !moved
                    if !(fresh.isEmpty && picked.isEmpty && moved) { lanes[idx].charged += 1 }
                }
            }
            if networkDown {
                out.failed = true
                return out
            }
            if touched > 0, refused == touched, picked.isEmpty, lanes.allSatisfy({ $0.dead }) {
                out.failed = true
                return out
            }
        }

        out.posts = direction == .older ? picked : picked.reversed()
        for l in lanes where !l.dead {
            if l.exhausted && l.buf.isEmpty { out.exhausted.insert(l.cid) } else { out.moreRemain = true }
        }
        if out.capped { out.moreRemain = true }
        return out
    }
}
