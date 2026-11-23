import SwiftUI
import PhotosUI
import FirebaseFirestore

// Polls. The poll content (question + options) travels E2EE inside the message text as a "fariin-poll:"
// marker (see Message.poll). Votes are stored per-voter under messages/{mid}/votes/{uid} as option
// indices only — the server can't read what the options mean, and each voter owns their own vote doc.

enum PollService {
    private static var db: Firestore { FirestoreHub.db }
    private static var me: String { AuthService.shared.uid ?? "" }

    private static func votesRef(_ cid: String, _ messageId: String) -> CollectionReference {
        db.collection("conversations").document(cid)
            .collection("messages").document(messageId).collection("votes")
    }

    static func setVote(cid: String, messageId: String, options: [Int]) {
        // `document("")` is a Firestore crash, and `me` is empty once signed out.
        guard !me.isEmpty, !messageId.isEmpty else { return }
        let ref = votesRef(cid, messageId).document(me)
        Task {
            if options.isEmpty { try? await ref.delete() }
            else { try? await ref.setData(["options": options, "at": FieldValue.serverTimestamp()]) }
        }
    }

    /// Stop Poll (2026-10-19): the creator closes it for good. The rules refuse new votes after.
    static func stop(cid: String, messageId: String) async throws {
        try await db.collection("conversations").document(cid)
            .collection("messages").document(messageId).updateData(["pollClosed": true])
    }

    /// The placeholder voters a channel poll is drawn with (`listenChannel`): never a real uid, so
    /// no screen can name them.
    static let anonPrefix = "~voter:"
    /// The most votes a channel poll's option (and its voter total) is drawn with (H-42): one
    /// placeholder is built per vote, so the post's own numbers are capped here.
    static let maxShownVotes = 20_000

    /// Live map of uid → chosen option indices. Shared per poll (PollVotesHub); call on the main thread.
    /// `channel`: the caller's own answer (the row knows); nil asks the chat list and known channels.
    /// `anon`: a "hide who voted" poll (the text's hideVoters). With `serverPollAnon` on, the
    /// reader follows the MESSAGE's own `pollAnon` field (H-24): marked, it is read the channel way,
    /// the server's numbers plus my own vote; not marked (an older hide-who-voted poll, which the
    /// server never counted), every vote as before, so its local tally stays.
    static func listen(cid: String, messageId: String, channel: Bool? = nil, anon: Bool = false,
                       _ cb: @escaping ([String: [Int]]) -> Void) -> ListenerRegistration {
        if channel ?? Conversation.Right.isChannel(cid) { return listenChannel(cid: cid, messageId: messageId, cb) }
        if anon, ConfigClient.bool(ConfigClient.K.serverPollAnon), !DemoMode.isDemoConversation(cid), !messageId.isEmpty {
            let key = "\(cid)|\(messageId)"
            if let known = pollAnonKnown[key] {
                return known ? listenChannel(cid: cid, messageId: messageId, cb)
                    : listenVotes(cid: cid, messageId: messageId, cb)
            }
            let deferred = PollDeferredRegistration()
            let msgRef = db.collection("conversations").document(cid).collection("messages").document(messageId)
            Task { @MainActor in
                var snap = try? await msgRef.getDocument(source: .cache)
                if snap?.exists != true { snap = try? await msgRef.getDocument() }
                let marked = (snap?.data()?["pollAnon"] as? Bool) == true
                if snap?.exists == true { pollAnonKnown[key] = marked }
                guard !deferred.isRemoved else { return }
                deferred.attach(marked ? listenChannel(cid: cid, messageId: messageId, cb)
                                : listenVotes(cid: cid, messageId: messageId, cb))
            }
            return deferred
        }
        return listenVotes(cid: cid, messageId: messageId, cb)
    }

    /// H-24: whether each poll message carries `pollAnon` (written once, at send). Main thread only.
    private static var pollAnonKnown: [String: Bool] = [:]

    /// Every vote of the poll (a group poll whose voters are shown, or one the server does not count).
    private static func listenVotes(cid: String, messageId: String,
                                    _ cb: @escaping ([String: [Int]]) -> Void) -> ListenerRegistration {
        // A demo chat's poll: its votes are local (DemoMode), nothing to listen to.
        if DemoMode.isDemoConversation(cid) {
            cb(DemoMode.pollVotes(messageId))
            return PollCompositeRegistration([])
        }
        return PollVotesHub.shared.subscribe(key: "\(cid)|\(messageId)", cb) {
            votesRef(cid, messageId).addSnapshotListener { snap, _ in
                // A listener error is not "0 votes": the last tally stays, and the poll listens
                // again when the session recovers (audit L14).
                guard let snap else { PollVotesHub.shared.noteDead(key: "\(cid)|\(messageId)"); return }
                var out: [String: [Int]] = [:]
                for d in snap.documents {
                    if let opts = d.data()["options"] as? [Int], !opts.isEmpty { out[d.documentID] = opts }
                    else if let opts = d.data()["options"] as? [NSNumber], !opts.isEmpty { out[d.documentID] = opts.map { $0.intValue } }
                }
                PollVotesHub.shared.deliver(key: "\(cid)|\(messageId)", out)
            }
        }
    }

    /// ⛔ A CHANNEL'S POLL (owner 2026-10-29 audit, S4): followers never read each other's votes. The
    /// rules let me read only my own vote; the server keeps `pollCounts` {option index: voters} and
    /// `pollVoters` on the post. The screens count from a uid map, so the same map is built here:
    /// my own vote under my uid, and the rest as placeholder voters (`anonPrefix`) carrying exactly
    /// the server's numbers. My vote is taken out of the server's numbers first, so it is never
    /// counted twice; until the server has counted a new vote the total can be one short for a moment.
    private static func listenChannel(cid: String, messageId: String,
                                      _ cb: @escaping ([String: [Int]]) -> Void) -> ListenerRegistration {
        // Its own key: a group-path listener made by mistake on a cold open is never reused here.
        let key = "\(cid)|\(messageId)|ch"
        return PollVotesHub.shared.subscribe(key: key, cb) {
            let msgRef = db.collection("conversations").document(cid).collection("messages").document(messageId)
            var counts: [Int: Int] = [:], voters = 0, mine: [Int] = []
            var tallyAt: Double = 0, mineAt: Double = 0   // ms: when the server counted / when I voted
            // My vote BEFORE the latest change, and when it was cast (owner 2026-11-14: a quick
            // change from Haa to oky read "2 votes, 50% / 50%" for up to a minute). The server's
            // count can still hold the OLD vote; that one must come off, not only the new one.
            var prevMine: [Int] = [], prevAt: Double = 0
            let emit = {
                var c = counts, v = voters
                // My vote comes off the server's numbers only once they include it (the count was
                // taken after I voted); before that it is simply added (review fix 2026-10-29).
                if !mine.isEmpty, mineAt > 0, tallyAt >= mineAt {
                    for i in mine { c[i] = max(0, (c[i] ?? 0) - 1) }
                    v = max(0, v - 1)
                } else if !prevMine.isEmpty, prevAt > 0, tallyAt >= prevAt {
                    // The count is older than my new vote but holds my old one: take the old off.
                    for i in prevMine { c[i] = max(0, (c[i] ?? 0) - 1) }
                    v = max(0, v - 1)
                }
                // ⛔ ROUND ROBIN (2026-10-29 review fix): each option's votes go to the NEXT
                // placeholders in turn, wrapping at n. An option never lands twice on one placeholder
                // (its count is at most n), and a single-choice poll gives each placeholder exactly
                // one option, so every option's count and the number of voters are the server's.
                // (The first cut gave placeholder k every option with count > k: three votes on
                // three options read as one voter holding all three, "1 vote, 100% each".)
                var out: [String: [Int]] = [:]
                let n = max(v, c.values.max() ?? 0)
                if n > 0 {
                    var slot = 0
                    for i in c.keys.sorted() {
                        for _ in 0..<(c[i] ?? 0) {
                            out[anonPrefix + String(slot % n), default: []].append(i)
                            slot += 1
                        }
                    }
                    for k in out.keys { out[k]?.sort() }
                }
                if !mine.isEmpty, !me.isEmpty { out[me] = mine }
                PollVotesHub.shared.deliver(key: key, out)
            }
            let postReg = msgRef.addSnapshotListener { snap, _ in
                // An error keeps the last tally (audit L14); the post's own numbers come back on recovery.
                guard let snap else { PollVotesHub.shared.noteDead(key: key); return }
                let d = snap.data() ?? [:]
                var next: [Int: Int] = [:]
                // H-42: one placeholder voter is built per vote below, so fake counts froze the app.
                // Real option indices only, and at most `maxShownVotes` a option / in all.
                for (k, val) in (d["pollCounts"] as? [String: Any]) ?? [:] {
                    if let i = Int(k), i >= 0, i < 20,
                       let n = SafeNum.count(val, cap: PollService.maxShownVotes), n > 0 { next[i] = n }
                }
                counts = next
                voters = SafeNum.count(d["pollVoters"], cap: PollService.maxShownVotes) ?? 0
                tallyAt = (d["pollTallyAt"] as? NSNumber)?.doubleValue ?? 0
                emit()
            }
            guard !me.isEmpty else { return postReg }
            let mineReg = votesRef(cid, messageId).document(me).addSnapshotListener { snap, _ in
                // An error is not "I have not voted": my last vote stays (audit L14).
                guard let snap else { PollVotesHub.shared.noteDead(key: key); return }
                let raw = snap.data()?["options"]
                let next = (raw as? [Int]) ?? ((raw as? [NSNumber])?.map(\.intValue) ?? [])
                // A real change of my vote: remember the one it replaces (see prevMine). A pending
                // echo of the same vote changes nothing here.
                if next != mine, !mine.isEmpty { prevMine = mine; prevAt = mineAt > 0 ? mineAt : Date().timeIntervalSince1970 * 1000 }
                mine = next
                // A pending server timestamp reads as nil: not counted yet, so nothing is taken off.
                mineAt = ((snap.data()?["at"] as? Timestamp)?.dateValue().timeIntervalSince1970 ?? 0) * 1000
                emit()
            }
            return PollCompositeRegistration([postReg, mineReg])
        }
    }
}

/// Two listeners handed out as one (a channel poll's post and my own vote).
private final class PollCompositeRegistration: NSObject, ListenerRegistration {
    private let regs: [ListenerRegistration]
    init(_ regs: [ListenerRegistration]) { self.regs = regs }
    func remove() { regs.forEach { $0.remove() } }
}

/// H-24: handed back at once while the poll message's `pollAnon` is read; the real listener is
/// attached when it is known. Removed before then, the real one is let go as it arrives.
private final class PollDeferredRegistration: NSObject, ListenerRegistration {
    private let lock = NSLock()
    private var inner: ListenerRegistration?
    private var removed = false
    var isRemoved: Bool { lock.lock(); defer { lock.unlock() }; return removed }
    func attach(_ r: ListenerRegistration) {
        lock.lock()
        if removed { lock.unlock(); r.remove(); return }
        inner = r
        lock.unlock()
    }
    func remove() {
        lock.lock(); removed = true; let r = inner; inner = nil; lock.unlock()
        r?.remove()
    }
}

/// One votes listener per poll, shared by every view showing it, and kept for a minute after the
/// last one goes (audit 2026-10-20: a poll scrolled out and back in started a new listener each
/// time, and a big poll was read again from the server). Main thread only.
private final class PollVotesHub {
    static let shared = PollVotesHub()
    private init() {
        // 2026-10-20 (owner): the Firestore client froze and `FirestoreHub` swapped in a fresh one.
        // Every votes listener belongs to the stuck client: it is let go off the main thread, and each
        // poll still on screen listens again on the new client. The views keep their handles.
        NotificationCenter.default.addObserver(forName: FirestoreHub.swapped, object: nil, queue: .main) { [weak self] _ in
            self?.reattachAfterSwap()
        }
        // A votes listener that died on an error (a refused or expired session) listens again once
        // the server lets this phone back in (audit L14). A healthy one is left alone.
        NotificationCenter.default.addObserver(forName: SessionRecovery.recovered, object: nil, queue: .main) { [weak self] _ in
            self?.reattachDead()
        }
    }
    private struct Entry {
        var reg: ListenerRegistration?
        /// How the listener was attached, kept for a Firestore client swap (2026-10-20, owner).
        var start: (() -> ListenerRegistration)?
        var votes: [String: [Int]]?
        /// Its listener stopped on an error; re-attached on `SessionRecovery.recovered`.
        var dead = false
        var subs: [UUID: ([String: [Int]]) -> Void] = [:]
        var idleSince = 0   // bumped on each release, so an older teardown timer does nothing
    }
    private var entries: [String: Entry] = [:]

    func subscribe(key: String, _ cb: @escaping ([String: [Int]]) -> Void,
                   start: @escaping () -> ListenerRegistration) -> ListenerRegistration {
        let id = UUID()
        var e = entries[key] ?? Entry()
        e.subs[id] = cb
        e.idleSince += 1
        e.start = start
        if e.reg == nil { e.reg = start() }
        entries[key] = e
        if let v = e.votes { cb(v) }   // the last answer at once, no wait for the server
        return PollVotesHandle { [weak self] in self?.release(key: key, id: id) }
    }

    private func reattachAfterSwap() {
        FirestoreHub.drop(entries.values.map(\.reg))
        for (key, var e) in entries {
            guard !e.subs.isEmpty, let start = e.start else { entries[key] = nil; continue }
            e.reg = start()
            e.dead = false
            entries[key] = e
        }
    }

    /// A listener of this poll stopped on an error. Its last tally is kept for the views.
    func noteDead(key: String) {
        guard var e = entries[key] else { return }
        e.dead = true
        entries[key] = e
    }

    private func reattachDead() {
        for (key, var e) in entries where e.dead {
            e.reg?.remove()
            e.reg = nil
            e.dead = false
            // Nobody showing it: let it go, the next view listens afresh.
            guard !e.subs.isEmpty, let start = e.start else { entries[key] = nil; continue }
            e.reg = start()
            entries[key] = e
        }
    }

    func deliver(key: String, _ votes: [String: [Int]]) {
        guard var e = entries[key] else { return }
        e.votes = votes
        entries[key] = e
        for cb in e.subs.values { cb(votes) }
    }

    private func release(key: String, id: UUID) {
        guard var e = entries[key] else { return }
        e.subs[id] = nil
        guard e.subs.isEmpty else { entries[key] = e; return }
        e.idleSince += 1
        let mark = e.idleSince
        entries[key] = e
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, let e = self.entries[key], e.subs.isEmpty, e.idleSince == mark else { return }
            e.reg?.remove()
            self.entries[key] = nil
        }
    }
}

private final class PollVotesHandle: NSObject, ListenerRegistration {
    private var onRemove: (() -> Void)?
    init(_ onRemove: @escaping () -> Void) { self.onRemove = onRemove }
    /// ⛔ ON THE MAIN THREAD, WHOEVER CALLS IT (crash, build 1036, 2026-10-26): the hub is main-only,
    /// but a poll card's deinit hands this handle to `FirestoreHub.drop`, which removes off the main
    /// thread, and `release` then changed `entries` under the main thread's feet (EXC_BAD_ACCESS in
    /// swift_isUniquelyReferenced, PollVotesHub.release, on a utility queue).
    func remove() {
        guard let f = onRemove else { return }
        onRemove = nil
        if Thread.isMainThread { f() } else { DispatchQueue.main.async(execute: f) }
    }
}

// The poll body rendered inside a message bubble (background/meta come from the parent MessageBubble).
struct PollBubbleContent: View {
    let poll: PollCard
    let cid: String
    let messageId: String
    let isMe: Bool
    let dark: Bool
    /// 2026-09-24 decision D-composer-1: a poll now shows as a pending bubble before the server has
    /// it, under its clientId. A vote there would land on a message that never exists, so the
    /// options wait until the real message is in.
    var canVote: Bool = true

    @State private var votes: [String: [Int]] = [:]
    @State private var listener: ListenerRegistration?
    private var me: String { AuthService.shared.uid ?? "" }

    private var myVotes: Set<Int> { Set(votes[me] ?? []) }
    private var totalVoters: Int { votes.count }
    private func count(_ i: Int) -> Int { votes.values.reduce(0) { $0 + ($1.contains(i) ? 1 : 0) } }
    private func fraction(_ i: Int) -> Double { totalVoters == 0 ? 0 : Double(count(i)) / Double(totalVoters) }

    private var track: Color { isMe ? Color.white.opacity(0.25) : Color.primary.opacity(0.12) }
    private var fill: Color { isMe ? Color.white.opacity(0.9) : Color.primary.opacity(0.85) }
    private var accent: Color { isMe ? Color.white : Color.primary }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(poll.question).font(.system(size: 16, weight: .semibold))
                Text(poll.multiple ? "Select one or more" : "Select one")
                    .font(.caption2).opacity(0.7)
            }
            ForEach(Array(poll.options.enumerated()), id: \.offset) { i, opt in
                Button { toggle(i) } label: { optionRow(i, opt) }.buttonStyle(.plain)
            }
            Text("\(totalVoters) vote\(totalVoters == 1 ? "" : "s")").font(.caption2).opacity(0.7)
        }
        .onAppear {
            guard listener == nil else { return }
            listener = PollService.listen(cid: cid, messageId: messageId, anon: poll.hideVoters) { votes = $0 }
        }
        .onDisappear { listener?.remove(); listener = nil }
    }

    private func optionRow(_ i: Int, _ opt: String) -> some View {
        let chosen = myVotes.contains(i)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: chosen ? (poll.multiple ? "checkmark.square.fill" : "largecircle.fill.circle")
                                         : (poll.multiple ? "square" : "circle"))
                    .foregroundStyle(accent).font(.system(size: 16))
                Text(opt).font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                // Fixed size (not .caption) so it can't grow at large Dynamic Type and crush the narrow
                // fixed-width poll bubble's option label.
                Text("\(Int((fraction(i) * 100).rounded()))%")
                    .font(.system(size: 13, weight: .semibold)).opacity(0.85).layoutPriority(1)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(track).frame(height: 6)
                    Capsule().fill(fill).frame(width: max(6, geo.size.width * fraction(i)), height: 6)
                        .animation(.easeInOut(duration: 0.25), value: fraction(i))
                }
            }.frame(height: 6)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    private func toggle(_ i: Int) {
        guard canVote else { return }   // 2026-09-24 decision D-composer-1: not while pending
        var next: [Int]
        if poll.multiple {
            var s = myVotes
            if s.contains(i) { s.remove(i) } else { s.insert(i) }
            next = Array(s).sorted()
        } else {
            next = myVotes.contains(i) ? [] : [i]   // tapping the chosen one again clears it
        }
        // Two quick taps on a multiple-answer poll kept only the second choice (audit, 2026-09-24):
        // `myVotes` is read from the listener, which had not yet delivered the first tap, so the
        // second tap built its list from nothing and overwrote the first. Record the choice locally
        // straight away; the listener replaces it with the same thing a moment later.
        if next.isEmpty { votes[me] = nil } else { votes[me] = next }
        PollService.setVote(cid: cid, messageId: messageId, options: next)
    }
}

/// A poll option's picture (2026-11-14), loaded the way a chat photo is: memory, then disk, then
/// the shared download that decrypts with the chat's keys and fills the cache.
enum PollThumbs {
    @MainActor static func load(_ ref: PollImage, cid: String) async -> UIImage? {
        if let mem = DiskImageCache.shared.memoryImage(ref.url) { return mem }
        if let disk = await DiskImageCache.shared.image(for: ref.url) { return disk }
        if MediaFetch.sealedWithoutMe(ref.enc) { return nil }
        let ok = await MediaDownloads.shared.download(
            ref.url, priority: .user,
            finish: MediaFetch.photoFinisher(url: ref.url, enc: ref.enc, cid: cid))
        return ok ? await DiskImageCache.shared.image(for: ref.url) : nil
    }
}

// Compose a new poll (owner 2026-10-19, our own layout): question, 2–10 options, then Multiple
// answers, Hide who voted, Quiz (tap an option's circle to mark it right) and an end time.
struct PollComposerSheet: View {
    /// The chat, so option pictures are sealed and stored like a photo sent there (2026-11-14).
    var cid: String = ""
    var group: [String]? = nil
    let onSend: (_ marker: String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    /// Each option keeps its own id (audit 2026-10-20: removing one by index crashed the field
    /// binding) and its own right-answer mark.
    struct Opt: Identifiable {
        let id = UUID(); var text = ""; var right = false
        /// 2026-11-14: an optional picture (512px JPEG bytes, shown from `preview`).
        var imageData: Data? = nil
        var preview: UIImage? = nil
    }
    @State private var options: [Opt] = [Opt(), Opt()]
    /// ⛔ THE NEXT OPTION APPEARS BY ITSELF — owner 2026-10-21 (the reference app's composer): typing
    /// into the last option adds an empty one under it, up to 10; Return moves to the next. No "Add
    /// option" button.
    @FocusState private var focusedOpt: UUID?
    private static let maxOptions = 10
    @State private var multiple = false
    @State private var hideVoters = false
    @State private var quiz = false
    @State private var ends: EndChoice = .never
    @State private var sent = false
    /// H-77: the poll's own message id, chosen now so each option picture is stored as
    /// `<pollMid>.o<n>.enc`, a name the storage rules can tie to the poll's author.
    @State private var pollMid = UUID().uuidString
    @State private var nextSlot = 0
    /// Option pictures: which row the photo picker is choosing for, and the upload before sending.
    @State private var pickingFor: UUID?
    @State private var showPicker = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var uploading = false
    @State private var uploadError: String?
    /// ⛔ PICTURES GO UP WHEN THEY ARE PICKED, NOT WHEN SEND IS TAPPED (owner 2026-11-14: Send spun
    /// for seconds with three option pictures; the reference app sends at once). Each option's
    /// upload starts the moment its picture is attached, so by Send it is usually finished and Send
    /// only waits for whatever is still on the way. Replacing or removing a picture cancels its upload.
    @State private var preUploads: [UUID: Task<PollImage, Error>] = [:]
    /// Dragging by the ≡ handle (2026-11-15): each row's frame on screen, the option being dragged,
    /// and the row centres taken when the drag began (fixed slots, so a row that has just moved
    /// cannot bounce straight back while the List is still re-measuring).
    @State private var rowFrames: [UUID: CGRect] = [:]
    @State private var draggingOpt: UUID?
    /// True while a finger holds a handle. SwiftUI resets it on a cancelled drag too (the List's
    /// scroll can take the touch, and then `onEnded` never runs), which ends the drag below.
    @GestureState private var handleHeld = false
    @State private var dragSlots: [CGFloat] = []

    enum EndChoice: Hashable, CaseIterable {
        case never, hour, day, week
        var label: String {
            switch self { case .never: "Never"; case .hour: "In 1 hour"; case .day: "In 1 day"; case .week: "In 1 week" }
        }
        var seconds: Double? {
            switch self { case .never: nil; case .hour: 3600; case .day: 86_400; case .week: 604_800 }
        }
    }

    /// The options kept (non-empty), each with whether it was marked right and its picture.
    private var kept: [(id: UUID, text: String, right: Bool, image: Data?)] {
        options.compactMap { o in
            let t = o.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : (o.id, t, o.right, o.imageData)
        }
    }
    private var canSend: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && kept.count >= 2
            && (!quiz || kept.contains { $0.right })
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Question") {
                    TextField("Ask a question", text: $question, axis: .vertical).lineLimit(1...3)
                }
                Section {
                    // ⛔ NO EDIT MODE (owner 2026-11-15: on device the constant edit mode showed
                    // neither the red minus nor the handle, so options could not be moved or
                    // deleted). The reference app's way instead: every filled row ends in its own
                    // ≡ handle that drags the row (our own gesture, below), a long press on the row
                    // also drags it (the List's own onMove), and a swipe left deletes it while more
                    // than two options are filled. The empty row that grows the list stays last.
                    ForEach(Array(options.enumerated()), id: \.element.id) { i, o in
                        optionRow(i, o.id)
                            .moveDisabled(o.text.isEmpty)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                if !o.text.isEmpty && filledCount > 2 {
                                    Button(role: .destructive) { removeOption(o.id) } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }
                    .onMove { from, to in
                        options.move(fromOffsets: from, toOffset: to)
                        // The empty row that grows the next option always stays last.
                        let filled = options.filter { !$0.text.isEmpty }
                        options = filled + options.filter { $0.text.isEmpty }
                    }
                } header: {
                    Text("Options")
                } footer: {
                    if quiz { Text("Tap the circle next to the right answer.") }
                }
                Section {
                    // A quiz takes one answer (audit 2026-10-20: quiz + multiple locked voters after
                    // their first pick).
                    setting("checklist", "Multiple answers", $multiple).disabled(quiz)
                    // Not in a channel (owner 2026-11-15): a channel's poll is always anonymous
                    // (2026-10-29 S4), so the switch there did nothing.
                    if !isChannel { setting("eye.slash", "Hide who voted", $hideVoters) }
                    setting("graduationcap", "Quiz", $quiz)
                    Picker(selection: $ends) {
                        ForEach(EndChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                    } label: {
                        row("timer", "Ends")
                    }
                } footer: {
                    Text(footer)
                }
            }
            .listStyle(.insetGrouped)
            .photosPicker(isPresented: $showPicker, selection: $pickedItem, matching: .images)
            .onChange(of: pickedItem) { _, item in
                guard let item, let id = pickingFor else { return }
                pickedItem = nil
                Task { await attach(item, to: id) }
            }
            .interactiveDismissDisabled(uploading)
            // Closed without sending: stop the pictures still on the way.
            .onDisappear { if !sent { preUploads.values.forEach { $0.cancel() } } }
            .alert("Could not send the poll", isPresented: Binding(get: { uploadError != nil },
                                                                   set: { if !$0 { uploadError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(uploadError ?? "") }
            .navigationTitle("New Poll").navigationBarTitleDisplayMode(.inline)
            .onChange(of: quiz) { _, on in if on { multiple = false } }
            .onChange(of: multiple) { _, many in if !many { keepOneRight() } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if uploading {
                        ProgressView()
                    } else {
                        Button("Send") { send() }.fontWeight(.semibold).disabled(!canSend)
                    }
                }
            }
        }
    }

    private var isChannel: Bool { !cid.isEmpty && Conversation.Right.isChannel(cid) }

    private var footer: String {
        var parts: [String] = []
        if isChannel { parts.append("Votes are anonymous in channels. Only the numbers show.") }
        else if hideVoters { parts.append("Results show only the numbers, not names.") }
        if quiz { parts.append("Voters see if they were right after they answer, and cannot change it.") }
        if ends != .never { parts.append("Voting stops automatically.") }
        return parts.isEmpty ? "Anyone in the chat can vote and see who voted." : parts.joined(separator: " ")
    }

    private func setting(_ icon: String, _ title: String, _ on: Binding<Bool>) -> some View {
        Toggle(isOn: on) { row(icon, title) }
    }

    /// A small glyph (owner 2026-10-20: the icons read too big) in a fixed slot, then the title.
    private func row(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 22)
            Text(title)
        }
    }

    private func optionRow(_ i: Int, _ id: UUID) -> some View {
        let right = options.first { $0.id == id }?.right ?? false
        return HStack(spacing: 10) {
            if quiz {
                Button { mark(id) } label: {
                    Image(systemName: right ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(right ? Color.green : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(right ? "Right answer" : "Mark as right answer")
            }
            TextField("Option \(i + 1)", text: Binding(
                get: { options.first { $0.id == id }?.text ?? "" },
                set: { v in
                    if let k = options.firstIndex(where: { $0.id == id }) { options[k].text = v }
                    tidyOptions()
                }))
                .focused($focusedOpt, equals: id)
                .submitLabel(.next)
                .onSubmit { focusNext(after: id) }
            // A picture for this option (2026-11-14): the paperclip picks one; once picked, the
            // small rounded thumbnail is a menu to replace or remove it.
            if let preview = options.first(where: { $0.id == id })?.preview {
                Menu {
                    Button { pick(for: id) } label: { Label("Replace Photo", systemImage: "photo") }
                    Button(role: .destructive) { clearImage(id) } label: {
                        Label("Remove Photo", systemImage: "trash")
                    }
                } label: {
                    Image(uiImage: preview).resizable().scaledToFill()
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .accessibilityLabel("Option photo")
            } else if !(options.first { $0.id == id }?.text.isEmpty ?? true) {
                Button { pick(for: id) } label: {
                    Image(systemName: "paperclip").font(.system(size: 16)).foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add a photo to this option")
            }
            // The ≡ handle at the row's right end (2026-11-15). Filled rows only: the empty row
            // that grows the list stays last.
            if !(options.first { $0.id == id }?.text.isEmpty ?? true) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(draggingOpt == id ? Color.accentColor : Color.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .updating($handleHeld) { _, held, _ in held = true }
                            .onChanged { v in dragHandle(id, toY: v.location.y) }
                            .onEnded { _ in endDrag() }
                    )
                    .accessibilityLabel("Reorder")
                    .onChange(of: handleHeld) { _, held in if !held { endDrag() } }
            }
        }
        .scaleEffect(draggingOpt == id ? 1.03 : 1)
        .animation(.easeOut(duration: 0.15), value: draggingOpt == id)
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { rowFrames[id] = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in rowFrames[id] = f }
            }
        )
    }

    /// How many options have words in them.
    private var filledCount: Int { options.filter { !$0.text.isEmpty }.count }

    /// Swipe-left Delete (2026-11-15). Only offered while more than two options are filled.
    private func removeOption(_ id: UUID) {
        if focusedOpt == id { focusedOpt = nil }
        preUploads.removeValue(forKey: id)?.cancel()
        rowFrames[id] = nil
        withAnimation { options.removeAll { $0.id == id } }
        tidyOptions()
    }

    /// The handle's drag: the finger's height on screen picks the nearest filled slot, and the
    /// option moves there with the other rows sliding, one light tap of haptics per step.
    private func dragHandle(_ id: UUID, toY y: CGFloat) {
        if draggingOpt != id {
            // A row cleared in the middle sinks below the filled ones first, as onMove does, so
            // the filled rows are exactly the first `filledCount` slots.
            let filled = options.filter { !$0.text.isEmpty }
            let empty = options.filter { $0.text.isEmpty }
            if filled.map(\.id) + empty.map(\.id) != options.map(\.id) { options = filled + empty }
            dragSlots = options.prefix(filled.count).map { rowFrames[$0.id]?.midY ?? .nan }
            // Without every slot measured there is nothing safe to aim at.
            if dragSlots.contains(where: { $0.isNaN }) { dragSlots = [] }
            draggingOpt = id
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        guard !dragSlots.isEmpty, let from = options.firstIndex(where: { $0.id == id }),
              from < dragSlots.count else { return }
        var target = from
        var best = CGFloat.greatestFiniteMagnitude
        for (k, c) in dragSlots.enumerated() where abs(c - y) < best {
            best = abs(c - y); target = k
        }
        guard target != from else { return }
        withAnimation(.snappy(duration: 0.22)) {
            options.move(fromOffsets: IndexSet(integer: from), toOffset: target > from ? target + 1 : target)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func endDrag() {
        draggingOpt = nil
        dragSlots = []
    }

    private func pick(for id: UUID) {
        pickingFor = id
        showPicker = true
    }

    private func clearImage(_ id: UUID) {
        guard let k = options.firstIndex(where: { $0.id == id }) else { return }
        options[k].imageData = nil
        options[k].preview = nil
        preUploads.removeValue(forKey: id)?.cancel()
    }

    /// Starts (or restarts) the upload of one option's picture in the background.
    private func startUpload(_ id: UUID, data: Data) {
        preUploads.removeValue(forKey: id)?.cancel()
        guard !cid.isEmpty else { return }
        let cid = cid, group = group, mid = pollMid, slot = nextSlot
        nextSlot += 1
        preUploads[id] = Task {
            try await ChatService.uploadPollImage(cid: cid, data: data, group: group, prepared: true,
                                                  messageId: mid, slot: slot)
        }
    }

    /// Reads the picked photo, shrinks it to 512px on its long side and keeps it on the row.
    private func attach(_ item: PhotosPickerItem, to id: UUID) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return }
        let jpeg = ChatService.downscaledJPEG(data, maxDimension: 512, quality: 0.75)
        guard let ui = UIImage(data: jpeg) else { return }
        await MainActor.run {
            guard let k = options.firstIndex(where: { $0.id == id }) else { return }
            options[k].imageData = jpeg
            options[k].preview = ui
            startUpload(id, data: jpeg)
        }
    }

    /// Always one empty option at the end while there is room: typed into, it grows a new one. Extra
    /// empty rows at the end (the words cleared) fold back to one; never below two rows.
    private func tidyOptions() {
        if let last = options.last, !last.text.isEmpty, options.count < Self.maxOptions {
            options.append(Opt())
        }
        // Two empty rows at the end: drop the last, never a row the cursor is in.
        while options.count > 2,
              options[options.count - 1].text.isEmpty, options[options.count - 2].text.isEmpty,
              focusedOpt != options[options.count - 1].id {
            options.removeLast()
        }
    }

    private func focusNext(after id: UUID) {
        guard let k = options.firstIndex(where: { $0.id == id }) else { return }
        if k + 1 < options.count { focusedOpt = options[k + 1].id } else { focusedOpt = nil }
    }

    /// A quiz has one right answer (multiple is off while Quiz is on).
    private func mark(_ id: UUID) {
        for k in options.indices { options[k].right = options[k].id == id ? !options[k].right : false }
    }

    private func keepOneRight() {
        var seen = false
        for k in options.indices where options[k].right {
            if seen { options[k].right = false } else { seen = true }
        }
    }

    private func send() {
        // A second tap during the dismiss animation sent the poll twice (audit, 2026-09-24).
        guard !sent, !uploading, canSend else { return }
        let id = String(UUID().uuidString.prefix(12).lowercased())
        let list = kept
        let texts = list.map(\.text)
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = quiz ? list.indices.filter { list[$0].right } : []
        let endsAt = ends.seconds.map { (Date().timeIntervalSince1970 + $0) * 1000 }
        let many = multiple, anon = hideVoters
        let build: ([PollImage?]) -> String = { images in
            Message.pollMarkerText(id: id, question: q, options: texts, multiple: many,
                                   hideVoters: anon, correct: correct, endsAt: endsAt, images: images)
        }
        let pictures = list.map(\.image)
        guard pictures.contains(where: { $0 != nil }), !cid.isEmpty else {
            sent = true
            onSend(build([]))
            dismiss()
            return
        }
        // The poll is still sent only once every picture is stored, so no one ever sees a poll
        // pointing at a file that is not there yet. The uploads began when each picture was picked
        // (`startUpload`); a picture without one (should not happen) starts here.
        let count = pictures.count
        var pending: [(Int, UUID, Task<PollImage, Error>)] = []
        for (i, o) in list.enumerated() {
            guard let data = o.image else { continue }
            if preUploads[o.id] == nil { startUpload(o.id, data: data) }
            if let t = preUploads[o.id] { pending.append((i, o.id, t)) }
        }
        uploading = true
        Task {
            do {
                var images = [PollImage?](repeating: nil, count: count)
                for (i, _, t) in pending { images[i] = try await t.value }
                await MainActor.run {
                    uploading = false
                    guard !sent else { return }
                    sent = true
                    let marker = build(images)
                    ChatService.notePollMessageId(marker, pollMid)   // H-77: sent under that id
                    onSend(marker)
                    dismiss()
                }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run {
                    // A failed upload is dropped so the next Send starts that picture again.
                    for (_, oid, t) in pending where preUploads[oid] == t { preUploads[oid] = nil }
                    uploading = false; uploadError = msg
                }
            }
        }
    }
}

// The results page (owner 2026-10-19): each option with its count and, unless the poll hides
// them, who chose it; the end time or "Poll ended"; Stop Poll for its creator.
struct PollResultsSheet: View {
    let poll: PollCard
    let cid: String
    let messageId: String
    let closed: Bool
    let isCreator: Bool
    let names: [String: String]
    let meName: String

    @Environment(\.dismiss) private var dismiss
    @State private var votes: [String: [Int]] = [:]
    @State private var listener: ListenerRegistration?
    @State private var confirmStop = false
    @State private var stopped = false
    @State private var stopError: String?
    private var me: String { AuthService.shared.uid ?? "" }

    private var isOpen: Bool {
        if closed || stopped { return false }
        if let e = poll.endsAt { return Date().timeIntervalSince1970 * 1000 < e }
        return true
    }
    private func voters(_ i: Int) -> [String] {
        votes.filter { $0.value.contains(i) }.map(\.key)
            .sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
    }
    private func name(_ uid: String) -> String { uid == me ? meName : (names[uid] ?? "Member") }

    private var status: String {
        let n = votes.count
        let count = "\(n) vote\(n == 1 ? "" : "s")"
        if !isOpen { return "Poll ended · \(count)" }
        if let e = poll.endsAt {
            let left = Date(timeIntervalSince1970: e / 1000)
            return "\(count) · ends \(left.formatted(.relative(presentation: .named)))"
        }
        return count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        if poll.isQuiz {
                            Label("Quiz", systemImage: "graduationcap").font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text(poll.question).font(.title3.weight(.semibold))
                        Text(status).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                ForEach(poll.options.indices, id: \.self) { i in
                    let who = voters(i)
                    Section {
                        // A channel never names its voters (2026-10-29, S4): counts only, as an
                        // anonymous poll; its map holds placeholders (`PollService.anonPrefix`).
                        if poll.hideVoters || Conversation.Right.isChannel(cid) {
                            Text(who.isEmpty ? "No votes" : "\(who.count) vote\(who.count == 1 ? "" : "s")")
                                .foregroundStyle(.secondary)
                        } else if who.isEmpty {
                            Text("No votes").foregroundStyle(.secondary)
                        } else {
                            ForEach(who, id: \.self) { uid in
                                HStack(spacing: 12) {
                                    AvatarView(name: name(uid), photoUrl: nil, size: 30)
                                    Text(name(uid)).lineLimit(1)
                                }
                            }
                        }
                    } header: {
                        HStack(spacing: 6) {
                            if poll.correct.contains(i), votes[me] != nil || !isOpen {   // only after I voted or it ended (audit)
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            }
                            if let img = poll.image(i) {
                                SecureImageView(imageUrl: img.url, enc: img.enc, cid: cid, smallSync: true)
                                    .frame(width: 28, height: 28)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            Text(poll.options[i]).textCase(nil)
                            Spacer()
                            Text(percent(who.count)).textCase(nil)
                        }
                    }
                }
                if poll.hideVoters || Conversation.Right.isChannel(cid) {
                    Section { } footer: { Text("Names are hidden for this poll.") }
                }
                if isCreator && isOpen {
                    Section {
                        Button(role: .destructive) { confirmStop = true } label: {
                            Label("Stop Poll", systemImage: "stop.circle")
                        }
                    } footer: {
                        Text("No one can vote after this. The results stay.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Poll Results").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .onAppear {
                guard listener == nil else { return }
                listener = PollService.listen(cid: cid, messageId: messageId, anon: poll.hideVoters) { votes = $0 }
            }
            .onDisappear { listener?.remove(); listener = nil }
            .alert("Stop this poll?", isPresented: $confirmStop) {
                Button("Cancel", role: .cancel) {}
                Button("Stop Poll", role: .destructive) { stop() }
            } message: { Text("No one will be able to vote anymore.") }
            .alert("Could not stop the poll", isPresented: Binding(get: { stopError != nil },
                                                                 set: { if !$0 { stopError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(stopError ?? "") }
        }
    }

    private func percent(_ n: Int) -> String {
        votes.isEmpty ? "0%" : "\(Int((Double(n) / Double(votes.count) * 100).rounded()))%"
    }

    private func stop() {
        stopped = true
        Task {
            do { try await PollService.stop(cid: cid, messageId: messageId) } catch {
                let msg = error.localizedDescription
                await MainActor.run { stopped = false; stopError = msg }
            }
        }
    }
}
