import Foundation
import UIKit

// Last-decrypted messages per chat: in memory, AND on disk since 2026-08-16.
//
// This is what lets a reopened chat render its conversation SYNCHRONOUSLY at ThreadRepository.init
// — fully painted and frozen BEFORE the push transition — instead of fading in a beat late while
// the E2EE decrypt runs off the main thread. It's Fariin's local decrypted render-state / local DB:
// the messages are already unlocked and ready, so the screen isn't empty when the push starts.
//
// ⚠️ THIS HEADER USED TO SAY "kept in memory ONLY (wiped when the app is killed)", and that
// sentence was the whole bug. It was true, it was written down, and it meant a chat opened after
// the app was killed painted a wallpaper, a header and a composer with no messages in them — which
// is precisely what the owner caught by slowing a screen recording down. A stale comment describing
// a real limit is not a warning if nobody acts on it; the limit is gone now and so is the sentence.
//
// Main-actor only (written from ThreadRepository on the main thread); the disk writes hop off it.
final class ThreadMessageCache {
    static let shared = ThreadMessageCache()
    private init() {
        // Background shrink (cache-evacuation idea, softened): keep the cache so reopening a
        // chat after backgrounding is still instant, but trim each chat to ~2 screens of messages so a
        // backgrounded app isn't holding thousands of decrypted Message structs under memory/thermal
        // pressure (the SwiftUI-layout watchdog kill happened exactly there).
        // ⛔ `queue: nil`, NOT `.main`, AND IT IS THE ONE LINE IN A WATCHDOG KILL'S STACK.
        //
        // Crash report 2026-08-21, build 631: `0x8BADF00D`, scene-update, ten seconds exhausted in
        // the BACKGROUND — with the app on 0.02s of CPU, 0%, so nothing of ours was computing. The
        // main thread was parked in `-[NSOperation waitUntilFinished]`, inside `_CFXNotificationPost`,
        // inside `-[UIApplication _applicationDidEnterBackground]`. This observer is that operation.
        //
        // Passing a queue makes NotificationCenter wrap the block in an `NSOperation`, enqueue it and
        // WAIT. But `didEnterBackground` is posted on the main thread, so the run loop that would run
        // that operation is the very one blocked waiting for it. On a healthy phone it turns over
        // fast enough not to matter; on a thermally throttled one (this report: state "serious") the
        // wait is what runs out the ten-second allowance.
        //
        // `nil` runs the block synchronously on the POSTING thread, which for this notification is
        // always main anyway — so it lands on the same thread at the same moment, with no operation
        // and nothing to wait on. The work is a dictionary trim; inline is where it belongs.
        //
        // ⚠️ The other `queue: .main` observers in the app are deliberately left alone. They hang off
        // foreground, become-active, memory-warning and player notifications, none of which run
        // against a hard suspend deadline. This one does, which is the whole reason it is different.
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.trim(to: 4)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.trim(to: 16)
            for (cid, msgs) in self.byCid where msgs.count > self.backgroundCap {
                self.byCid[cid] = Self.keepVisible(msgs, self.backgroundCap)
            }
        }
    }

    // Recency covers both the decoded page and its write-deduplication copy.
    // Never evict pending sends or a page whose disk write hasn't succeeded.
    private var recent: [String] = []
    private var writes: [String: Int] = [:]
    private var writeClock = 0
    private func touch(_ cid: String) {
        if recent.last != cid {
            recent.removeAll { $0 == cid }
            recent.append(cid)
        }
        trim(to: 48)
    }

    private func trim(to limit: Int) {
        while recent.count > limit, let i = recent.firstIndex(where: { writes[$0] == nil && reads[$0] == nil }) {
            let cid = recent.remove(at: i)
            byCid[cid] = nil
            lastPersisted[cid] = nil
        }
    }

    private var byCid: [String: [Message]] = [:]
    /// Bumped by `removeAll`, read by `prewarm`.
    private var generation = 0
    private let cap = 200            // bound memory — the recent window is all the first screen needs
    private let backgroundCap = 60   // ~2 screens; enough for an instant reopen after backgrounding

    /// ⛔ THE NEWEST `n` MESSAGES THAT SHOW, NOT THE NEWEST `n` DOCS (owner 2026-11-09, his channel
    /// VE3: its 95 newest docs were deleted posts, so a 60-doc cut kept only tombstones and the one
    /// live post, "Hello Guys", was never in the saved copy; every open after a background showed a
    /// blank or one-row channel until the server answered, up to 10 s later). The cut counts only
    /// messages that are not deleted and keeps the tombstones between them, never past 300 docs.
    static func keepVisible(_ msgs: [Message], _ n: Int) -> [Message] {
        var shown = 0, start = msgs.count
        for i in stride(from: msgs.count - 1, through: 0, by: -1) {
            if msgs.count - i > 300 { break }
            start = i
            if !msgs[i].deleted { shown += 1; if shown >= n { break } }
        }
        return Array(msgs[start...])
    }

    private var lastExpirySweep: Date?

    /// Words and files of messages whose timer ran out while their chat stayed closed (bug search
    /// 2026-11-01): `store` only runs for an open chat, so they sat on disk until it was reopened,
    /// for ever if it never was. Rewrites only the files that change. At most every ten minutes.
    func sweepExpired() {
        if let last = lastExpirySweep, Date().timeIntervalSince(last) < 600 { return }
        lastExpirySweep = Date()
        let gen = generation
        io.async { [weak self] in
            guard let self, self.generation == gen else { return }
            let files = (try? FileManager.default.contentsOfDirectory(at: Self.directory,
                                                                      includingPropertiesForKeys: nil)) ?? []
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")   // H-94
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")   // H-94
            let now = ServerClock.now   // 2026-11-26 (audit A60): server time, as `expiresAt` is (ServerClock)
            var gone: [Message] = []
            for url in files {
                guard let data = try? Data(contentsOf: url) else { continue }
                // A file an older build wrote that no longer decodes (bug hunt K-33) can still hold
                // expired disappearing text: it goes, and the chat opens cold from the server.
                guard let all = try? decoder.decode([Message].self, from: data) else {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                let kept = all.filter { m in m.expiresAt.map { now < $0 } ?? true }
                guard kept.count != all.count, let out = try? encoder.encode(kept) else { continue }
                try? out.write(to: url, options: [.atomic])
                try? FileManager.default.setAttributes([.protectionKey: Self.protection],
                                                       ofItemAtPath: url.path)
                gone += all.filter { m in m.expiresAt.map { now >= $0 } ?? false }
            }
            guard !gone.isEmpty else { return }
            Task { @MainActor in
                for m in gone { ChatService.forgetLocalCopies(of: m, cid: nil) }
            }
        }
    }

    func store(_ cid: String, _ messages: [Message]) {
        byCid[cid] = messages.suffix(cap).map { $0 }
        persist(cid, byCid[cid] ?? [])
        touch(cid)
    }

    /// Memory first, then DISK — and the disk half is why opening a chat after the app was killed no
    /// longer paints an empty wallpaper.
    ///
    /// The owner slowed a screen recording down frame by frame: the header, the wallpaper and the
    /// composer were all drawn, and the bubbles were the only thing missing. That is exactly what a
    /// memory-only cache looks like from a cold start — this class said so itself, in its own header.
    ///
    /// Synchronous fallback for explicit history operations. Chat opening uses loadAsync.
    func messages(for cid: String) -> [Message]? {
        if let warm = memoryMessages(for: cid) { return warm }
        guard let cold = loadFromDisk(cid), !cold.isEmpty else { return nil }
        byCid[cid] = cold
        touch(cid)
        return cold
    }

    /// ⛔ READ THE TOP CHATS BEFORE THE FINGER DOES — owner, 2026-09-25: "first time in the app, I tap
    /// a chat, the row stays grey and the chat takes time to open." The first open of each chat did
    /// the disk read and the JSON decode of `messages(for:)` on the main thread, inside the tap,
    /// before the push could start; the row's deselect animation waited behind it. Messengers warm
    /// the chats you are likely to open while the list is on screen. This does the read and decode
    /// on the disk queue and only hands the result to the main thread, which is all `byCid` needs.
    /// A chat already in memory is skipped, and a chat opened meanwhile keeps what it loaded itself.
    func prewarm(_ cids: [String]) {
        for cid in cids where byCid[cid] == nil && reads[cid] == nil {
            loadAsync(cid, speculative: true) { _ in }
        }
    }

    private final class Read {
        let operation = BlockOperation()
        var callbacks: [([Message]?) -> Void] = []
    }
    private var reads: [String: Read] = [:]
    private let readQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "fariin.threadcache.read"
        q.maxConcurrentOperationCount = 2
        return q
    }()

    func memoryMessages(for cid: String) -> [Message]? {
        guard let page = byCid[cid] else { return nil }
        touch(cid)
        return page
    }

    // A tap promotes a queued prefetch and joins its decode. Only the main queue
    // owns reads and callbacks. A store landing during the read always wins.
    func loadAsync(_ cid: String, speculative: Bool = false, _ done: @escaping ([Message]?) -> Void) {
        if let page = memoryMessages(for: cid) {
            done(page.isEmpty ? nil : page)
            return
        }
        if let read = reads[cid] {
            read.callbacks.append(done)
            if !speculative { read.operation.queuePriority = .veryHigh }
            return
        }
        let read = Read()
        reads[cid] = read
        read.callbacks = [done]
        read.operation.qualityOfService = speculative ? .utility : .userInitiated
        read.operation.queuePriority = speculative ? .normal : .veryHigh
        read.operation.addExecutionBlock { [weak self, weak read] in
            guard let self, let read, !read.operation.isCancelled else { return }
            let cold = self.loadFromDisk(cid)
            DispatchQueue.main.async {
                guard self.reads[cid] === read else { return }
                self.reads[cid] = nil
                let page = self.byCid[cid] ?? cold
                if let page, !page.isEmpty {
                    self.byCid[cid] = page
                    self.touch(cid)
                }
                for callback in read.callbacks { callback(page?.isEmpty == false ? page : nil) }
            }
        }
        readQueue.addOperation(read.operation)
    }

    // UNSENT MESSAGES, kept across leaving and re-entering a chat.
    //
    // ThreadRepository is created per-cid and deallocated when you leave the conversation, and its
    // `pending` array — the optimistic messages that have not been echoed back by the server yet — died
    // with it. Send while offline, go back to the chat list, reopen: the message was simply gone, even
    // though the send was still owed. It looked like the message was lost, and there was nothing left on
    // screen to retry from.
    //
    // This cache outlives the repository, so pending messages ride along with the decrypted window that
    // is already kept here. Bounded like everything else; unsent counts are tiny in practice.
    //
    // ⚠️ STILL MEMORY ONLY, and now by choice rather than by obstacle. This note used to say a
    // durable outbox "needs Message to be Codable and a disk store" — both of which now exist, three
    // feet below. It is deliberately not used here: a message written to disk as still-sending would
    // come back after a relaunch as a bubble waiting on an upload that no longer has any bytes,
    // because the bytes it was carrying are exactly what the disk format leaves out. A durable
    // outbox has to persist the CONTENT and re-drive the send, which is a real piece of work and not
    // a side effect of this cache.
    private var pendingByCid: [String: [Message]] = [:]
    func storePending(_ cid: String, _ messages: [Message]) {
        if messages.isEmpty { pendingByCid[cid] = nil } else { pendingByCid[cid] = messages }
    }
    func pending(for cid: String) -> [Message] { pendingByCid[cid] ?? [] }

    /// Sign-out/delete: these are DECRYPTED messages — never let them survive into
    /// another account's session on this device.
    func removeAll() {
        byCid = [:]; pendingByCid = [:]; lastPersisted = [:]
        recent.removeAll()
        writes.removeAll()
        let abandoned = reads
        reads.removeAll()
        // These callbacks belong to the outgoing session. Reporting a disk miss
        // here would start a second database read while that session is being wiped.
        for read in abandoned.values {
            read.operation.cancel()
            read.callbacks.removeAll()
        }
        generation += 1   // an in-flight `prewarm` must not land after this
        // ⚠️ AND THE DISK COPY. This used to be memory only, so signing out was enough on its own;
        // it is not any more, and a folder of decrypted conversations left behind would be the worst
        // thing in this file.
        // ⛔ SYNCHRONOUS, LIKE EVERY OTHER DECRYPTED STORE'S WIPE. `AudioCache.removeAll()` and
        // `VideoCache.removeAll()` delete on the calling thread; this one queued the delete at
        // utility priority, so terminating between sign-out and the block running — the user closing
        // the app on the sign-out screen, or iOS reclaiming it — left the folder behind. Nothing
        // re-runs the wipe and nothing reconciles it at launch, so it simply stayed. One
        // `removeItem` on a directory is not worth the window it was leaving open.
        //
        // X1: a `persist` queued a moment before this call may already be writing on `io`, off this
        // thread, and the bump above cannot reach into work already in flight there. `io` is serial,
        // so an empty block sent to it only runs once everything already queued there has finished.
        // Waiting on that here, before the delete, guarantees any write still in flight has landed
        // first, so the delete below always runs last and the account's messages cannot survive it.
        io.sync {}
        try? FileManager.default.removeItem(at: Self.directory)
    }

    // MARK: - The disk half

    /// ⚠️ THESE ARE DECRYPTED MESSAGES ON DISK, and that is a real decision, taken by the owner on
    /// 2026-08-16 after being told plainly. It is what every messenger does — a chat you can only
    /// read while online is not a chat app — but it means the protection below is load-bearing, not
    /// decoration.
    ///
    /// `completeUntilFirstUserAuthentication`: unreadable until the phone has been unlocked once
    /// after a reboot. Not `.complete`, which would also block WRITES while the screen is locked, and
    /// messages arrive then — the cache would quietly stop updating exactly when it is filling up.
    private static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    /// Application Support, not Caches: the system may evict Caches under disk pressure, and this is
    /// on the path that decides whether a chat opens full or empty.
    private static let directory: URL = {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("threads-v1", isDirectory: true)
        makeDirectory(dir)
        return dir
    }()

    /// Create the folder protected and OUT OF BACKUP.
    ///
    /// ⛔ NEVER INTO A BACKUP. This folder holds the last sixty FULLY DECRYPTED messages of every
    /// conversation, and it was the one decrypted store in the app without this line — the audio
    /// cache, the video cache, the image cache and the gif cache all set it.
    ///
    /// That made it the single path by which chat plaintext leaves the phone. The identity key is
    /// written `…ThisDeviceOnly`, so it never enters a backup and cannot be restored elsewhere;
    /// the text it had already decrypted went anyway, and an unencrypted local backup is readable
    /// by anyone holding it.
    ///
    /// Owner audit 2026-10-06 chat #22: this used to run once, in the `directory` initialiser. The
    /// flag lives on the FOLDER, and `removeAll` (sign-out) deletes the folder, so the next account
    /// signed in without a relaunch had its decrypted messages written into a fresh folder `persist`
    /// made without the flag — straight into the backup. Every creation goes through here now.
    private static func makeDirectory(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: protection])
        var flagged = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? flagged.setResourceValues(values)
    }

    /// Two screens, not the 200 held in memory. The first frame needs what the first frame shows;
    /// the listener has the rest of the history a moment later, and writing 200 decrypted messages
    /// per chat on every snapshot would be real work for content nobody is looking at.
    private let diskCap = 60
    private let io = DispatchQueue(label: "fariin.threadcache.disk", qos: .utility)

    /// ⚠️ NOT `cid.hashValue`. Swift's hash is seeded PER PROCESS, so the same chat would get a
    /// different filename on every launch — the cache would write forever and never once be read,
    /// and it would look like it simply did not work. The cid itself is the name, with anything a
    /// path could argue about replaced.
    private static func fileURL(_ cid: String) -> URL {
        let safe = cid.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "-" }
        return directory.appendingPathComponent("\(String(safe)).json")
    }

    /// The last thing written for each chat, so a rebuild that changed nothing writes nothing.
    /// `ThreadRepository.rebuild()` calls `store` on every snapshot — typing flags and read receipts
    /// included — and encoding a screen of messages for a change the screen cannot see is work for
    /// no one.
    private var lastPersisted: [String: [Message]] = [:]

    private func loadFromDisk(_ cid: String) -> [Message]? {
        guard let data = try? Data(contentsOf: Self.fileURL(cid)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")   // H-94
        // Any failure means "no cache", never a crash and never a half-built conversation: a format
        // this build no longer understands is simply a cold open, exactly as before this existed.
        // The unreadable file is removed, so its decrypted text does not sit there (bug hunt K-33).
        guard let msgs = try? decoder.decode([Message].self, from: data) else {
            try? FileManager.default.removeItem(at: Self.fileURL(cid))
            return nil
        }
        // A cold open paints from here before the live snapshot: the media slots must be known too,
        // or a forward of a clip already on this phone would start downloading (`MediaOrigin`).
        for m in msgs { MediaOrigin.note(m) }
        return msgs
    }

    private func persist(_ cid: String, _ messages: [Message]) {
        let slice = Self.keepVisible(messages, diskCap)
        // Identity for "is this the same screen as last time".
        // ⛔ EVERY MESSAGE'S MUTABLE FIELDS, NOT JUST THE LAST ONE'S — owner, 2026-09-27, reactions
        // missing after coming back to a chat. The old stamp was the count, the last id and the last
        // text's length, so a reaction added or removed on any message but the newest never reached
        // the disk: after a relaunch the chat opened on the old copy and the reaction was missing
        // until the live listener caught up. A hash of each message's reactions, text, edit and
        // delete state costs microseconds for 60 messages and misses nothing the screen draws.
        //
        // Owner audit 2026-10-06 chat #20: it missed the media. A photo, video or voice note is
        // written first with `uploading` and no url, then the url is attached; text, reactions, edit
        // and delete are the same in both, so the stamp did not move, the file kept the empty first
        // copy, and a relaunch opened on a placeholder. A hand-picked field list is the bug, for the
        // fourth time in this code, so the comparison is now the whole message (`Message` is
        // Equatable): every field, a few microseconds for 60 rows, nothing to forget next time.
        guard lastPersisted[cid] != slice else { return }
        lastPersisted[cid] = slice
        writeClock += 1
        let ticket = writeClock
        writes[cid] = ticket
        // X1: capture the generation now, on the caller's thread, the same way `prewarm` and
        // `loadAsync` do, so this write can tell a sign-out that happened after it was queued from
        // one that happened before.
        let gen = generation
        io.async { [weak self] in
            // `removeAll` bumps `generation` before it wipes the folder and then waits on this same
            // queue before it deletes (see `removeAll`). So even if this read of `generation` lands a
            // moment too early and lets a stale write through, the wipe right after it removes what
            // was written. This check only saves the wasted work in the common case.
            guard let self, self.generation == gen else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            // H-94: NaN or Infinity on one message (a sender's choice) made the whole save throw.
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
            guard let data = try? encoder.encode(slice) else {
                self.finishWrite(cid, ticket: ticket, success: false)
                return
            }
            // #22: a sign-out deleted the folder; re-create it WITH the backup exclusion, never bare.
            if !FileManager.default.fileExists(atPath: Self.directory.path) {
                Self.makeDirectory(Self.directory)
            }
            let url = Self.fileURL(cid)
            do { try data.write(to: url, options: [.atomic]) }
            catch { self.finishWrite(cid, ticket: ticket, success: false); return }
            self.finishWrite(cid, ticket: ticket, success: true)
            try? FileManager.default.setAttributes([.protectionKey: Self.protection],
                                                   ofItemAtPath: url.path)
        }
    }

    private func finishWrite(_ cid: String, ticket: Int, success: Bool) {
        DispatchQueue.main.async {
            guard self.writes[cid] == ticket else { return }
            if success {
                self.writes[cid] = nil
                self.trim(to: 48)
            } else {
                // Keep the only good copy resident and allow the next store to retry.
                self.lastPersisted[cid] = nil
            }
        }
    }
}
