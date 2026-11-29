import Foundation
import UIKit
import FirebaseStorage

// ===== ONE DOWNLOAD PER FILE, FOR THE WHOLE APP =====
//
// Owner, 2026-09-26: "when someone sends me a photo or video the app should handle it exactly like the
// reference apps", with the architecture, not just the look. Eight research passes over both reference
// codebases; what they agree on, and what this file is:
//
//   1. ONE job per remote file, however many screens want it. The bubble, the viewer, the prefetch
//      sweep and save-to-Photos used to each call the network on their own, so one photo could be
//      fetched three times at once. Here every caller joins the same job, and the job is torn down
//      only when it finishes — never because the first caller went away.
//   2. THE BYTES OUTLIVE THE CELL. The chat rows dropped a finished download on the floor when the
//      cell had been reused in the meantime, so scrolling past a loading photo and back started it
//      again from zero. A job's finisher (decrypt + store) runs whether or not anyone is still looking.
//   3. A REAL STATE MACHINE the UI draws from: waiting for a tap → downloading (bytes, total) →
//      done, or failed (retryable / permanent). Nothing on screen invents its own.
//   4. TRANSIENT FAILURES RETRY BY THEMSELVES, with resume data so a retry continues where the last
//      attempt stopped instead of from byte zero. 403/404 is permanent (the mailman model deletes a
//      delivered object). Everything else backs off 1, 2, 4, 8, 16s, then waits for a tap, the
//      network coming back, or the app returning to the foreground.
//   5. BACKGROUNDING: a job in flight asks for background time to finish. If the time runs out it is
//      paused WITH its resume data written to disk, and it continues from there on the next
//      foreground — even after the app was killed, which neither a plain retry nor the old code did.
//   6. PRIORITY: a tap starts at once. Automatic jobs run at most `maxAuto` at a time, newest request
//      first, so what is on screen now beats what was flung past a second ago.
//   7. TEMP FILES: the downloaded ciphertext lives in one folder, is deleted the moment it has been
//      decrypted, and the folder is emptied on every launch. Resume files older than three days go too.
//
// ⚠️ MAIN THREAD ONLY. Every property is touched on the main thread: the session's delegate queue is
// `.main`, and the public API is `@MainActor`. The decrypt/store work runs detached in the finisher.

enum MediaDownloadState: Equatable {
    /// No job and nothing known. A caller that finds the file cached never asks, so this is also
    /// what a finished file looks like to someone who did not watch it finish.
    case none
    /// Held: the auto-download policy said no, the file is over the automatic size ceiling, or the
    /// user cancelled. A tap starts (or resumes) it. `total` is known when a response said so.
    case waitingTap(total: Int64?)
    /// Bytes are moving. `total` is nil until the response carries a length.
    case downloading(received: Int64, total: Int64?)
    /// `permanent`: the server no longer has the file (403/404) — a tap cannot help.
    case failed(permanent: Bool)
    case done

    var isActive: Bool { if case .downloading = self { return true }; return false }
    /// The fraction to draw, when there is an honest one.
    var fraction: Double? {
        guard case .downloading(let r, let t) = self, let t, t > 0 else { return nil }
        return min(1, max(0, Double(r) / Double(t)))
    }
}

@MainActor
final class MediaDownloads {
    static let shared = MediaDownloads()

    enum Priority: Int { case auto = 0, user = 1 }

    /// Decrypts and stores the downloaded file. Returns whether the result is really on disk.
    /// Runs detached, off the main thread; the file is deleted after it returns.
    typealias Finisher = @Sendable (URL) async -> Bool

    /// Automatic jobs running at once. The reference apps run more (12), but they are fetching from
    /// a CDN over HTTP/2 with much smaller chat photos; four keeps a flung chat from saturating a
    /// weak mobile link while the one photo he is looking at waits its turn.
    private let maxAuto = 4
    private let maxAttempts = 5

    private final class Job {
        let url: String
        var finish: Finisher
        var priority: Priority
        /// Automatic jobs over this many bytes stop at the headers and wait for a tap.
        var autoLimit: Int64?
        var state: MediaDownloadState = .none
        var task: URLSessionDownloadTask?
        var resumeData: Data?
        var attempts = 0
        /// An "r2:" job's presigned link (R2Media), asked for once per start.
        var signed: URL?
        var signing = false
        /// When the presigned link of this job's last task stops working (2026-11-26 audit A46):
        /// resume data made on it is resumed as it is while it has more than a minute left.
        var linkExpires: Date?
        /// An r2 403 already got one fresh signature (2026-11-26 audit A47); a second 403 is real.
        var resignedFor403 = false
        /// The cached link must not be reused: the next signing drops it first (audit A47).
        var dropCachedLink = false
        /// The resume data the running task started from, kept until it moves (audit A47): a task
        /// stopped while still waiting for a network path may hand back none of its own.
        var startedFrom: Data?
        /// Downloads that arrived whole but would not decrypt or store. See `didComplete`.
        var finishFailures = 0
        /// The last failure was the bytes not opening, not the network. The network-back and
        /// foreground retries leave such a job alone (fetching it again would not change the key);
        /// a tap, or a later automatic ask after the cool-off, still tries again.
        var failedOnFinish = false
        var total: Int64?
        /// Waiting because HE cancelled it or it is over the automatic ceiling — as opposed to waiting
        /// on the policy. Only a tap may start it again; a row being laid out again must not.
        var heldForTap = false
        /// When the retries ran out. Views with no tap of their own (an album tile, a reply thumb)
        /// may ask again once this is old enough, instead of staying broken until a relaunch.
        var failedAt: Date?
        /// Why the running task is being cancelled, so its completion knows it was on purpose.
        var stopReason: StopReason?
        /// A restart was asked for (`retryStalled`) while this job's stop was still landing: its
        /// completion starts it again instead of leaving it failed (triple check 2026-11-26).
        var restartWhenStopped = false
        var retryWork: DispatchWorkItem?
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        init(url: String, finish: @escaping Finisher, priority: Priority, autoLimit: Int64?) {
            self.url = url; self.finish = finish; self.priority = priority; self.autoLimit = autoLimit
        }
    }
    /// `noPath` (2026-11-26 audit A47): an r2 task parked waiting for a network path, stopped so it
    /// never goes out later on a signature that has died meanwhile.
    private enum StopReason { case user, overLimit, background, noPath }

    private var jobs: [String: Job] = [:]
    /// Automatic jobs waiting for a slot, oldest first; the newest is taken first.
    private var pending: [String] = []
    private var observers: [String: [UUID: (MediaDownloadState) -> Void]] = [:]
    /// Sizes learned from a response or from storage metadata, for the "15 MB" label.
    private var knownSizes: [String: Int64] = [:]
    /// Files moved out of URLSession's hands in `didFinishDownloadingTo`, awaiting their completion.
    private var landed: [Int: (file: URL, status: Int)] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private let workDir: URL
    private let resumeDir: URL
    private let delegate = SessionDelegate()
    private lazy var session: URLSession = {
        // The same parking behaviour chat media always had (see MediaSession): no path → wait for
        // one instead of failing at once. Its own session because this one needs a delegate.
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = true
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 3600
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 6
        // Same as MediaSession: a `fariin-photo://` name, should one ever reach a chat image view,
        // still opens through the signed-in Storage SDK.
        c.protocolClasses = [MediaHostGuard.self, ProfilePhotoURLProtocol.self] + (c.protocolClasses ?? [])   // H-61
        return URLSession(configuration: c, delegate: delegate, delegateQueue: .main)
    }()

    private init() {
        let fm = FileManager.default
        // ⛔ THE SWEEP RUNS OFF THE MAIN THREAD — owner, 2026-09-27, "the first chat after launch
        // opens late". This object is first touched by the first media bubble of the first chat,
        // on the main thread, and it deleted a folder tree and listed the resume folder right there.
        // Each launch now works in a folder of its own (one mkdir), so the old ones can be swept in
        // the background without any chance of deleting a download that is landing now.
        let root = fm.temporaryDirectory.appendingPathComponent("media-dl", isDirectory: true)
        let mine = UUID().uuidString
        workDir = root.appendingPathComponent(mine, isDirectory: true)
        resumeDir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("media-resume", isDirectory: true)
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let resume = resumeDir
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            // Rule 7: nothing from an earlier launch survives — anything there is a ciphertext
            // whose decrypt never ran.
            if let olds = try? fm.contentsOfDirectory(atPath: root.path) {
                for name in olds where name != mine { try? fm.removeItem(at: root.appendingPathComponent(name)) }
            }
            try? fm.createDirectory(at: resume, withIntermediateDirectories: true)
            let cutoff = Date().addingTimeInterval(-3 * 24 * 3600)
            if let old = try? fm.contentsOfDirectory(at: resume, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for f in old where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?
                                        .contentModificationDate ?? .distantPast) < cutoff {
                    try? fm.removeItem(at: f)
                }
            }
        }
        delegate.owner = self
        let nc = NotificationCenter.default
        nc.addObserver(forName: .networkCameBack, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MediaDownloads.shared.retryStalled() }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MediaDownloads.shared.retryStalled() }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MediaDownloads.shared.updateBackgroundTime() }
        }
    }

    // MARK: - Public API

    func state(for url: String) -> MediaDownloadState { jobs[url]?.state ?? .none }

    /// The job for this file was asked for by a person (a tap), not by the automatic download.
    func isUserRequested(_ url: String) -> Bool { jobs[url]?.priority == .user }

    /// The size in bytes, if a response or the storage metadata has said.
    func knownSize(for url: String) -> Int64? { knownSizes[url] }

    /// Watch one file. The handler is called at once with the current state, then on every change.
    func observe(_ url: String, _ handler: @escaping (MediaDownloadState) -> Void) -> UUID {
        let id = UUID()
        observers[url, default: [:]][id] = handler
        handler(state(for: url))
        return id
    }

    func stopObserving(_ url: String, _ id: UUID) {
        observers[url]?[id] = nil
        if observers[url]?.isEmpty == true { observers[url] = nil }
    }

    /// Start or join the job for `url`.
    ///
    /// - `autoAllowed`: false when the auto-download policy holds this file. An automatic request
    ///   then only records `.waitingTap` so the bubble can show its Download button.
    /// - `autoLimit`: bytes over which an AUTOMATIC job stops at the headers and waits for a tap.
    /// A `.user` request always runs, and upgrades a waiting or queued automatic job.
    /// ⛔ A FILE SEALED BEFORE I JOINED — owner 2026-10-21 (joined a public group: its old photos
    /// spun forever). An end-to-end group file carries one wrapped key per member AT SEND TIME
    /// (`EncMeta.w`). A later member has no copy, so the bytes can never be opened: downloading them
    /// again and again only spun the ring and then offered a retry that could not work. Marked a
    /// permanent failure at once, with nothing downloaded.
    func markUnreadable(_ url: String) {
        guard !url.isEmpty else { return }
        let job = jobs[url] ?? {
            let j = Job(url: url, finish: { _ in false }, priority: .auto, autoLimit: nil)
            jobs[url] = j
            return j
        }()
        job.failedAt = Date()
        set(job, .failed(permanent: true))
        resumeWaiters(job, false)
    }

    /// The other way (owner 2026-10-23, groups are not end-to-end encrypted): a member released the
    /// key of a file sealed before I joined, so it can open now. A permanent failure on it, from
    /// `markUnreadable` or a failed decrypt, is forgotten, `itemId` leaves DeadMedia, and the views
    /// showing it are told to try again (`.groupKeyReleased`). A job running or done is left alone.
    func clearUnreadable(_ url: String, itemId: String) {
        guard !url.isEmpty else { return }
        DeadMedia.unmark(itemId)
        if let job = jobs[url] {
            guard case .failed = job.state, job.task == nil else { return }
            jobs[url] = nil
            for handler in (observers[url] ?? [:]).values { handler(.none) }
        }
        NotificationCenter.default.post(name: .groupKeyReleased, object: nil, userInfo: ["url": url])
    }

    func request(_ url: String, priority: Priority, autoAllowed: Bool = true,
                 autoLimit: Int64? = nil, finish: @escaping Finisher) {
        guard !url.isEmpty else { return }
        if let job = jobs[url] {
            if priority == .user {
                job.heldForTap = false
                if job.priority == .auto { job.priority = .user; job.autoLimit = nil }
            }
            switch job.state {
            case .downloading:
                if job.task == nil, priority == .user { start(job) }   // queued → jump the queue
            case .done:
                break
            case .failed(let permanent):
                let cooled = Date().timeIntervalSince(job.failedAt ?? .distantPast) > 30
                if !permanent, priority == .user || cooled { job.attempts = 0; enqueueOrStart(job) }
            case .waitingTap, .none:
                // A policy hold lifts by itself when the policy allows (Wi-Fi came back); a hold he
                // chose, or the size ceiling, waits for his tap.
                if priority == .user || (autoAllowed && !job.heldForTap) { enqueueOrStart(job) }
            }
            return
        }
        let job = Job(url: url, finish: finish, priority: priority, autoLimit: priority == .auto ? autoLimit : nil)
        jobs[url] = job
        if priority == .auto, !autoAllowed {
            set(job, .waitingTap(total: knownSizes[url]))
            return
        }
        enqueueOrStart(job)
    }

    /// Start or join, and wait for the outcome. True when the file was downloaded and the finisher
    /// stored it. False when it ended waiting for a tap, failed, or the calling task was cancelled
    /// (the download itself carries on: someone asked for these bytes and they will be wanted again).
    func download(_ url: String, priority: Priority, autoAllowed: Bool = true,
                  autoLimit: Int64? = nil, finish: @escaping Finisher) async -> Bool {
        request(url, priority: priority, autoAllowed: autoAllowed, autoLimit: autoLimit, finish: finish)
        guard let job = jobs[url] else { return false }
        switch job.state {
        case .done: return true
        case .failed, .waitingTap: return false
        case .none, .downloading: break
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled { cont.resume(returning: false); return }
                job.waiters[id] = cont
            }
        } onCancel: {
            Task { @MainActor in
                if let c = job.waiters.removeValue(forKey: id) { c.resume(returning: false) }
            }
        }
    }

    /// The tap on a downloading item: stop it, keep what arrived, and wait for another tap —
    /// both references cancel on that tap rather than ignoring it.
    func cancel(_ url: String) {
        guard let job = jobs[url] else { return }
        pending.removeAll { $0 == url }
        job.retryWork?.cancel(); job.retryWork = nil
        if let task = job.task {
            job.stopReason = .user
            pause(task, job)
        } else if job.state.isActive {
            job.heldForTap = true
            set(job, .waitingTap(total: job.total))
            resumeWaiters(job, false)
        }
    }

    /// The clip reached VideoCache another way: `ChatVideoStream` played it to its last byte. Any
    /// job for it is over (its transfer is dropped, not paused), and every view watching this url
    /// hears `.done`, so a bubble behind the player stops offering a download.
    func noteStoredElsewhere(_ url: String) {
        guard !url.isEmpty else { return }
        pending.removeAll { $0 == url }
        removeResume(url)
        guard let job = jobs[url] else {
            observers[url]?.values.forEach { $0(.done) }
            return
        }
        job.retryWork?.cancel(); job.retryWork = nil
        if let task = job.task {
            // Cleared first, so its completion finds no job of its own and only tidies its file.
            job.task = nil
            task.cancel()
        }
        finishJob(job, .done)
        startNextPending()
        updateBackgroundTime()
    }

    /// The size of a remote file without downloading it, for a Download button that names its cost.
    /// Storage metadata is one small request, readable by exactly whoever may read the file.
    func fetchSize(_ url: String) async -> Int64? {
        if let s = knownSizes[url] { return s }
        guard url.contains("firebasestorage"),
              let meta = try? await Storage.storage().safeReference(forURL: url)?.getMetadata() else { return nil }
        knownSizes[url] = meta.size
        return meta.size
    }

    // MARK: - Scheduling

    private func enqueueOrStart(_ job: Job) {
        job.retryWork?.cancel(); job.retryWork = nil
        if job.task != nil { return }
        if job.priority == .user || runningAutoCount() < maxAuto {
            start(job)
        } else {
            pending.removeAll { $0 == job.url }
            pending.append(job.url)
            // Queued is still "on its way" as far as the bubble is concerned.
            set(job, .downloading(received: 0, total: job.total ?? knownSizes[job.url]))
        }
    }

    private func runningAutoCount() -> Int {
        jobs.values.filter { $0.task != nil && $0.priority == .auto }.count
    }

    private func startNextPending() {
        while runningAutoCount() < maxAuto, let url = pending.popLast() {
            if let job = jobs[url], job.task == nil { start(job) }
        }
    }

    private func start(_ job: Job) {
        pending.removeAll { $0 == job.url }
        // R2 (2026-11-12): "r2:" is not a web address. Ask the server for a short link first, then
        // start again with it.
        // ⛔ RESUME WHILE THE LINK LIVES (2026-11-26 audit A46): every retry used to sign again and
        // throw the resume data away, so a 100 MB group video on a link that drops every few minutes
        // restarted from byte 0 each time and never finished. The resume data holds the link it was
        // made on; while that link has more than a minute left it is resumed as it is. Only an
        // expired (or unknown) one signs again and starts over.
        if R2Media.isRef(job.url), job.signed == nil {
            if job.resumeData == nil, let saved = loadResume(job.url) {
                job.resumeData = saved
                job.linkExpires = loadResumeExpiry(job.url)
            }
            let resumable = job.resumeData != nil && (job.linkExpires?.timeIntervalSinceNow ?? 0) > 60
            if !resumable {
                guard !job.signing else { return }
                job.signing = true
                Task { @MainActor [weak self] in
                    if job.dropCachedLink {
                        job.dropCachedLink = false
                        await R2Media.forget(job.url)
                    }
                    let link = try? await R2Media.signedLink(job.url)
                    job.signing = false
                    guard let self, self.jobs[job.url] === job, job.task == nil else { return }
                    guard let link else { self.finishJob(job, .failed(permanent: false)); return }
                    job.signed = link.url
                    job.linkExpires = link.expires
                    job.resumeData = nil
                    self.removeResume(job.url)
                    self.start(job)
                }
                return
            }
        }
        let signedLink = job.signed
        job.signed = nil   // the next start asks again (it may have expired by then)
        guard let u = signedLink ?? URL(string: job.url) else { finishJob(job, .failed(permanent: true)); return }
        // The phone is too full (owner 2026-10-27, `LowStorage`): held for a tap instead of failing
        // half-way; a tapped one says why.
        let size = job.total ?? knownSizes[job.url]
        if LowStorage.tooFullToDownload(size: size) {
            job.heldForTap = true
            set(job, .waitingTap(total: size))
            resumeWaiters(job, false)
            if job.priority == .user { LowStorage.warnForDownload() }
            return
        }
        if job.resumeData == nil, signedLink == nil { job.resumeData = loadResume(job.url) }
        let task: URLSessionDownloadTask
        if let data = job.resumeData {
            task = session.downloadTask(withResumeData: data)
            job.startedFrom = data
            job.resumeData = nil
            removeResume(job.url)
        } else {
            job.startedFrom = nil
            task = session.downloadTask(with: u)
        }
        task.taskDescription = job.url
        job.failedOnFinish = false
        task.priority = job.priority == .user ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
        job.task = task
        job.stopReason = nil
        job.restartWhenStopped = false
        set(job, .downloading(received: 0, total: job.total ?? knownSizes[job.url]))
        task.resume()
        updateBackgroundTime()
    }

    private func pause(_ task: URLSessionDownloadTask, _ job: Job) {
        // A task that never moved keeps the data it started from (audit A47), taken now, before
        // anything can start the job again.
        let fallback = job.startedFrom
        task.cancel(byProducingResumeData: { data in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let data = data ?? fallback else { return }
                    job.resumeData = data
                    // Written to disk so the next launch continues too (rule 5).
                    MediaDownloads.shared.saveResume(data, for: job.url)
                }
            }
        })
    }

    /// Everything that failed for a reason time can fix, restarted: the signal came back, or the app
    /// is in front again (which also picks up jobs the background time ran out on).
    func retryStalled() {
        for job in jobs.values where !job.failedOnFinish {
            // Still stopping (a parked r2 task or the background stop, its cancel not landed yet):
            // skipped here, it stayed failed with nothing left to restart it. Its completion does.
            if job.task != nil {
                if job.stopReason == .noPath || job.stopReason == .background { job.restartWhenStopped = true }
                continue
            }
            if case .failed(false) = job.state {
                job.attempts = 0
                enqueueOrStart(job)
            }
        }
    }

    // MARK: - Session events

    fileprivate func didWrite(_ task: URLSessionDownloadTask, written: Int64, expected: Int64) {
        guard let url = task.taskDescription, let job = jobs[url], job.task === task else { return }
        let total: Int64? = expected > 0 ? expected : nil
        if let total {
            job.total = total
            knownSizes[url] = total
            // The ceiling for automatic downloads: the first callback carries the length, so an
            // over-limit file costs its headers and nothing more.
            if job.priority == .auto, let limit = job.autoLimit, total > limit {
                job.stopReason = .overLimit
                pause(task, job)
                return
            }
        }
        job.startedFrom = nil   // it moved: its own resume data is the newer one
        set(job, .downloading(received: written, total: total))
    }

    /// An r2 task waiting for a network path (2026-11-26 audit A47). Left parked, it would go out
    /// when the signal came back on a link signed up to an hour earlier, get a 403 and be marked
    /// gone for good. It is stopped instead, as a retryable failure; the network coming back
    /// (`retryStalled`) starts it again, resuming or signing as `start` decides.
    fileprivate func isWaitingForPath(_ task: URLSessionTask) {
        guard let url = task.taskDescription, let job = jobs[url], job.task === task,
              R2Media.isRef(url), job.stopReason == nil,
              let download = task as? URLSessionDownloadTask else { return }
        job.stopReason = .noPath
        pause(download, job)
    }

    fileprivate func didLand(_ task: URLSessionDownloadTask, at location: URL) {
        // URLSession deletes `location` when this returns, so the move must happen here, now.
        let dest = workDir.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.moveItem(at: location, to: dest)
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        landed[task.taskIdentifier] = (dest, status)
    }

    fileprivate func didComplete(_ task: URLSessionTask, error: Error?) {
        let arrival = landed.removeValue(forKey: task.taskIdentifier)
        guard let url = task.taskDescription, let job = jobs[url], job.task === task else {
            if let f = arrival?.file { try? FileManager.default.removeItem(at: f) }
            return
        }
        job.task = nil
        defer { startNextPending(); updateBackgroundTime() }

        if let reason = job.stopReason {
            job.stopReason = nil
            if let f = arrival?.file { try? FileManager.default.removeItem(at: f) }
            switch reason {
            case .user, .overLimit:
                job.heldForTap = true
                set(job, .waitingTap(total: job.total))
                resumeWaiters(job, false)
            case .background, .noPath:
                // Parked, not failed: the next foreground (or the network coming back) restarts it
                // from its resume data.
                // ⛔ A NO-PATH STOP RETRIES BY ITSELF TOO (triple check 2026-11-26). The network-back
                // notice comes only when the path goes from unsatisfied to satisfied, so Wi-Fi with
                // no internet, a VPN or a DNS stall never sent one and the file sat failed. The
                // usual backoff restarts it (`start` resumes or signs again); after the last attempt
                // it is failed as before and the notice or the foreground picks it up.
                // `job.resumeData` may still be on its way from `pause`; the backoff gives it time,
                // and `start` also reads the copy saved to disk.
                if reason == .noPath || job.restartWhenStopped {
                    if job.restartWhenStopped { job.restartWhenStopped = false; job.attempts = 0 }
                    retryOrFail(job, resumeData: job.resumeData)
                } else {
                    set(job, .failed(permanent: false))
                }
            }
            return
        }

        if error == nil, let arrival, (200..<300).contains(arrival.status) {
            job.resignedFor403 = false
            let finish = job.finish
            let file = arrival.file
            Task.detached(priority: job.priority == .user ? .userInitiated : .utility) {
                let ok = await finish(file)
                try? FileManager.default.removeItem(at: file)
                await MainActor.run {
                    // A download that decrypts to nothing is corrupt or truncated. Once more from
                    // scratch; after that it is a failure the user can retry.
                    // ⚠️ ONCE, as this comment always said (2026-10-23): the code handed it to the
                    // network retry, which fetched the WHOLE file again up to four more times for a
                    // file that could never open (a key this phone does not have).
                    if ok {
                        MediaDownloads.shared.finishJob(job, .done)
                    } else if job.finishFailures < 1 {
                        job.finishFailures += 1
                        MediaDownloads.shared.retryOrFail(job, resumeData: nil)
                    } else {
                        job.finishFailures = 0
                        job.failedOnFinish = true
                        job.failedAt = Date()
                        MediaDownloads.shared.set(job, .failed(permanent: false))
                        MediaDownloads.shared.resumeWaiters(job, false)
                    }
                }
            }
            return
        }
        if let f = arrival?.file { try? FileManager.default.removeItem(at: f) }

        // ⛔ AN R2 403 IS AN EXPIRED LINK FIRST (2026-11-26 audit A47). A Storage token URL that
        // answers 403 is deleted or forbidden; a presigned R2 link answers 403 when its 15 minutes
        // ran out (a parked request, a link from the cache), and the bubble said "unavailable" for
        // good over a file that was fine. Signed again once, from scratch; a refusal to sign is
        // already a retryable failure, and a 403 on the fresh link is real.
        if R2Media.isRef(job.url), arrival?.status == 403, !job.resignedFor403 {
            job.resignedFor403 = true
            job.dropCachedLink = true
            job.linkExpires = nil
            removeResume(job.url)
            retryOrFail(job, resumeData: nil)
            return
        }
        if let status = arrival?.status, status == 403 || status == 404 {
            // Gone from the server. For a delivered 1:1 video that is the mailman model working.
            finishJob(job, .failed(permanent: true))
            return
        }
        let resume = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        retryOrFail(job, resumeData: resume)
    }

    private func retryOrFail(_ job: Job, resumeData: Data?) {
        job.resumeData = resumeData
        job.attempts += 1
        guard job.attempts < maxAttempts else {
            if let d = resumeData { saveResume(d, for: job.url) }
            job.failedAt = Date()
            set(job, .failed(permanent: false))
            resumeWaiters(job, false)
            return
        }
        // Backoff 1, 2, 4, 8s. The bubble keeps its ring meanwhile: to him this is still loading.
        let delay = pow(2.0, Double(job.attempts - 1))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.jobs[job.url] === job, job.task == nil else { return }
                self.enqueueOrStart(job)
            }
        }
        job.retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func finishJob(_ job: Job, _ end: MediaDownloadState) {
        set(job, end)
        resumeWaiters(job, end == .done)
        removeResume(job.url)
        // A finished job has nothing left to share; the caches answer from here on. A permanent
        // failure stays so the bubble keeps saying so instead of trying again.
        if end == .done { jobs[job.url] = nil }
    }

    private func set(_ job: Job, _ s: MediaDownloadState) {
        guard job.state != s else { return }
        job.state = s
        observers[job.url]?.values.forEach { $0(s) }
    }

    private func resumeWaiters(_ job: Job, _ ok: Bool) {
        let w = job.waiters
        job.waiters = [:]
        w.values.forEach { $0.resume(returning: ok) }
    }

    // MARK: - Background time (rule 5)

    private func updateBackgroundTime() {
        let active = jobs.values.contains { $0.task != nil }
        if active, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MediaDownloads") {
                MainActor.assumeIsolated { MediaDownloads.shared.backgroundTimeExpired() }
            }
        } else if !active, backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func backgroundTimeExpired() {
        for job in jobs.values {
            guard let task = job.task else { continue }
            job.stopReason = .background
            pause(task, job)
        }
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - Resume files

    private func resumeFile(_ url: String) -> URL {
        let safe = Data(url.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return resumeDir.appendingPathComponent(String(safe.suffix(120)) + ".resume")
    }
    private func loadResume(_ url: String) -> Data? { try? Data(contentsOf: resumeFile(url)) }
    fileprivate func saveResume(_ d: Data, for url: String) {
        try? d.write(to: resumeFile(url), options: .atomic)
        // An r2 job's link end goes beside it (2026-11-26 audit A46), so a resume after a relaunch
        // knows whether the link inside the data still works. None known: none written, and the
        // next start signs again from 0, as before.
        let expiry = expiryFile(url)
        if let until = jobs[url]?.linkExpires {
            try? Data(String(until.timeIntervalSince1970).utf8).write(to: expiry, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: expiry)
        }
    }
    private func removeResume(_ url: String) {
        try? FileManager.default.removeItem(at: resumeFile(url))
        try? FileManager.default.removeItem(at: expiryFile(url))
    }
    private func expiryFile(_ url: String) -> URL {
        resumeFile(url).deletingPathExtension().appendingPathExtension("until")
    }
    private func loadResumeExpiry(_ url: String) -> Date? {
        guard let d = try? Data(contentsOf: expiryFile(url)),
              let t = Double(String(decoding: d, as: UTF8.self)) else { return nil }
        return Date(timeIntervalSince1970: t)
    }
}

/// URLSession holds its delegate strongly and calls it on `.main` (the session's delegate queue), so
/// every hop into the actor-isolated owner is already on the main thread.
private final class SessionDelegate: NSObject, URLSessionDownloadDelegate {
    weak var owner: MediaDownloads?

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            owner?.didWrite(downloadTask, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        MainActor.assumeIsolated {
            owner?.didWrite(downloadTask, written: fileOffset, expected: expectedTotalBytes)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated { owner?.didLand(downloadTask, at: location) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { owner?.didComplete(task, error: error) }
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        MainActor.assumeIsolated { owner?.isWaitingForPath(task) }
    }
}

// ===== What each kind of media does with its bytes =====

enum MediaFetch {
    /// Decrypt a downloaded file with the conversation's key (or pass legacy plaintext through).
    static func clearBytes(_ file: URL, enc: EncMeta?, cid: String) async -> Data? {
        guard let cipher = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        // 1:1 hardening (owner 2026-10-23): a 1:1 file always carries its seal; one without `enc`
        // would show as if it were end-to-end encrypted, so it is refused. Groups keep plain files.
        guard let enc else { return cid.contains("_") ? nil : cipher }
        return await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: enc)
    }

    /// A chat photo: decrypt, bound for display, and store in the image cache.
    ///
    /// Audit M18: stored as CACHE, not owned. The encrypted server copy stays (as for videos, see
    /// `videoFinisher`; the server deletes only view-once media), so a downloaded photo can be
    /// fetched and opened again, and owned files had no limit at all: busy groups grew the app by
    /// gigabytes, and Keep Media and Clear Cache could not touch them. As cache it sits under the
    /// image budget, Keep Media and Clear Cache, and downloads again when it is next shown. Photos
    /// already stored as owned by earlier builds stay owned: some of their server copies may be
    /// gone, so they are never put at risk. This phone's own sent photos stay owned too.
    static func photoFinisher(url: String, enc: EncMeta?, cid: String) -> MediaDownloads.Finisher {
        { file in
            guard let clear = await clearBytes(file, enc: enc, cid: cid),
                  let raw = UIImage(data: clear) else { return false }
            let bounded = raw.boundedForDisplay()
            let ready = (bounded === raw ? raw.preparingForDisplay() : bounded) ?? raw
            DiskImageCache.shared.store(ready, data: clear, for: url, owned: false)
            return true
        }
    }

    /// Start (or join) a chat photo's download under the photos policy.
    /// `gated`: the chat bubble's photos obey Settings › Storage and Data and the automatic ceiling;
    /// other callers (the viewer, a reply thumbnail) are the user asking for it directly.
    /// A group file whose key was wrapped for the members of the day, without me (see
    /// `MediaDownloads.markUnreadable`).
    /// Not so once a member released its key to the group (owner 2026-10-23; Crypto keeps released
    /// keys for group ids only, so a key found here is a group's).
    @MainActor static func sealedWithoutMe(_ enc: EncMeta?) -> Bool {
        guard let enc, let w = enc.w, let me = AuthService.shared.uid else { return false }
        return w[me] == nil && Crypto.shared.releasedKey(enc.n) == nil
    }

    @MainActor
    static func requestPhoto(url: String, enc: EncMeta?, cid: String, gated: Bool,
                             priority: MediaDownloads.Priority = .auto) {
        if sealedWithoutMe(enc) { MediaDownloads.shared.markUnreadable(url); return }
        MediaDownloads.shared.request(url, priority: priority,
                                      autoAllowed: !gated || AutoDownloadPrefs.allowedNow(.photos),
                                      autoLimit: gated ? MediaAutoDownloader.photoAutoBytes : nil,
                                      finish: photoFinisher(url: url, enc: enc, cid: cid))
    }

    /// A chat video: decrypt into VideoCache. The encrypted server copy stays: a cleared cache or a
    /// reinstall can fetch it again, and the rules never let a recipient delete it anyway.
    static func videoFinisher(url: String, enc: EncMeta?, cid: String, messageId: String,
                              authorId: String) -> MediaDownloads.Finisher {
        { file in
            guard let clear = await clearBytes(file, enc: enc, cid: cid),
                  VideoCache.store(clear, for: messageId) else { return false }
            return true
        }
    }

    @MainActor
    static func requestVideo(url: String, enc: EncMeta?, cid: String, messageId: String,
                             authorId: String, priority: MediaDownloads.Priority) {
        if sealedWithoutMe(enc) { MediaDownloads.shared.markUnreadable(url); return }
        MediaDownloads.shared.request(url, priority: priority,
                                      autoAllowed: AutoDownloadPrefs.allowedNow(.videos),
                                      autoLimit: MediaAutoDownloader.maxAutoBytes,
                                      finish: videoFinisher(url: url, enc: enc, cid: cid,
                                                            messageId: messageId, authorId: authorId))
    }

    /// A voice note: decrypt into AudioCache under its message id, the place the player looks first.
    /// Reports success only when the file is really on disk. No server delete here: a voice note is
    /// not under the mailman model (only delivered 1:1 videos are, see `videoFinisher`), and if that
    /// ever changes the delete belongs after this store, as it is there.
    static func voiceFinisher(enc: EncMeta?, cid: String, messageId: String) -> MediaDownloads.Finisher {
        dataFinisher(enc: enc, cid: cid) { AudioCache.save($0, for: messageId) }
    }

    /// Start (or join) a voice note's AUTOMATIC download, if `VoiceAutoDownload.decide` allows it
    /// on this network. A tap does not come here: the player asks `MediaDownloads` at `.user`, which
    /// joins this same job (one download per file) and runs whatever the policy says.
    @MainActor
    static func requestVoice(_ m: Message, cid: String, priority: MediaDownloads.Priority) {
        guard m.isAudio, let url = m.audioUrl, !url.isEmpty else { return }
        let cached = AudioCache.url(for: m.id) != nil
            || (m.clientId.map { AudioCache.url(for: $0) != nil } ?? false)
        let note = VoiceAutoDownload.Note(viewOnce: m.viewOnce, deleted: m.deleted, hasRemote: true,
                                          cached: cached, sealedWithoutMe: sealedWithoutMe(m.enc),
                                          duration: m.duration)
        let chat: VoiceAutoDownload.ChatKind = cid.contains("_") ? .oneToOne : .group
        switch VoiceAutoDownload.decide(note, network: AutoDownloadPrefs.currentNetwork,
                                        policy: AutoDownloadPrefs.voicePolicy, chat: chat) {
        case .download(let limit):
            MediaDownloads.shared.request(url, priority: priority, autoLimit: limit,
                                          finish: voiceFinisher(enc: m.enc, cid: cid, messageId: m.id))
        case .skip(.unreadable):
            // Sealed before I joined: downloading it can never open it (see `markUnreadable`).
            MediaDownloads.shared.markUnreadable(url)
        case .skip:
            break
        }
    }

    /// Any other file (voice note, document): decrypt and hand the bytes to `store`.
    static func dataFinisher(enc: EncMeta?, cid: String,
                             store: @escaping @Sendable (Data) -> Bool) -> MediaDownloads.Finisher {
        { file in
            guard let clear = await clearBytes(file, enc: enc, cid: cid) else { return false }
            return store(clear)
        }
    }
}
