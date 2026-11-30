import Foundation
import CryptoKit
import FirebaseAuth
import FirebaseFirestore

/// ⛔ CUSTOM EMOJI IN A CHAT LIST ROW THE PHONE HAS NO COPY OF (owner 2026-11-29: a channel he
/// follows showed "⭐⭐⭐⭐ test ⭐⭐⭐⭐", the alt emoji, "sometimes").
///
/// The row learns which ⭐ is a custom emoji from the phone's own copy of the newest message
/// (`LocalMessageDB.Summary.customEmoji`) or from the notification extension's note
/// (`NotifEmoji.last`). A newest message the phone never stored and never got a push for (a muted
/// chat, a channel, a push without fmt) has neither, so the row kept its ⭐.
///
/// This reads that chat's newest message ONCE (`conversations/{cid}/messages`, newest `createdAt`,
/// limit 1, the same path and order the open chat's window uses), opens it the way the chat does
/// (`Message(id:data:cid:crypto:)`, which decrypts the text and the sealed fmt), and keeps its custom
/// emoji in memory per chat and words. Only when its words are the row's words; otherwise the answer
/// is "none" for those words, as no one can tell a custom ⭐ from a typed one.
/// One read in flight per chat; a failed read is not tried again for 30 s. Nothing is drawn here.
///
/// ⛔ FIRST FRAME AFTER A COLD START (owner 2026-11-30: the row showed ⭐ for about a second, then
/// the custom emoji). The phone's summaries (`ConversationsRepository.localSummaries`) are read
/// from the database after the list's first frame, and this class's answers were memory only, so
/// right after a launch no source knew which ⭐ were custom. Every answer the row settles on, from
/// any source (`remember`), is also kept on disk per account and chat, for the newest words only
/// (`Memo`: a hash of the words, never the words), and read back once, at the first row.
@MainActor
final class ListCustomEmoji {
    static let shared = ListCustomEmoji()

    /// uid|cid|words -> the custom emoji in the words (empty = none).
    private var cache: [String: [TextLink]] = [:]
    /// cid -> who waits for the read in flight (each row's repaint).
    private var waiting: [String: [() -> Void]] = [:]
    /// uid|cid|words -> when a read for them last failed (system uptime).
    private var failedAt: [String: TimeInterval] = [:]
    private static let cacheCap = 300
    private static let retryAfter: TimeInterval = 30

    private init() {}

    // MARK: The last answer per chat, kept across launches

    private struct Memo: Codable, Equatable {
        /// SHA-256 of cid + words (the words themselves never go to this file).
        var h: String
        var links: [TextLink]
    }
    /// uid|cid -> the custom emoji of that chat's newest words the row last showed.
    private lazy var memos: [String: Memo] = Self.readMemos()
    private var memoSaveQueued = false
    private static let memoCap = 400
    private static let memoQueue = DispatchQueue(label: "ListCustomEmoji.memo", qos: .utility)

    private nonisolated static var memoFile: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("list-custom-emoji-v1.json")
    }

    /// One small file, read once at the first row that needs it (so the first frame has it).
    private static func readMemos() -> [String: Memo] {
        guard let f = memoFile, let data = try? Data(contentsOf: f),
              let all = try? JSONDecoder().decode([String: Memo].self, from: data) else { return [:] }
        return all
    }

    private static func hash(_ cid: String, _ words: String) -> String {
        SHA256.hash(data: Data((cid + "|" + words).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The custom emoji the row last showed for exactly these words, kept from an earlier launch.
    private func remembered(uid: String, cid: String, words: String) -> [TextLink]? {
        guard let m = memos[uid + "|" + cid], m.h == Self.hash(cid, words) else { return nil }
        return m.links
    }

    /// Keeps the row's answer for these words (from the phone's copy, the extension's note or the
    /// read here) for the next launch. Cheap when nothing changed; the file is written off main.
    func remember(cid: String, words: String, links: [TextLink]) {
        guard !cid.isEmpty, words.contains(CustomEmojiText.alt),
              let uid = Auth.auth().currentUser?.uid else { return }
        let k = uid + "|" + cid
        let m = Memo(h: Self.hash(cid, words), links: links.filter { CustomEmojiText.isMarker($0.url) })
        guard memos[k] != m else { return }
        if memos[k] == nil, memos.count >= Self.memoCap { memos.removeAll() }
        memos[k] = m
        guard !memoSaveQueued else { return }
        memoSaveQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.memoSaveQueued = false
            let snapshot = self.memos
            Self.memoQueue.async {
                guard let f = Self.memoFile, let data = try? JSONEncoder().encode(snapshot) else { return }
                try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }

    private static func key(_ uid: String, _ cid: String, _ words: String) -> String {
        uid + "|" + cid + "|" + words
    }

    /// The custom emoji in `words` (positions in `words`), or nil when not known yet. A miss starts
    /// the one read for this chat; `repaint` runs on the main thread when it has finished (whatever
    /// the answer), so the row can ask again.
    func links(cid: String, words: String, repaint: @escaping () -> Void) -> [TextLink]? {
        guard !cid.isEmpty, words.contains(CustomEmojiText.alt),
              let uid = Auth.auth().currentUser?.uid else { return nil }
        let k = Self.key(uid, cid, words)
        if let hit = cache[k] { return hit }
        // Kept from an earlier launch: the first frame after a cold start already knows.
        if let kept = remembered(uid: uid, cid: cid, words: words) { return kept }
        if let t = failedAt[k], ProcessInfo.processInfo.systemUptime - t < Self.retryAfter { return nil }
        if waiting[cid] != nil { waiting[cid]?.append(repaint); return nil }
        waiting[cid] = [repaint]
        fetch(uid: uid, cid: cid, words: words)
        return nil
    }

    private func fetch(uid: String, cid: String, words: String) {
        let k = Self.key(uid, cid, words)
        // `createdAt >= my join` when this chat hides its history from me, as the open chat reads it.
        let q = HistoryCut.bound(FirestoreHub.db.collection("conversations").document(cid).collection("messages")
            .order(by: "createdAt", descending: true), cid: cid)
            .limit(to: 1)
        Task {
            var found: [TextLink]? = nil
            if let snap = try? await q.getDocuments() {
                let docs = snap.documents
                let built: Message? = await Task.detached(priority: .utility) {
                    docs.first.map { d in Message(id: d.documentID, data: d.data(), cid: cid, crypto: Crypto.shared) }
                }.value
                if let m = built {
                    // The forward mark is only on the list line, never in the message's words.
                    found = (!m.deleted && m.text == words)
                        ? m.textLinks.filter { CustomEmojiText.isMarker($0.url) } : []
                } else {
                    found = []   // no message at all: nothing to find for these words
                }
            }
            // Signed out or into another account meanwhile: the answer is not this account's.
            if Auth.auth().currentUser?.uid == uid {
                if let found {
                    if cache.count >= Self.cacheCap { cache.removeAll() }
                    cache[k] = found
                    failedAt[k] = nil
                    remember(cid: cid, words: words, links: found)
                } else {
                    failedAt[k] = ProcessInfo.processInfo.systemUptime
                }
            }
            let calls = waiting.removeValue(forKey: cid) ?? []
            for c in calls { c() }
        }
    }
}
