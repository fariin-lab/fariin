import Foundation
import FirebaseFirestore

// Where ADDED's posts come from (newsfeed SPEC 6.2): the channels I follow and the channels I run,
// each with its head (`postPreview`: the newest live post's time and id) read off the channel
// document the app ALREADY listens to, so knowing "is there anything newer" costs no read.
// Stage 1: normal follows and run channels. News-only follows (stage 4) join through the same heads.

/// One channel as ADDED sees it, from its conversation document (or the `channelPublic` header,
/// which carries the same field names).
struct NewsChannelHead: Equatable {
    let cid: String
    var title: String
    var photoRef: String?
    var verified: Bool
    /// The newest live post (`postPreview.at`, cid, `postPreview.mid`); nil when the channel has no
    /// post (or the document carries no preview).
    var top: NewsPosition?
    /// Post numbers deleted lately (the last 200): rows with these `postSeq`s drop at once.
    var deletedPostSeqs: Set<Int>
    var postCount: Int
    /// The document has no usable `postPreview` but says it has posts (a channel that has not posted
    /// since the server began writing previews, 2026-11-06): its head is unknown, so the merge reads
    /// it like a channel without a live document, and it stays out of `newestKnown`.
    var topUnknown = false
    /// Stage 2: the channel's copy protection as its document says it (Protect Content), so a
    /// channel that is not in the chat list still keeps its rows from being shared or saved.
    var restrictions: NewsRestrictions = .unrestricted

    static func parse(cid: String, data: [String: Any]) -> NewsChannelHead {
        let title = ((data["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let photo = (data["avatarUrl"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // The panel's badge, never beside a Scam / Fake label (as the app shows it).
        let label = ((data["mod"] as? [String: Any])?["label"] as? String) ?? ""
        let verified = NewsPostFilter.flag(data["verified"]) && label.isEmpty
        var top: NewsPosition? = nil
        if let pv = data["postPreview"] as? [String: Any], let mid = pv["mid"] as? String, !mid.isEmpty,
           !mid.contains("!"), let ms = NewsTime.ms(pv["at"]) {
            top = NewsPosition(ms: ms, cid: cid, mid: mid)
        }
        let deleted = ((data["deletedPostSeqs"] as? [Any]) ?? []).compactMap { SafeNum.count($0) }
        let count = SafeNum.count(data["postCount"]) ?? 0
        return NewsChannelHead(cid: cid, title: title.isEmpty ? "Channel" : String(title.prefix(128)), photoRef: photo,
                               verified: verified, top: top, deletedPostSeqs: Set(deleted),
                               postCount: count, topUnknown: top == nil && count > 0,
                               restrictions: NewsRestrictions.parse(doc: data))
    }

    var ref: NewsChannelRef {
        NewsChannelRef(cid: cid, title: title, photoRef: photoRef, photoUrl: nil, verified: verified,
                       colorIndex: NewsChannelRef.paletteIndex(for: cid))
    }
}

/// The channel set right now, from the live lists (no reads).
struct NewsSourceSnapshot: Equatable {
    /// Channels with a head known from a live document.
    var heads: [String: NewsChannelHead] = [:]
    /// Channels in the set whose live document is not here (past the live slots, or a run channel
    /// drawn from the disk copy): their heads are read with `NewsFirestore.head` (5 min throttle).
    var missing: [String] = []
    /// A name for a missing channel until its head is read (the chat list's copy).
    var fallbackTitles: [String: String] = [:]
    /// Every channel in the set.
    var ids: Set<String> = []
    /// Both lists have answered at least once, so a channel absent from `ids` really left the set.
    var loaded = false
}

@MainActor enum NewsAddedSources {
    static func snapshot(me: String) -> NewsSourceSnapshot {
        var s = NewsSourceSnapshot()
        let follows = ChannelFollows.shared
        let repo = ConversationsRepository.shared
        // News Settings (2026-12-08): archived channels and the picked folders.
        let settings = NewsSettings.shared
        let nowMs = Date().timeIntervalSince1970 * 1000
        let narrowed = !settings.includeArchived || !settings.folderIds.isEmpty
        let rows: [String: Conversation] = narrowed
            ? Dictionary(repo.conversations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        for (cid, entry) in follows.entries where !cid.isEmpty {
            if narrowed, !settings.allows(cid, conv: rows[cid], archived: entry.archived, me: me, nowMs: nowMs) { continue }
            s.ids.insert(cid)
            if let raw = follows.newsRawDoc(cid) {
                s.heads[cid] = NewsChannelHead.parse(cid: cid, data: raw)
            } else {
                s.missing.append(cid)
            }
        }
        for c in repo.conversations where c.isChannel && c.users.contains(me) && !s.ids.contains(c.id) {
            if narrowed, !settings.allows(c.id, conv: c, archived: c.isArchived(me), me: me, nowMs: nowMs) { continue }
            s.ids.insert(c.id)
            if let raw = repo.newsRawDoc(c.id) {
                s.heads[c.id] = NewsChannelHead.parse(cid: c.id, data: raw)
            } else {
                s.missing.append(c.id)
                if !c.title.isEmpty { s.fallbackTitles[c.id] = c.title }
            }
        }
        s.missing.sort()
        s.loaded = follows.newsListLoaded && repo.hasLoaded
        return s
    }
}

/// ADDED's Firestore reads. Every query asks the server (`source: .server`): a cache answer could
/// be missing posts and must never count as "nothing more" (SPEC 6.2).
enum NewsFirestore {
    private static func isRefusal(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == FirestoreErrorDomain
            && (e.code == FirestoreErrorCode.permissionDenied.rawValue || e.code == FirestoreErrorCode.notFound.rawValue)
    }

    /// What a head read found.
    enum HeadRead {
        case head(NewsChannelHead)
        /// Neither document exists or both refuse me: nothing of this channel can be read.
        case gone
        /// Network or server trouble: ask again later.
        case failed
    }

    /// A channel's head from its document; a follower the full document refuses reads the
    /// `channelPublic` header (same names).
    static func head(cid: String) async -> HeadRead {
        let db = FirestoreHub.db
        do {
            let snap = try await db.collection("conversations").document(cid).getDocument(source: .server)
            if snap.exists, let data = snap.data() { return .head(NewsChannelHead.parse(cid: cid, data: data)) }
        } catch {
            guard isRefusal(error) else { return .failed }
        }
        do {
            let snap = try await db.collection("channelPublic").document(cid).getDocument(source: .server)
            guard snap.exists, let data = snap.data() else { return .gone }
            return .head(NewsChannelHead.parse(cid: cid, data: data))
        } catch {
            return isRefusal(error) ? .gone : .failed
        }
    }

    /// The message documents `mids` of channel `cid` as the server has them now (missing ones are
    /// absent from the answer). nil = the read failed (keep the rows as they are).
    static func messages(cid: String, mids: [String]) async -> [String: [String: Any]]? {
        guard !mids.isEmpty else { return [:] }
        let col = FirestoreHub.db.collection("conversations").document(cid).collection("messages")
        var out: [String: [String: Any]] = [:]
        var i = 0
        while i < mids.count {
            let chunk = Array(mids[i..<min(i + 30, mids.count)])
            i += 30
            do {
                let snap = try await col.whereField(FieldPath.documentID(), in: chunk).getDocuments(source: .server)
                if snap.metadata.isFromCache { return nil }
                for d in snap.documents { out[d.documentID] = d.data() }
            } catch {
                // A refused channel: every row of it goes (as if its docs were missing).
                if isRefusal(error) { return [:] }
                return nil
            }
        }
        return out
    }
}

/// The merge's fetcher on Firestore: a channel's messages by `createdAt`, filtered and built into
/// rows off the main thread.
struct NewsFirestorePageFetcher: NewsPageFetching {
    /// The channel faces for the rows (a page never reads the channel document).
    let channels: [String: NewsChannelRef]

    func page(cid: String, direction: NewsMergeDirection, boundary: NewsPosition?, limit: Int) async
        -> Result<NewsChannelPage, NewsPageFailure> {
        let col = FirestoreHub.db.collection("conversations").document(cid).collection("messages")
        let query: Query
        switch direction {
        case .older:
            // `createdAt < b.ms + 1`: the ms bound is loose on purpose (createdAt has microseconds);
            // the pk test below keeps only rows strictly past the boundary (SPEC 3.1).
            if let b = boundary {
                query = col.whereField("createdAt", isLessThan: NewsTime.timestamp(ms: b.ms + 1))
                    .order(by: "createdAt", descending: true).limit(to: limit)
            } else {
                query = col.order(by: "createdAt", descending: true).limit(to: limit)
            }
        case .newer:
            guard let b = boundary else { return .success(NewsChannelPage(posts: [], rawCount: 0, lastRaw: nil)) }
            query = col.whereField("createdAt", isGreaterThanOrEqualTo: NewsTime.timestamp(ms: b.ms))
                .order(by: "createdAt").limit(to: limit)
        }
        let snap: QuerySnapshot
        do {
            snap = try await query.getDocuments(source: .server)
        } catch {
            let e = error as NSError
            if e.domain == FirestoreErrorDomain,
               e.code == FirestoreErrorCode.permissionDenied.rawValue || e.code == FirestoreErrorCode.notFound.rawValue {
                return .failure(.blocked)
            }
            return .failure(.network)
        }
        if snap.metadata.isFromCache { return .failure(.network) }
        let channel = channels[cid] ?? NewsChannelRef(cid: cid, title: "Channel", photoRef: nil, photoUrl: nil,
                                                      verified: false, colorIndex: nil)
        let now = NewsTime.nowMs()
        var posts: [NewsPost] = []
        var lastRaw: NewsPosition? = nil
        for doc in snap.documents {
            let data = doc.data()
            if let ms = NewsTime.ms(data["createdAt"]), !doc.documentID.contains("!") {
                lastRaw = NewsPosition(ms: ms, cid: cid, mid: doc.documentID)
            }
            guard let p = NewsPostBuilder.build(cid: cid, mid: doc.documentID, data: data, channel: channel, nowMs: now)
            else { continue }
            switch direction {
            case .older: if let b = boundary, !(p.pos < b) { continue }
            case .newer: if let b = boundary, !(b < p.pos) { continue }
            }
            posts.append(p)
        }
        return .success(NewsChannelPage(posts: posts, rawCount: snap.documents.count, lastRaw: lastRaw))
    }
}
