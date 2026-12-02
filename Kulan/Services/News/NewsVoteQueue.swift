import Foundation
import UIKit
import FirebaseAuth

/// One `newsVote` waiting to go (SPEC 5.4, 6.4).
struct NewsVoteJob: Codable, Equatable {
    let cid: String
    let mid: String
    let action: NewsVoteAction
    /// Idempotency id: a resend of this job is a no-op on the server.
    let rid: String
    /// ms, when cast.
    let at: Int64

    var isChannelAction: Bool { action == .hide_channel || action == .unhide_channel }
}

/// Votes, hides and unhides, sent one at a time in the order they were cast (SPEC 6.4). Persisted
/// (`votes.json`), so a vote cast just before leaving the screen or the app still goes. Sending starts
/// at once; network trouble retries after 2, 4, 8 ... 256 s; a refusal drops the job; anything older
/// than 24 h is dropped. Stamped with its account: another account's jobs never go.
@MainActor final class NewsVoteQueue {
    static let shared = NewsVoteQueue()
    static let fileName = "votes.json"
    static let maxAgeMs: Int64 = 24 * 3600 * 1000
    static let maxJobs = 200

    private(set) var jobs: [NewsVoteJob] = []
    private var uid: String?
    private var inFlightRid: String?
    private var failures = 0
    /// NEWS_FAILED answers per job (rid), so one job that always crashes the server is dropped
    /// after `maxServerFailures` tries instead of holding every later vote for 24 h.
    private var serverFailures: [String: Int] = [:]
    static let maxServerFailures = 3
    private var retryTask: Task<Void, Never>?
    private var epoch = 0
    private var observing = false

    private init() {}

    /// Coalescing (pure): an `undo` cancels a like / dislike of the same post that has not gone yet,
    /// an `unhide_channel` cancels a waiting `hide_channel` of the same channel (and the reverse);
    /// then neither goes. Anything else joins the end.
    static func coalesce(_ jobs: [NewsVoteJob], adding job: NewsVoteJob, inFlightRid: String?) -> [NewsVoteJob] {
        var out = jobs
        let opposite: (NewsVoteJob) -> Bool = { old in
            guard old.rid != inFlightRid else { return false }
            switch job.action {
            case .undo:
                return old.cid == job.cid && old.mid == job.mid && (old.action == .like || old.action == .dislike)
            case .unhide_channel:
                return old.cid == job.cid && old.action == .hide_channel
            case .hide_channel:
                return old.cid == job.cid && old.action == .unhide_channel
            case .like, .dislike:
                return false
            }
        }
        if let i = out.lastIndex(where: {
            $0.cid == job.cid && $0.isChannelAction == job.isChannelAction && (job.isChannelAction || $0.mid == job.mid)
        }), opposite(out[i]) {
            out.remove(at: i)
            return out
        }
        out.append(job)
        return out
    }

    /// Retry wait after `n` failures in a row: 2 * 2^(n-1) s, n capped at 8.
    static func backoff(_ n: Int) -> Double {
        let k = min(max(n, 1), 8)
        return 2 * pow(2, Double(k - 1))
    }

    /// Takes the signed-in account's saved queue and starts sending.
    func start(uid me: String) {
        observe()
        guard uid != me else { pump(); return }
        reset()
        uid = me
        let ep = epoch
        Task { @MainActor [weak self] in
            let saved = await NewsDisk.load([NewsVoteJob].self, name: NewsVoteQueue.fileName, uid: me) ?? []
            guard let self, self.epoch == ep, self.uid == me else { return }
            let known = Set(self.jobs.map(\.rid))
            self.jobs = saved.filter { !known.contains($0.rid) } + self.jobs
            self.pump()
        }
    }

    func enqueue(cid: String, mid: String, action: NewsVoteAction) {
        guard let me = Auth.auth().currentUser?.uid, NewsFeature.isOn else { return }
        if uid != me { start(uid: me) }
        let job = NewsVoteJob(cid: cid, mid: mid, action: action, rid: UUID().uuidString, at: NewsTime.nowMs())
        jobs = NewsVoteQueue.coalesce(jobs, adding: job, inFlightRid: inFlightRid)
        if jobs.count > NewsVoteQueue.maxJobs { jobs.removeFirst(jobs.count - NewsVoteQueue.maxJobs) }
        save()
        // A new vote does not wait out a network backoff.
        if retryTask != nil {
            retryTask?.cancel()
            retryTask = nil
        }
        pump()
    }

    /// Everything dropped (sign-out, another account). The file goes with the account's folder.
    func reset() {
        epoch += 1
        retryTask?.cancel()
        retryTask = nil
        inFlightRid = nil
        failures = 0
        serverFailures = [:]
        jobs = []
        uid = nil
    }

    private func save() {
        guard let uid else { return }
        NewsDisk.save(jobs, name: NewsVoteQueue.fileName, uid: uid, delay: 0.3)
    }

    private func observe() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in self?.foregrounded() }
        }
    }

    private func foregrounded() {
        guard uid != nil else { return }
        retryTask?.cancel()
        retryTask = nil
        pump()
    }

    private func pump() {
        guard inFlightRid == nil, retryTask == nil, let me = uid, NewsFeature.isOn,
              Auth.auth().currentUser?.uid == me else { return }
        let cutoff = NewsTime.nowMs() - NewsVoteQueue.maxAgeMs
        let before = jobs.count
        jobs.removeAll { $0.at < cutoff }
        if jobs.count != before { save() }
        guard let job = jobs.first else { return }
        inFlightRid = job.rid
        let ep = epoch
        Task { @MainActor [weak self] in
            var retry = false
            do {
                _ = try await NewsAPI.vote(cid: job.cid, mid: job.mid, action: job.action, rid: job.rid)
            } catch {
                let e = NewsError(error)
                retry = e.isTransient
                if e.isServerFailure, let self {
                    let n = (self.serverFailures[job.rid] ?? 0) + 1
                    self.serverFailures[job.rid] = n
                    if n >= NewsVoteQueue.maxServerFailures { retry = false }
                }
            }
            guard let self, self.epoch == ep, self.uid == me else { return }
            self.finished(job, retry: retry)
        }
    }

    private func finished(_ job: NewsVoteJob, retry: Bool) {
        inFlightRid = nil
        if retry {
            failures += 1
            let wait = NewsVoteQueue.backoff(failures)
            let ep = epoch
            retryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled, let self, self.epoch == ep else { return }
                self.retryTask = nil
                self.pump()
            }
            return
        }
        // Sent, or refused (a refusal would be refused again): either way it is done.
        failures = 0
        serverFailures[job.rid] = nil
        jobs.removeAll { $0.rid == job.rid }
        save()
        pump()
    }
}
