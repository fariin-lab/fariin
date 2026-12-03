import Foundation
import UIKit
import FirebaseAuth

/// An event waiting in the outbox, with how often the server refused it alone.
struct NewsOutboxEvent: Codable, Equatable {
    var e: NewsEvent
    var refusals: Int = 0

    static func == (a: NewsOutboxEvent, b: NewsOutboxEvent) -> Bool { a.e.rid == b.e.rid && a.refusals == b.refusals }
}

/// A finished read waiting in the outbox. `lid` is a local id (reads carry no rid on the wire).
struct NewsOutboxRead: Codable, Equatable {
    var r: NewsRead
    var lid: String
    var refusals: Int = 0

    static func == (a: NewsOutboxRead, b: NewsOutboxRead) -> Bool { a.lid == b.lid && a.refusals == b.refusals }
}

/// `outbox.json`.
struct NewsOutboxSnapshot: Codable {
    static let version = 1
    static let name = "outbox.json"

    var v: Int = NewsOutboxSnapshot.version
    var events: [NewsOutboxEvent]
    var reads: [NewsOutboxRead]
    /// The batch last sent and not yet answered: a resend of the same rows reuses its id, so the
    /// server skips a batch it already counted.
    var lastBid: String?
    var lastIds: [String]
}

/// News events outbox (newsfeed SPEC 6.7): events and finished reads wait on disk and go in one
/// `newsReport` batch (<= 100 events + 100 reads) 1 s after the first row starts waiting, at once when
/// the News page goes away (`flushNow`), when the app goes to the background, or when 100 events
/// wait; never more than one batch a second. Accepted -> removed. `invalid-argument` -> the batch is
/// halved; a single row refused 3 times is dropped. Network / server trouble -> retry after
/// 2 * 2^(n-1) s, n <= 8. Rows older than 24 h are dropped. Stamped with its account.
@MainActor final class NewsEvents {
    static let shared = NewsEvents()
    static let batchMax = 100
    static let flushAt = 100
    static let maxAgeMs: Int64 = 24 * 3600 * 1000
    /// Rows kept at most (a phone offline for long does not grow the file without end).
    static let keepMax = 1000
    /// A row waits this long for others to join its batch; also the least time between two batches (s).
    static let soonDelay: Double = 1

    private(set) var events: [NewsOutboxEvent] = []
    private(set) var reads: [NewsOutboxRead] = []
    private var lastBid: String?
    private var lastIds: [String] = []
    private var uid: String?
    private var epoch = 0
    private var sending = false
    private var failures = 0
    /// Rows a batch may hold in all; halved on `invalid-argument`, back to full after a success.
    private var limit = 2 * NewsEvents.batchMax
    private var retryTask: Task<Void, Never>?
    /// The 1 s send that is waiting (`sendSoon`).
    private var soonTask: Task<Void, Never>?
    /// When the last batch went out (CACurrentMediaTime).
    private var lastSendAt: Double = -.greatestFiniteMagnitude
    private var observing = false
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    private init() {}

    // MARK: Pure parts (tested)

    /// How many events and reads the next batch takes: events first, at most 100 of each, at most
    /// `limit` in all.
    static func plan(events: Int, reads: Int, limit: Int) -> (events: Int, reads: Int) {
        let cap = max(1, limit)
        let e = min(events, batchMax, cap)
        let r = min(reads, batchMax, max(0, cap - e))
        return (e, r)
    }

    /// Retry wait after `n` failures in a row: 2 * 2^(n-1) s, n capped at 8.
    static func backoff(_ n: Int) -> Double {
        let k = min(max(n, 1), 8)
        return 2 * pow(2, Double(k - 1))
    }

    // MARK: Input

    func report(_ e: NewsEvent) {
        guard ensureAccount() != nil else { return }
        events.append(NewsOutboxEvent(e: e))
        trim()
        save()
        if events.count >= NewsEvents.flushAt { flush() } else { sendSoon() }
    }

    /// A finished read (from `NewsReadMetrics`).
    func addRead(_ r: NewsRead) {
        guard ensureAccount() != nil else { return }
        reads.append(NewsOutboxRead(r: r, lid: UUID().uuidString))
        trim()
        save()
        sendSoon()
    }

    /// The News page went away: what waits goes now (still at most one batch a second).
    func flushNow() {
        guard uid != nil, !events.isEmpty || !reads.isEmpty else { return }
        flush()
    }

    /// Sends what waits now (the app going to the background calls this too). Within 1 s of the last
    /// batch it waits out the rest of that second instead.
    func flush() {
        // A batch on its way calls flush again when it is answered (and ends the background task then).
        guard !sending else { return }
        guard retryTask == nil, let me = uid, NewsFeature.isOn, Auth.auth().currentUser?.uid == me else {
            endBackgroundTask()
            return
        }
        let gap = lastSendAt + NewsEvents.soonDelay - CACurrentMediaTime()
        if gap > 0 {
            // Keeps the background task (if any): the send that is waiting ends it.
            sendSoon(after: gap)
            return
        }
        trim()
        let n = NewsEvents.plan(events: events.count, reads: reads.count, limit: limit)
        guard n.events + n.reads > 0 else {
            endBackgroundTask()
            return
        }
        let batchEvents = Array(events.prefix(n.events))
        let batchReads = Array(reads.prefix(n.reads))
        let ids = batchEvents.map(\.e.rid) + batchReads.map(\.lid)
        let bid: String
        if let last = lastBid, lastIds == ids {
            bid = last
        } else {
            bid = UUID().uuidString
            lastBid = bid
            lastIds = ids
            save()
        }
        sending = true
        lastSendAt = CACurrentMediaTime()
        soonTask?.cancel()
        soonTask = nil
        let ep = epoch
        Task { @MainActor [weak self] in
            var failure: NewsError? = nil
            do {
                _ = try await NewsAPI.report(events: batchEvents.map(\.e), reads: batchReads.map(\.r), bid: bid)
            } catch {
                failure = NewsError(error)
            }
            guard let self, self.epoch == ep, self.uid == me else { return }
            self.finished(ids: Set(ids), failure: failure)
        }
    }

    // MARK: Account

    func reset() {
        epoch += 1
        retryTask?.cancel()
        retryTask = nil
        soonTask?.cancel()
        soonTask = nil
        lastSendAt = -.greatestFiniteMagnitude
        sending = false
        failures = 0
        limit = 2 * NewsEvents.batchMax
        events = []
        reads = []
        lastBid = nil
        lastIds = []
        uid = nil
        endBackgroundTask()
    }

    /// The signed-in account (owner gate on), taking its saved outbox on the first call.
    @discardableResult private func ensureAccount() -> String? {
        guard NewsFeature.isOn, let me = Auth.auth().currentUser?.uid else { return nil }
        observe()
        if uid != me {
            reset()
            uid = me
            let ep = epoch
            Task { @MainActor [weak self] in
                let saved = await NewsDisk.load(NewsOutboxSnapshot.self, name: NewsOutboxSnapshot.name, uid: me)
                guard let self, self.epoch == ep, self.uid == me, let saved,
                      saved.v == NewsOutboxSnapshot.version else { return }
                let haveE = Set(self.events.map(\.e.rid))
                let haveR = Set(self.reads.map(\.lid))
                self.events = saved.events.filter { !haveE.contains($0.e.rid) } + self.events
                self.reads = saved.reads.filter { !haveR.contains($0.lid) } + self.reads
                if self.lastBid == nil {
                    self.lastBid = saved.lastBid
                    self.lastIds = saved.lastIds
                }
                self.trim()
                self.save()
                // Rows left from an earlier run go out now too, not at the next background.
                if !self.events.isEmpty || !self.reads.isEmpty { self.sendSoon() }
            }
        }
        return me
    }

    // MARK: Private

    private func finished(ids: Set<String>, failure: NewsError?) {
        sending = false
        guard let failure else {
            failures = 0
            limit = 2 * NewsEvents.batchMax
            events.removeAll { ids.contains($0.e.rid) }
            reads.removeAll { ids.contains($0.lid) }
            lastBid = nil
            lastIds = []
            save()
            if events.count >= NewsEvents.flushAt || bgTask != .invalid {
                flush()
            } else {
                endBackgroundTask()
                // Rows that came in while this batch was on its way.
                if !events.isEmpty || !reads.isEmpty { sendSoon() }
            }
            return
        }
        // NEWS_FAILED twice in a row: the batch itself may be what crashes the server, so it goes
        // down the refusal path below (halve, drop a lone row after three) instead of blocking.
        if failure.isTransient, !(failure.isServerFailure && failures >= 2) {
            failures += 1
            let wait = NewsEvents.backoff(failures)
            let ep = epoch
            endBackgroundTask()
            retryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled, let self, self.epoch == ep else { return }
                self.retryTask = nil
                self.flush()
            }
            return
        }
        if failure.reason == .off {
            // The gate closed: nothing will be taken. Keep the rows (24 h max) for when it opens, and
            // ask again at most once a minute (new rows would otherwise send every second).
            lastSendAt = CACurrentMediaTime() + 59
            endBackgroundTask()
            return
        }
        // Refused (malformed, or any other refusal): halve, and drop a lone row refused three times.
        if ids.count <= 1 {
            for i in events.indices where ids.contains(events[i].e.rid) { events[i].refusals += 1 }
            for i in reads.indices where ids.contains(reads[i].lid) { reads[i].refusals += 1 }
            events.removeAll { $0.refusals >= 3 }
            reads.removeAll { $0.refusals >= 3 }
            limit = 1
        } else {
            limit = max(1, ids.count / 2)
        }
        lastBid = nil
        lastIds = []
        save()
        flush()
    }

    /// Sends once `wait` s have passed (1 s by default: the reads and events of that second go in one
    /// batch). One waits at a time; nothing while a batch is out or a retry waits out its backoff
    /// (those send again themselves).
    private func sendSoon(after wait: Double = NewsEvents.soonDelay) {
        guard soonTask == nil, retryTask == nil, !sending, uid != nil else { return }
        let ep = epoch
        soonTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, wait) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.epoch == ep else { return }
            self.soonTask = nil
            self.flush()
        }
    }

    private func trim() {
        let cutoff = NewsTime.nowMs() - NewsEvents.maxAgeMs
        events.removeAll { $0.e.t < cutoff }
        reads.removeAll { $0.r.t < cutoff }
        if events.count > NewsEvents.keepMax { events.removeFirst(events.count - NewsEvents.keepMax) }
        if reads.count > NewsEvents.keepMax { reads.removeFirst(reads.count - NewsEvents.keepMax) }
    }

    private func save() {
        guard let uid else { return }
        NewsDisk.save(NewsOutboxSnapshot(events: events, reads: reads, lastBid: lastBid, lastIds: lastIds),
                      name: NewsOutboxSnapshot.name, uid: uid)
    }

    private func observe() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in self?.wentToBackground() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in self?.becameActive() }
        }
    }

    private func wentToBackground() {
        NewsReadMetrics.shared.stop()
        guard uid != nil, !events.isEmpty || !reads.isEmpty else { return }
        if bgTask == .invalid {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "news.report") { [weak self] in
                MainActor.assumeIsolated { self?.endBackgroundTask() }
            }
        }
        if retryTask != nil {
            retryTask?.cancel()
            retryTask = nil
        }
        soonTask?.cancel()
        soonTask = nil
        flush()
    }

    private func becameActive() {
        // A retry waiting out its backoff goes now that the app is back.
        guard retryTask != nil else { return }
        retryTask?.cancel()
        retryTask = nil
        flush()
    }

    private func endBackgroundTask() {
        guard bgTask != .invalid else { return }
        let t = bgTask
        bgTask = .invalid
        UIApplication.shared.endBackgroundTask(t)
    }
}
