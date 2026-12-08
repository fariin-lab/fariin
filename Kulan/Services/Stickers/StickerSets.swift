import Foundation
import Observation
import FirebaseAuth
import FirebaseFunctions

// ⛔ STICKER SETS, owner 2026-12-01 ("when long press sticker show new feature add to set; when
// create, that sticker set becomes a tab"). vsticker SETS-SPEC sections 1 and 4.1.
//
// • A set is a private, named, ordered list of sticker REFERENCES (StickerRef). It never copies art.
//   One sticker may sit in many sets. "Saved" (the old Favorites, `StickerStore.favorites`) is NOT a
//   set here: it stays in `userStickers/{uid}/index.json` exactly as before, so old builds keep working.
// • The account's copy is `stickerSets/{uid}`, server only: read with `stickerSetsGet`, written with
//   `stickerSetsSet` (functions-groups). The doc carries a `rev`; a save sends the `rev` it last saw.
// • Every change is an op kept in `pending` until the server takes it. The phone's list is always
//   "server copy + pending ops replayed". On STALE (another phone saved first) the server's copy comes
//   back, the ops are replayed on it and sent again, so two phones never undo each other. Ops are
//   idempotent: adding a present sticker, removing an absent one or touching a deleted set does nothing.
// • NEVER LOSE A STICKER (owner 2026-10-27, "the only way to lose one is to delete it"): a made sticker
//   left in no list at all by a set change goes to Saved ("Kept in Saved"). Only the red Delete removes
//   a made sticker. `holds` lets StickerStore keep a made sticker's files while any set holds it.
// • Remote switch `stickerSets` (default off). Off: no menu item, no tabs, nothing sent; the sets on
//   this phone are kept untouched until it is back on.
// • This phone's copy: `Application Support/Stickers/sets.json`, per account, wiped with the sticker
//   folder on sign-out (StickerStore.wipe).

struct StickerSetItem: Codable, Hashable {
    /// The sticker's ref (StickerRef).
    var r: String
    /// Its emoji (<= 32 UTF-16 units), for drawing before anything else has loaded.
    var e: String
    /// Animated pack sticker.
    var a: Bool
    /// "image" | "video" | nil.
    var k: String?

    var dict: [String: Any] {
        var d: [String: Any] = ["r": r, "e": e, "a": a]
        if let k { d["k"] = k }
        return d
    }

    static func parse(_ any: Any?) -> StickerSetItem? {
        guard let d = any as? [String: Any], let r = d["r"] as? String, !r.isEmpty else { return nil }
        let k = d["k"] as? String
        return StickerSetItem(r: r, e: d["e"] as? String ?? "", a: d["a"] as? Bool == true,
                              k: (k == "image" || k == "video") ? k : nil)
    }
}

struct StickerSetModel: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    /// Newest first.
    var items: [StickerSetItem]
    /// nil = the first item.
    var cover: String?
    var createdAt: Double
    var updatedAt: Double

    /// The ref the strip and the sheet draw: the chosen cover, else the newest sticker.
    var coverRef: String? {
        if let cover, items.contains(where: { $0.r == cover }) { return cover }
        return items.first?.r
    }
    var isFull: Bool { items.count >= StickerSetLimits.items }
    func contains(_ ref: String) -> Bool { items.contains { $0.r == ref } }

    var dict: [String: Any] {
        var d: [String: Any] = ["id": id, "name": name, "items": items.map(\.dict), "shared": false,
                                "createdAt": createdAt, "updatedAt": updatedAt]
        if let cover { d["cover"] = cover } else { d["cover"] = NSNull() }
        return d
    }

    static func parse(_ any: Any?) -> StickerSetModel? {
        guard let d = any as? [String: Any], let id = d["id"] as? String, StickerSets.isSetId(id),
              let name = d["name"] as? String else { return nil }
        let items = ((d["items"] as? [Any]) ?? []).compactMap(StickerSetItem.parse)
        return StickerSetModel(id: id, name: name, items: items, cover: d["cover"] as? String,
                               createdAt: (d["createdAt"] as? NSNumber)?.doubleValue ?? 0,
                               updatedAt: (d["updatedAt"] as? NSNumber)?.doubleValue ?? 0)
    }
}

/// One change made on this phone, replayed on the server's copy until the server has it.
enum StickerSetOp: Codable, Hashable {
    case create(id: String, name: String, item: StickerSetItem?)
    case rename(id: String, name: String)
    case add(id: String, item: StickerSetItem)
    case remove(id: String, ref: String)
    case move(id: String, to: Int)
    case cover(id: String, ref: String?)
    case reorderItems(id: String, refs: [String])
    case delete(id: String)
    /// A made sticker got a new id (StickerLibrary.rename): `m:old` becomes `m:new` in every set.
    case rekey(old: String, new: String)
}

enum StickerSetLimits {
    static let sets = 30
    static let items = 120
    static let nameGraphemes = 32
    static let nameScalars = 128
    /// Saved (the old Favorites): new saves stop here; a longer list is never trimmed (SETS-SPEC S5).
    static let saved = 200
}

@MainActor
@Observable
final class StickerSets {
    static let shared = StickerSets()
    private init() {}

    /// The panel redraws its set tabs and shelves on this (also posted as `StickerStore.packsChanged`).
    static let changed = Notification.Name("StickerSets.changed")

    enum LoadState { case idle, loading, loaded, failed }

    /// The person's sets, in tab order: the server's copy with this phone's unsent changes on top.
    private(set) var sets: [StickerSetModel] = []
    /// The first fetch of this launch (the sheet waits for it before New Sticker Set).
    private(set) var loadState: LoadState = .idle

    /// A set just made on this phone: the panel plays its tab's entrance once, then clears it.
    @ObservationIgnored var freshSetId: String?

    @ObservationIgnored private var uid: String?
    @ObservationIgnored private var base: [StickerSetModel] = []
    @ObservationIgnored private var tomb: [String: Double] = [:]
    @ObservationIgnored private var rev = 0
    @ObservationIgnored private var pending: [StickerSetOp] = []
    /// The full sticker for refs added on this phone (kind, sha, mini...), so a tile draws it exactly.
    @ObservationIgnored private var known: [String: Sticker] = [:]
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var lastFetchAt: Date?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var backoff: Double = 5
    /// The server said the switch is off: nothing is sent again until the next launch or fetch.
    @ObservationIgnored private var serverOff = false

    var featureOn: Bool { AppFeatures.stickerSets }

    private var fns: Functions { Functions.functions(region: "me-central1") }

    // MARK: Start, stop

    /// Signed in (StickerStore's auth listener): this account's copy from the file, then the server's.
    func start(uid: String) {
        if self.uid != uid { loadFile(uid: uid) }
        fetchNow()
        SharedStickerSets.shared.refresh(force: true)
    }

    /// The sets file for the account signed in now, if `start` has not run yet (a Remove from Saved
    /// right at launch must still see which made stickers a set holds).
    private func ensureLoaded() {
        guard uid == nil, let now = Auth.auth().currentUser?.uid else { return }
        loadFile(uid: now)
    }

    /// Sign-out (StickerStore.wipe, which also removes the file with the sticker folder).
    func wipe() {
        SharedStickerSets.shared.wipe()
        pushTask?.cancel(); pushTask = nil
        uid = nil
        base = []; tomb = [:]; rev = 0; pending = []; known = [:]
        sets = []
        loadState = .idle
        lastFetchAt = nil
        freshSetId = nil
        serverOff = false
        backoff = 5
    }

    /// The panel opened: pick up changes from another phone, at most once a minute.
    func refreshIfStale() {
        guard featureOn else { return }
        if let at = lastFetchAt, Date().timeIntervalSince(at) < 60 {
            if !pending.isEmpty { schedulePush(after: 0.5) }
            return
        }
        fetchNow()
    }

    // MARK: Reading

    func set(_ id: String) -> StickerSetModel? { sets.first { $0.id == id } }

    /// Some set holds this ref. Read whatever the switch says: a made sticker's files stay while any
    /// set on this phone holds it.
    func holds(_ ref: String) -> Bool {
        ensureLoaded()
        return sets.contains { $0.contains(ref) }
    }

    func holdsMine(_ stickerId: String) -> Bool { holds("m:" + stickerId) }

    /// A made sticker a set holds, as this phone knows it (nil when no set holds it).
    func mineSticker(_ stickerId: String) -> Sticker? {
        ensureLoaded()
        let ref = "m:" + stickerId
        for st in sets {
            if let item = st.items.first(where: { $0.r == ref }) { return sticker(for: item) }
        }
        return nil
    }

    /// Every made sticker id a set holds, set order then item order.
    func mineIds() -> [String] {
        ensureLoaded()
        var seen = Set<String>()
        var out: [String] = []
        for st in sets {
            for item in st.items {
                if let id = StickerRef.mineId(item.r), seen.insert(id).inserted { out.append(id) }
            }
        }
        return out
    }

    /// The sticker to draw / send for one item; nil for a kind this build does not know.
    func sticker(for item: StickerSetItem) -> Sticker? {
        StickerRef.sticker(for: item, known: known[item.r])
    }

    /// A set's stickers this build can draw, in order.
    func stickers(in set: StickerSetModel) -> [Sticker] {
        set.items.compactMap { sticker(for: $0) }
    }

    /// The cover sticker's still, or nil for an empty set.
    func coverSticker(_ set: StickerSetModel) -> Sticker? {
        guard let r = set.coverRef, let item = set.items.first(where: { $0.r == r }) else { return nil }
        return sticker(for: item)
    }

    /// Two names are the same set name when they match ignoring case and spaces.
    func nameTaken(_ name: String, except id: String? = nil) -> Bool {
        let key = Self.nameKey(name)
        return sets.contains { $0.id != id && Self.nameKey($0.name) == key }
    }

    var atSetLimit: Bool { sets.count >= StickerSetLimits.sets }

    // MARK: Changes (each one saved here at once, sent 1.5 s later)

    enum AddResult { case added, already, full, invalid, noSet }

    /// A new set, the sticker in it when one is given. nil when the name is empty or 30 sets exist.
    @discardableResult
    func create(name raw: String, adding s: Sticker? = nil) -> StickerSetModel? {
        let name = Self.cleanName(raw)
        guard !name.isEmpty, !atSetLimit else { return nil }
        let id = Self.newSetId()
        var item: StickerSetItem?
        if let s, let it = StickerRef.item(for: s) {
            item = it
            remember(s, ref: it.r)
        }
        apply(.create(id: id, name: name, item: item))
        freshSetId = id
        return set(id)
    }

    func rename(_ id: String, to raw: String) {
        let name = Self.cleanName(raw)
        guard !name.isEmpty, set(id) != nil else { return }
        apply(.rename(id: id, name: name))
        SharedStickerSets.shared.resyncSoon(id)
    }

    @discardableResult
    func add(_ s: Sticker, to id: String) -> AddResult {
        guard let it = StickerRef.item(for: s) else { return .invalid }
        guard let st = set(id) else { return .noSet }
        if st.contains(it.r) { return .already }
        if st.isFull { return .full }
        remember(s, ref: it.r)
        apply(.add(id: id, item: it))
        SharedStickerSets.shared.resyncSoon(id)
        return .added
    }

    /// Out of one set. True when a made sticker left in no list went to Saved ("Kept in Saved").
    @discardableResult
    func remove(_ ref: String, from id: String) -> Bool {
        guard set(id)?.contains(ref) == true else { return false }
        let before = sets
        apply(.remove(id: id, ref: ref))
        SharedStickerSets.shared.resyncSoon(id)
        return keepOrphans(before: before) > 0
    }

    /// The set goes; made stickers only it held go to Saved. Returns how many went there.
    @discardableResult
    func delete(_ id: String) -> Int {
        guard set(id) != nil else { return 0 }
        let before = sets
        apply(.delete(id: id))
        return keepOrphans(before: before)
    }

    /// Made stickers only this set holds (Delete Set's wording).
    func orphansIfDeleted(_ id: String) -> Int {
        guard let st = set(id) else { return 0 }
        let store = StickerStore.shared
        return st.items.filter { item in
            guard let mid = StickerRef.mineId(item.r) else { return false }
            return !store.favorites.contains { $0.source == .mine && $0.stickerId == mid }
                && !sets.contains { $0.id != id && $0.contains(item.r) }
        }.count
    }

    func move(_ id: String, to index: Int) {
        guard let from = sets.firstIndex(where: { $0.id == id }), from != index else { return }
        apply(.move(id: id, to: index))
    }

    func setCover(_ id: String, ref: String?) {
        guard let st = set(id), st.cover != ref else { return }
        apply(.cover(id: id, ref: ref))
        SharedStickerSets.shared.resyncSoon(id)
    }

    func reorderItems(_ id: String, refs: [String]) {
        guard let st = set(id), st.items.map(\.r) != refs else { return }
        apply(.reorderItems(id: id, refs: refs))
        SharedStickerSets.shared.resyncSoon(id)
    }

    /// The red Delete of a made sticker: out of every set, nothing kept (it is going for good).
    func removeEverywhere(_ ref: String) {
        for st in sets where st.contains(ref) {
            apply(.remove(id: st.id, ref: ref))
            SharedStickerSets.shared.resyncSoon(st.id)
        }
        known[ref] = nil
    }

    /// StickerLibrary renamed a made sticker: every set follows (SEAM V1). Files already moved.
    func rekeyMine(from old: String, to new: String) {
        ensureLoaded()
        let o = "m:" + old, n = "m:" + new
        guard old != new, StickerRef.mineId(n) != nil, sets.contains(where: { $0.contains(o) }) else { return }
        if let s = known.removeValue(forKey: o) {
            if let f = StickerStore.shared.favorites.first(where: { $0.source == .mine && $0.stickerId == new }) {
                known[n] = f
            } else {
                var m = Sticker(source: .mine, packId: s.packId, stickerId: new, emoji: s.emoji, animated: s.animated)
                m.kind = s.kind; m.durMs = s.durMs; m.bytes = s.bytes; m.sha = s.sha; m.mini = s.mini
                m.emojis = s.emojis; m.keywords = s.keywords; m.origin = s.origin; m.sourceSid = s.sourceSid
                m.createdAt = s.createdAt
                known[n] = m
            }
        }
        apply(.rekey(old: o, new: n))
    }

    private func remember(_ s: Sticker, ref: String) {
        known[ref] = s
    }

    /// One op: into `pending`, the list redrawn, the file written, a send scheduled.
    private func apply(_ op: StickerSetOp) {
        pending.append(op)
        recompute()
        writeFile()
        announce()
        schedulePush(after: 1.5)
    }

    private func recompute() {
        sets = Self.replay(pending, on: base, tomb: tomb, now: Self.nowMs())
    }

    private func announce() {
        NotificationCenter.default.post(name: Self.changed, object: nil)
        NotificationCenter.default.post(name: StickerStore.packsChanged, object: nil)
    }

    /// Made stickers that were in `before` and are now in no set and not in Saved go to Saved, when
    /// their files are on this phone. Returns how many.
    @discardableResult
    private func keepOrphans(before: [StickerSetModel]) -> Int {
        let store = StickerStore.shared
        let now = Set(sets.flatMap { $0.items.map(\.r) })
        var kept = 0
        var seen: Set<String> = []
        for st in before {
            for item in st.items where !now.contains(item.r) && !seen.contains(item.r) {
                seen.insert(item.r)
                guard let mid = StickerRef.mineId(item.r), StickerStore.hasMineFile(mid),
                      !store.favorites.contains(where: { $0.source == .mine && $0.stickerId == mid }),
                      let s = sticker(for: item) else { continue }
                store.keepInSaved(s)
                kept += 1
            }
        }
        return kept
    }

    // MARK: Pure rules (also run by the tests)

    static func nowMs() -> Double { (Date().timeIntervalSince1970 * 1000).rounded() }

    /// nonisolated: `StickerSetModel.parse` (a plain struct, off the main actor) calls it.
    nonisolated static func isSetId(_ id: String) -> Bool {
        id.count == 13 && id.hasPrefix("s") && id.dropFirst().allSatisfy { $0.isASCII && ($0.isNumber || ($0 >= "a" && $0 <= "f")) }
    }

    static func newSetId() -> String {
        var bytes = [UInt8](repeating: 0, count: 6)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return "s" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Trimmed, inner spaces collapsed, control and direction characters taken out, then cut to
    /// 32 characters and 128 code points (the server's own rule).
    static func cleanName(_ raw: String) -> String {
        let bidi: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                                 0x2066, 0x2067, 0x2068, 0x2069,
                                 0xFEFF]   // the server counts it as a space; a name of only it is empty
        var scalars = String.UnicodeScalarView()
        for u in raw.unicodeScalars {
            if bidi.contains(u.value) { continue }
            if u.properties.generalCategory == .control {
                if u == "\n" || u == "\t" || u == "\r" { scalars.append(" ") }
                continue
            }
            scalars.append(u)
        }
        let collapsed = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var out = ""
        for ch in collapsed {
            guard out.count < nameGraphemesMax else { break }
            if out.unicodeScalars.count + ch.unicodeScalars.count > StickerSetLimits.nameScalars { break }
            out.append(ch)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
    private static var nameGraphemesMax: Int { StickerSetLimits.nameGraphemes }

    static func nameKey(_ name: String) -> String {
        cleanName(name).lowercased().filter { !$0.isWhitespace }
    }

    /// `ops` replayed in order on the server's list. Anything that no longer applies is skipped.
    static func replay(_ ops: [StickerSetOp], on start: [StickerSetModel], tomb: [String: Double],
                       now: Double) -> [StickerSetModel] {
        var list = start
        var dead = Set(tomb.keys)
        func index(_ id: String) -> Int? { dead.contains(id) ? nil : list.firstIndex { $0.id == id } }
        for op in ops {
            switch op {
            case .create(let id, let name, let item):
                guard isSetId(id), !dead.contains(id), !list.contains(where: { $0.id == id }),
                      list.count < StickerSetLimits.sets else { continue }
                let n = cleanName(name)
                guard !n.isEmpty else { continue }
                list.append(StickerSetModel(id: id, name: n, items: item.map { [$0] } ?? [], cover: nil,
                                            createdAt: now, updatedAt: now))
            case .rename(let id, let name):
                let n = cleanName(name)
                guard let i = index(id), !n.isEmpty, list[i].name != n else { continue }
                list[i].name = n
                list[i].updatedAt = now
            case .add(let id, let item):
                guard let i = index(id), !list[i].contains(item.r), !list[i].isFull else { continue }
                list[i].items.insert(item, at: 0)
                list[i].updatedAt = now
            case .remove(let id, let ref):
                guard let i = index(id), list[i].contains(ref) else { continue }
                list[i].items.removeAll { $0.r == ref }
                if list[i].cover == ref { list[i].cover = nil }
                list[i].updatedAt = now
            case .move(let id, let to):
                guard let i = index(id) else { continue }
                let st = list.remove(at: i)
                list.insert(st, at: min(max(0, to), list.count))
            case .cover(let id, let ref):
                guard let i = index(id) else { continue }
                let next = ref.flatMap { r in list[i].contains(r) ? r : nil }
                guard list[i].cover != next else { continue }
                list[i].cover = next
                list[i].updatedAt = now
            case .reorderItems(let id, let refs):
                guard let i = index(id) else { continue }
                // Only the refs still there, in the new order; anything added meanwhile stays in front.
                let byRef = Dictionary(list[i].items.map { ($0.r, $0) }, uniquingKeysWith: { a, _ in a })
                var seen: Set<String> = []
                let ordered = refs.compactMap { r -> StickerSetItem? in
                    guard !seen.contains(r), let it = byRef[r] else { return nil }
                    seen.insert(r)
                    return it
                }
                let rest = list[i].items.filter { !seen.contains($0.r) }
                let next = rest + ordered
                guard next != list[i].items else { continue }
                list[i].items = next
                list[i].updatedAt = now
            case .delete(let id):
                list.removeAll { $0.id == id }
                dead.insert(id)
            case .rekey(let old, let new):
                for i in list.indices where list[i].contains(old) {
                    if list[i].contains(new) {
                        list[i].items.removeAll { $0.r == old }
                    } else if let at = list[i].items.firstIndex(where: { $0.r == old }) {
                        list[i].items[at].r = new
                    }
                    if list[i].cover == old { list[i].cover = new }
                    list[i].updatedAt = now
                }
            }
        }
        return list
    }

    // MARK: Server

    private func fetchNow() {
        guard let me = uid, featureOn, !fetching else { return }
        fetching = true
        if loadState != .loaded { loadState = .loading }
        let revAtStart = rev
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let r = try await self.fns.httpsCallable("stickerSetsGet").call([String: Any]())
                self.fetching = false
                guard self.uid == me, let d = r.data as? [String: Any] else { return }
                self.serverOff = false
                // A save answered while this read was on its way already gave a newer copy, and its
                // ops left `pending`: an older read on top would hide them until the next fetch and
                // could put made stickers into Saved as if they had left every set.
                let got = (d["rev"] as? NSNumber)?.intValue ?? 0
                if self.rev == revAtStart || got >= self.rev { self.adoptServer(d) }
                self.lastFetchAt = Date()
                self.loadState = .loaded
                if !self.pending.isEmpty { self.schedulePush(after: 0.3) }
                self.restoreMissingFiles(uid: me)
                self.checkBackups(uid: me)
            } catch {
                self.fetching = false
                guard self.uid == me else { return }
                if self.loadState != .loaded { self.loadState = .failed }
            }
        }
    }

    /// The server's copy is the new base; this phone's unsent ops go on top of it.
    private func adoptServer(_ d: [String: Any], sentCount: Int = 0) {
        let before = sets
        base = ((d["sets"] as? [Any]) ?? []).compactMap(StickerSetModel.parse)
        var t: [String: Double] = [:]
        for (k, v) in (d["tomb"] as? [String: Any]) ?? [:] {
            if let n = (v as? NSNumber)?.doubleValue { t[k] = n }
        }
        tomb = t
        if let r = (d["rev"] as? NSNumber)?.intValue { rev = r }
        if sentCount > 0 { pending.removeFirst(min(sentCount, pending.count)) }
        recompute()
        keepOrphans(before: before)
        pruneKnown()
        writeFile()
        if before != sets { announce() }
    }

    private func schedulePush(after delay: Double) {
        guard featureOn, !serverOff else { return }
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            await self.push()
        }
    }

    private func push() async {
        guard let me = uid, featureOn, !serverOff, !pending.isEmpty else { return }
        guard !sending else { schedulePush(after: 1.0); return }
        sending = true
        defer { sending = false }
        let sentCount = pending.count
        let payload: [String: Any] = ["sets": sets.map(\.dict), "baseRev": rev]
        do {
            let r = try await fns.httpsCallable("stickerSetsSet").call(payload)
            guard uid == me else { return }
            backoff = 5
            adoptServer((r.data as? [String: Any]) ?? [:], sentCount: sentCount)
            lastFetchAt = Date()
            // Saved: a shared set's link can now copy the new state (2026-12-08).
            if pending.isEmpty { SharedStickerSets.shared.setsSaved() }
            if loadState != .loaded { loadState = .loaded }
            if !pending.isEmpty { schedulePush(after: 1.5) }
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            guard uid == me else { return }
            let details = e.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            switch FunctionsErrorCode(rawValue: e.code) {
            case .failedPrecondition? where (details?["code"] as? String) == "STALE":
                // Another phone saved first: its copy, this phone's ops on top, sent again. No message.
                adoptServer(details ?? [:])
                schedulePush(after: 1.2)
            case .resourceExhausted?:
                // One save a second (try again soon) or the day's 600 (do not knock every 2 s all day).
                retryLater()
            case .invalidArgument?:
                // Should never happen (the phone keeps the same limits). Drop the newest op of those
                // SENT, the likeliest culprit; changes made while this save was on its way were not
                // in it and stay. Try again. No message.
                Telemetry.event(.warning, component: "stickersets", code: "invalid",
                                detail: ["count": String(pending.count)])
                let culprit = min(sentCount, pending.count) - 1
                if culprit >= 0 { pending.remove(at: culprit) }
                recompute()
                writeFile()
                announce()
                if !pending.isEmpty { schedulePush(after: 1.5) }
            case .permissionDenied?, .unauthenticated?:
                // Switch off on the server (FEATURE_OFF) or signed out: keep every change, send later.
                serverOff = true
            default:
                retryLater()
            }
        } catch {
            retryLater()
        }
    }

    /// Offline or server trouble: try again, waiting longer each time (5 s up to 5 min).
    private func retryLater() {
        let wait = backoff
        backoff = min(backoff * 2, 300)
        schedulePush(after: wait)
    }

    // MARK: Made stickers' files (SETS-SPEC 1.5, 5.1)

    /// A new phone: the PNGs of made stickers that are only in sets (Saved's come back with
    /// StickerStore's own restore).
    private func restoreMissingFiles(uid: String) {
        let ids = Set(sets.flatMap { $0.items.compactMap { StickerRef.mineId($0.r) } })
            .filter { !StickerStore.hasMineFile($0) }
        guard !ids.isEmpty else { return }
        Task { @MainActor in
            let got = await StickerBackup.fetchMine(ids: Array(ids), uid: uid)
            guard self.uid == uid, !got.isEmpty else { return }
            try? FileManager.default.createDirectory(at: StickerStore.mineDir, withIntermediateDirectories: true)
            for (id, png) in got where StickerStore.isSafeId(id) && !StickerStore.hasMineFile(id) {
                try? png.write(to: StickerStore.pngFile(id), options: .atomic)
            }
            NotificationCenter.default.post(name: StickerStore.packsChanged, object: nil)
        }
    }

    /// An old build's "Remove from Favorites" deletes a made sticker's account copy even while a set
    /// on a new build holds it. Once a day: a set's made image sticker whose PNG is here and whose
    /// account copy is gone is uploaded again (SETS-SPEC 5.1).
    private func checkBackups(uid: String) {
        let key = "stickerSets.backupCheck.v1.\(uid)"
        let last = UserDefaults.standard.double(forKey: key)
        let now = Date().timeIntervalSince1970
        guard now - last > 24 * 3600 else { return }
        UserDefaults.standard.set(now, forKey: key)
        let ids = Set(sets.flatMap { $0.items.compactMap { StickerRef.mineId($0.r) } })
            .filter { FileManager.default.fileExists(atPath: StickerStore.pngFile($0).path) }
        for id in ids { StickerBackup.ensureMine(id: id, uid: uid) }
    }

    // MARK: This phone's copy

    private struct FileBody: Codable {
        var uid: String
        var rev: Int
        var base: [StickerSetModel]
        var tomb: [String: Double]
        var pending: [StickerSetOp]
        var known: [String: Sticker]
    }

    private static var fileURL: URL { StickerStore.rootDir.appendingPathComponent("sets.json") }
    private static let saveQueue = DispatchQueue(label: "StickerSets.save", qos: .utility)

    private func loadFile(uid: String) {
        pushTask?.cancel(); pushTask = nil
        self.uid = uid
        base = []; tomb = [:]; rev = 0; pending = []; known = [:]
        loadState = .idle
        lastFetchAt = nil
        serverOff = false
        // Missing or unreadable: no sets on this phone; Saved is untouched either way.
        if let data = try? Data(contentsOf: Self.fileURL),
           let body = try? JSONDecoder().decode(FileBody.self, from: data), body.uid == uid {
            base = body.base; tomb = body.tomb; rev = body.rev; pending = body.pending; known = body.known
        }
        recompute()
        announce()
    }

    private func pruneKnown() {
        let refs = Set(sets.flatMap { $0.items.map(\.r) })
        known = known.filter { refs.contains($0.key) }
    }

    private func writeFile() {
        guard let uid else { return }
        let body = FileBody(uid: uid, rev: rev, base: base, tomb: tomb, pending: pending, known: known)
        let dir = StickerStore.rootDir, url = Self.fileURL
        Self.saveQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try JSONEncoder().encode(body).write(to: url, options: .atomic)
            } catch {
                // Best effort: the list in memory is still right for this run.
            }
        }
    }
}
