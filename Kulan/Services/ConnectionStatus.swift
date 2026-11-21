import Foundation
import UIKit
import SwiftUI
import Network
import Observation
import FirebaseAuth
import FirebaseFirestore

// ⛔ THE TITLE SAYS WHETHER WE ARE CONNECTED — owner, 2026-09-16, with the reference app's header
// ringed in pen: a small spinner where the title is, and the word "Connecting".
//
// ── WHY THIS IS NOT A PORT ─────────────────────────────────────────────────────────────────────
//
// The reference app owns its transport, so it can name a connection state exactly: it is dialling,
// it has a socket, it is waiting on a reply. We are on Firestore, which deliberately hides all of
// that — it queues writes, serves from cache and reconnects on its own, and there is no "are you
// connected" to ask it. Copying their state machine would mean inventing states we cannot observe.
//
// So this reports the two facts we CAN observe, and says only what each one honestly supports:
//
//   · `NWPathMonitor`  — is there a route off this device at all. Definitive, and the one case where
//                        "Waiting for network" is a true statement rather than a guess.
//   · Firestore's `metadata.isFromCache`, from ONE listener that asks for metadata changes — see
//                        the correction below. Cache while the path is up is exactly "we are online
//                        and the server has not answered yet", which is what "Connecting" means.
//
// ⛔ THE FIRST VERSION OF THIS SHIPPED IN 747 AND STUCK ON "Connecting" — his screenshot, a fully
// loaded chat list under a spinner that never cleared. The mistake is worth keeping written down.
//
// It fed off `noteSnapshot(fromCache:)` calls from the listeners the app ALREADY runs, on the
// reasoning that a new listener would be a read per reconnect for a label. **But a Firestore
// listener does not deliver metadata-only changes unless it was created with
// `includeMetadataChanges: true`.** Those listeners use the default. So the app heard "from cache"
// during launch and then NEVER heard "from the server", because when the server confirms data that
// has not changed, no callback is delivered at all. On a quiet chat list nothing could ever clear
// the label.
//
// ⚠️ THE SIGNAL HAS TO BE ONE THAT REPORTS THE CONNECTION, not one that reports data. This now
// watches a single document with `includeMetadataChanges: true`, which is the documented way to be
// told when Firestore's view of the server changes. It is one document, it is the user's own, and
// the app is signed in to it anyway — the cost is a listener, not a read per reconnect.
//
// ⚠️ `noteSnapshot(fromCache:)` IS KEPT and the existing callers still feed it. It can only ever
// produce good news now (a server snapshot proves reachability), and good news needs no metadata
// change to be true.
//
// ⚠️ AND IT NEVER SAYS "CONNECTING" ON THE FIRST FRAME. A cold launch legitimately serves from cache
// for a moment, and a header that flashes "Connecting" every time the app opens is noise that
// teaches people to ignore it. `settle` is how long cache-only has to persist before it is worth
// saying out loud; below that the title simply stays the title.
@MainActor
@Observable
final class ConnectionStatus {
    static let shared = ConnectionStatus()

    enum State: Equatable {
        /// The ordinary case: say nothing, the screen shows its own title.
        case online
        /// No route off the device. The phone is in a tunnel, or aeroplane mode is on.
        case waitingForNetwork
        /// There is a route, but what we are being served is still coming off disk.
        case connecting

        /// What the header draws beside its spinner. `nil` means draw the title instead.
        var label: String? {
            switch self {
            case .online: return nil
            case .waitingForNetwork: return "Waiting for network"
            case .connecting: return "Connecting"
            }
        }
    }

    private(set) var state: State = .online

    /// Every change of `state` goes through here: the header's "Connecting" / "Waiting for
    /// network" title then fades in and out (0.25 s) instead of replacing "Chats" in one frame. An
    /// unchanged value writes nothing, so the many "still online" answers repaint no header.
    private func setState(_ new: State) {
        guard new != state else { return }
        if animatesChanges {
            withAnimation(.easeInOut(duration: 0.25)) { state = new }
        } else {
            state = new
        }
    }

    /// False until the app has first become active. A cold launch with no network sets
    /// "Waiting for network" before its first frame is up: that is part of the first frame, drawn
    /// at once, not a change to fade in. `ConnectionTitleLabel` reads it for its own fade too.
    @ObservationIgnored private(set) var animatesChanges = false

    /// Is there a route off this device at all. `SessionRecovery` reads it so an outage is not
    /// mistaken for a stuck stream.
    var routeUp: Bool { hasRoute }

    /// How long the server has to stay silent before the label appears. Long enough that a cold
    /// launch and an ordinary hiccup pass unremarked, short enough to be useful on a bad line.
    private static let settle: TimeInterval = 2.5

    private let monitor = NWPathMonitor()
    private var hasRoute = true          // optimistic until the first path update, as `NetworkState` is
    private var lastServerAnswer = Date()
    private var pending: Task<Void, Never>?
    private var probe: ListenerRegistration?
    private var probeUid: String?
    private var authHandle: AuthStateDidChangeListenerHandle?

    // ⛔ THE STALL WATCHDOG — owner, 2026-10-08 investigation, bug 8: this header showed
    // "Connecting" forever and never asked for a recovery, so a stuck connection looked like a slow
    // one until a restart. Every `tickEvery` it checks, while the app is active and the network path
    // is up, whether the server has gone `stallAfter` without answering AND something is actually
    // waiting on it (the probe read is hanging, or writes are still unconfirmed). A quiet, healthy
    // app has none of those, so it costs nothing there. `SessionRecovery.noteStall` rate-limits, so
    // calling it every tick is safe.
    // Round 2, 2026-10-08: the "Connecting" label by itself no longer counts. It is a guess from a
    // quiet cache, and on its own it fired a reset every minute through a whole outage.
    private static let stallAfter: TimeInterval = 20
    private static let tickEvery: TimeInterval = 5
    // NO IDLE TICKING (perf audit 2026-11-11, E4). The watchdog used to wake every 5 s for as long as
    // the app was in front, and start a pending-writes wait each time, on an app where nothing was
    // happening. The reference app keeps no idle timer of this kind: it waits on its update stream and
    // checks its state when something happens (back in front, a reconnect, a gap). So the watchdog now
    // runs only while there is something it could judge: for `busyWindow` after the app comes to the
    // front, a route comes up, a recovery or a client swap, or any snapshot or local write (Firestore's
    // snapshots-in-sync event, which a send raises at once even on a dead stream); and for as long as a
    // read or a pending-writes wait it started is still out. Then it stops until the next such event.
    private static let busyWindow: TimeInterval = 60

    // ⛔ THE KEEPALIVE — owner, 2026-10-08, round 2. A stream can go dead without an error and without
    // anything waiting on it, so nothing above would ever notice. The reference app pings its socket;
    // this does the Firestore version: while the app is active, the path is up and someone is signed
    // in, one small server read of the probe's own document after `heartbeatQuiet` of silence. An answer ends
    // any stall episode; no answer in `heartbeatTimeout` (or code 14 / 4) is a stall; a refusal goes
    // to SessionRecovery as one. Paused in the background.
    // E4, 2026-11-11: was one read every 30 s of quiet, about 120 an hour on an idle screen. Now only
    // after `heartbeatQuiet` of silence, and the moments that matter are asked at once instead: back in
    // front (`becameActive`), a route change (`armSettle`), and a push that arrives while the app is
    // open but no listener has heard anything (`pushArrived`), which is the reference app's own cue that
    // its stream is behind.
    private static let heartbeatQuiet: TimeInterval = 300
    private static let heartbeatTimeout: TimeInterval = 15
    private var heartbeatLoop: Task<Void, Never>?
    private var heartbeatStarted: Date?
    private var heartbeatGen = 0
    private var watchdog: Task<Void, Never>?
    private var watchdogBusyUntil = Date.distantPast
    private var inSync: ListenerRegistration?
    private var observers: [NSObjectProtocol] = []
    private var routeUpSince = Date()
    private var activeSince = Date()
    private var recoveredAt = Date.distantPast
    /// Each listener attached gets a number, so a late error from a replaced one is ignored.
    private var probeGen = 0
    /// The server read in `settleExpired`, while it is in flight. One at a time.
    private var probeReadStarted: Date?
    private var probeReadGen = 0
    /// `waitForPendingWrites` in flight. It returns at once when nothing is waiting.
    private var writesWaitStarted: Date?
    private var writesWaitGen = 0

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.routeChanged(up) }
        }
        monitor.start(queue: DispatchQueue(label: "ConnectionStatus"))
        // The probe follows the signed-in account, and stops with it: a listener left on the previous
        // user's document is both a leak and a permission error waiting to happen.
        authHandle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            let uid = user?.uid
            Task { @MainActor in
                // Signed out: the next account starts with clean recovery counters.
                if uid == nil { SessionRecovery.reset() }
                self?.watch(uid: uid)
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: SessionRecovery.recovered, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.afterRecovery() }
            })
        // 2026-10-20 (owner): the Firestore client froze and `FirestoreHub` swapped in a fresh one.
        observers.append(center.addObserver(
            forName: FirestoreHub.swapped, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.afterSwap() }
            })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameActive() }
            })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopHeartbeat() }
            })
        if UIApplication.shared.applicationState != .background { startHeartbeat() }
        if UIApplication.shared.applicationState == .active { animatesChanges = true }
        listenInSync()
        armWatchdog()
    }

    /// Any snapshot or local write anywhere in the app wakes the watchdog for `busyWindow`. A quiet app
    /// raises none, so nothing ticks.
    private func listenInSync() {
        inSync?.remove()
        inSync = FirestoreHub.db.addSnapshotsInSyncListener { [weak self] in
            Task { @MainActor in self?.armWatchdog() }
        }
    }

    private var watchdogNeeded: Bool {
        Date() < watchdogBusyUntil || probeReadStarted != nil || heartbeatStarted != nil
            || writesWaitStarted != nil
    }

    /// Start the 5 s watchdog, or keep it running for another `busyWindow`.
    private func armWatchdog() {
        watchdogBusyUntil = Date().addingTimeInterval(Self.busyWindow)
        guard watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.tickEvery))
                guard let self else { return }
                // A pending-writes wait from the last tick that is still out means writes are waiting,
                // so this stays on until they land or the stall is called.
                guard self.watchdogNeeded else { self.watchdog = nil; return }
                self.watchdogTick()
            }
        }
    }

    /// 2026-10-08: after any recovery the probe is attached again whether or not it looked dead
    /// (cheap: cache first, then the server), and the watchdog gives the new connection its 20s.
    /// The first server snapshot of the new listener puts the header back to `.online` through
    /// `noteSnapshot`.
    private func afterRecovery() {
        recoveredAt = Date()
        armWatchdog()
        probeReadStarted = nil
        probeReadGen += 1
        guard let uid = probeUid else { return }
        watch(uid: uid, force: true)
    }

    /// 2026-10-20 (owner): after `FirestoreHub.swapped`. The probe belongs to the stuck client: it is
    /// let go off the main thread (`FirestoreHub.drop`) and attached on the fresh one. The reads and the
    /// pending-writes wait still marked in flight were asked of the stuck client and never answer;
    /// left set, the watchdog would call the fresh client stalled 20s later. All of them start over,
    /// and the new connection gets its 20s, as after a recovery.
    private func afterSwap() {
        recoveredAt = Date()
        probeReadStarted = nil
        probeReadGen += 1
        heartbeatStarted = nil
        heartbeatGen += 1
        writesWaitStarted = nil
        writesWaitGen += 1
        FirestoreHub.drop([probe, inSync])
        probe = nil
        inSync = nil
        listenInSync()
        armWatchdog()
        guard let uid = probeUid else { return }
        watch(uid: uid, force: true)
    }

    /// Back on screen: a probe that died in the background is attached again, and a server that has
    /// been quiet for a minute is asked once, so a stall that began off screen is noticed.
    private func becameActive() {
        animatesChanges = true
        activeSince = Date()
        armWatchdog()
        startHeartbeat()
        if let uid = probeUid, probe == nil { watch(uid: uid, force: true) }
        if Date().timeIntervalSince(lastServerAnswer) > 60 { armSettle() }
    }

    private func watchdogTick() {
        guard hasRoute, probeUid != nil, Auth.auth().currentUser != nil,
              UIApplication.shared.applicationState == .active else { return }
        checkPendingWrites()
        let now = Date()
        let since = max(lastServerAnswer, routeUpSince, activeSince, recoveredAt)
        guard now.timeIntervalSince(since) >= Self.stallAfter else { return }
        let readHung = [probeReadStarted, heartbeatStarted].contains { started in
            started.map { now.timeIntervalSince($0) >= Self.stallAfter } ?? false
        }
        let writesHung = writesWaitStarted.map {
            now.timeIntervalSince(max($0, routeUpSince, recoveredAt)) >= Self.stallAfter
        } ?? false
        guard readHung || writesHung else { return }
        SessionRecovery.noteStall("connection watchdog")
    }

    /// Any proof that the server is answering: the clock restarts, the header clears, and
    /// SessionRecovery closes its stall episode.
    private func serverAnswered() {
        lastServerAnswer = Date()
        retryDelay = Self.settle   // 2026-09-24 fix-all #216
        if hasRoute { setState(.online) }
        SessionRecovery.noteServerAnswered()
    }

    private func startHeartbeat() {
        guard heartbeatLoop == nil else { return }
        heartbeatLoop = Task { [weak self] in
            while !Task.isCancelled {
                // Sleep until the silence would reach `heartbeatQuiet`, not on a fixed beat: any
                // server answer in between pushes the next read back.
                guard let quietFor = self.map({ Date().timeIntervalSince($0.lastServerAnswer) }) else { return }
                try? await Task.sleep(for: .seconds(max(30, Self.heartbeatQuiet - quietFor)))
                guard !Task.isCancelled, let self else { return }
                self.heartbeat()
            }
        }
    }

    /// A push for this account arrived while the app is open. If no listener has heard from the server
    /// within a few seconds of it, the stream may be behind: ask the server once, now, instead of
    /// waiting out `heartbeatQuiet`.
    func pushArrived() {
        let at = Date()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.lastServerAnswer < at else { return }
            self.heartbeat(minQuiet: 0)
        }
    }

    private func stopHeartbeat() {
        heartbeatLoop?.cancel()
        heartbeatLoop = nil
        heartbeatStarted = nil
        heartbeatGen += 1   // a read still in flight reports nothing
    }

    /// One server read of the probe's document, with its own 15s limit. One at a time.
    private func heartbeat(minQuiet: TimeInterval = ConnectionStatus.heartbeatQuiet) {
        guard hasRoute, let uid = probeUid, Auth.auth().currentUser != nil,
              UIApplication.shared.applicationState == .active, heartbeatStarted == nil else { return }
        // The server answered something recently (a listener snapshot, a read): the stream is alive,
        // and a keepalive read would only cost money.
        guard Date().timeIntervalSince(lastServerAnswer) >= minQuiet else { return }
        heartbeatGen += 1
        let gen = heartbeatGen
        heartbeatStarted = Date()
        armWatchdog()   // it judges a read that hangs
        Task { [weak self] in
            do {
                _ = try await FirestoreHub.db.collection("users").document(uid)
                    .getDocument(source: .server)
                guard let self, self.heartbeatGen == gen else { return }
                self.heartbeatStarted = nil
                self.serverAnswered()
            } catch {
                guard let self, self.heartbeatGen == gen else { return }
                self.heartbeatStarted = nil
                // 14 / 4 become a stall inside noteRefusal; 7 / 16 a refusal; anything else is ignored.
                SessionRecovery.noteRefusal(error, "heartbeat")
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.heartbeatTimeout))
            guard let self, self.heartbeatGen == gen, self.heartbeatStarted != nil else { return }
            self.heartbeatStarted = nil
            self.heartbeatGen += 1   // the late answer, if it ever comes, is ignored
            // A slow read on a line whose listeners are still answering is not a stall (check,
            // 2026-10-08: this reset the network every ~45s on a slow but working connection).
            guard Date().timeIntervalSince(self.lastServerAnswer) >= Self.stallAfter else { return }
            debugLog("[Recovery] heartbeat: no server answer in \(Int(Self.heartbeatTimeout))s")
            DiagLog.add("heartbeat: no server answer in \(Int(Self.heartbeatTimeout))s")
            SessionRecovery.noteStall("heartbeat")
        }
    }

    /// Writes that sit unconfirmed while the path is up are the clearest sign of a stuck stream: the
    /// message "looks sent" from the phone's copy and the server never hears of it.
    private func checkPendingWrites() {
        guard writesWaitStarted == nil else { return }
        writesWaitGen += 1
        let gen = writesWaitGen
        writesWaitStarted = Date()
        Task { [weak self] in
            try? await FirestoreHub.db.waitForPendingWrites()
            guard let self, self.writesWaitGen == gen else { return }
            self.writesWaitStarted = nil
        }
    }

    /// ⛔ THE ONE LISTENER THAT CAN ACTUALLY ANSWER THE QUESTION. `includeMetadataChanges: true` is
    /// the whole point of it: without that flag Firestore stays silent when the only thing that
    /// changed is whether the answer came from the server, which is precisely what this needs to
    /// know. That silence is the 747 bug.
    ///
    /// ⚠️ THE DOCUMENT IS THE USER'S OWN, so it needs no rule of its own and costs one listener on
    /// something the app is already entitled to read.
    ///
    /// ⛔ IT USED TO DIE SILENTLY — owner, 2026-10-08. An error ended the listener, the handle was
    /// kept, and the same-uid guard below returned early forever, so the one signal this header
    /// trusts was gone until a restart. An error now drops the handle and reports it; `recovered` and
    /// coming back to the app attach it again (`force`, or no live handle).
    private func watch(uid: String?, force: Bool = false) {
        guard force || uid != probeUid || (uid != nil && probe == nil) else { return }
        probe?.remove()
        probe = nil
        probeUid = uid
        probeGen += 1
        guard let uid else { return }
        if DiagUpload.allowed { DiagLog.uploadIfPending(uid: uid) }   // test builds only (release audit 2026-11-10)
        ConnectionDiag.start(uid: uid)   // the most active accounts only (owner 2026-10-24)
        let gen = probeGen
        probe = FirestoreHub.db.collection("users").document(uid)
            .addSnapshotListener(includeMetadataChanges: true) { [weak self] snap, error in
                if let snap {
                    let meta = snap.metadata
                    Task { @MainActor in
                        self?.noteSnapshot(fromCache: meta.isFromCache, pendingWrites: meta.hasPendingWrites)
                    }
                    return
                }
                Task { @MainActor in self?.probeDied(error, gen: gen) }
            }
    }

    private func probeDied(_ error: Error?, gen: Int) {
        guard gen == probeGen else { return }   // a listener already replaced
        probe?.remove()
        probe = nil
        debugLog("[Recovery] connection probe listener ended:", error.map { "\($0)" } ?? "no error")
        SessionRecovery.noteRefusal(error, "connection probe")
    }

    /// Called by the snapshot listeners the app already runs — one line each, where they already read
    /// `metadata.isFromCache`.
    ///
    /// ⚠️ A SERVER ANSWER IS PROOF AND A CACHED ONE IS NOT. Firestore serves cache for reasons that
    /// have nothing to do with the network (a query it can answer locally, a pending write), so a
    /// cached snapshot only ever starts the clock; it never itself declares us disconnected.
    ///
    /// ⛔ AND A SNAPSHOT CARRYING MY OWN UNCONFIRMED WRITE IS NOT ONE EITHER — owner, 2026-10-13, 7th
    /// "dead until relaunch" report. Firestore shows a local write at once, and on a query it still
    /// believes is current that snapshot says `isFromCache == false`. So every message sent into a dead
    /// connection reset the silence clock, and the watchdog, the heartbeat and the stall episode all
    /// stood down while nothing was reaching the server.
    func noteSnapshot(fromCache: Bool, pendingWrites: Bool = false) {
        guard !fromCache else { armSettle(); return }
        guard !pendingWrites else { armWatchdog(); return }
        pending?.cancel(); pending = nil
        serverAnswered()
    }

    private func routeChanged(_ up: Bool) {
        hasRoute = up
        if !up {
            // No route is knowable immediately and needs no settling period — there is nothing to
            // wait for and saying so at once is the honest thing.
            pending?.cancel(); pending = nil
            setState(.waitingForNetwork)
            return
        }
        // The route came back. Whether the SERVER is reachable is a separate question, and the next
        // snapshot answers it; until then this is exactly the "connecting" case.
        routeUpSince = Date()   // the watchdog gives a new path its 20s before judging it
        armWatchdog()
        if state == .waitingForNetwork { setState(.connecting) }
        armSettle()
    }

    /// Start (or restart) the quiet period after which cache-only becomes something we say out loud.
    private func armSettle() {
        guard hasRoute, pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.settle))
            guard !Task.isCancelled else { return }
            await self?.settleExpired()
        }
    }

    /// ⛔ SILENCE IS NOT EVIDENCE OF A BROKEN CONNECTION — his report, 2026-09-23: "connection says
    /// connecting sometimes even if i have good internet", on a chat list that had plainly loaded.
    ///
    /// ⚠️ THIS IS THE 747 MISTAKE REACHED FROM THE OTHER END, and it is worth naming because the
    /// fix for 747 is what made it reachable. `routeChanged` calls `armSettle()` on EVERY route-up,
    /// and `NWPathMonitor` reports a path change for things that are not outages at all — an
    /// interface coming or going, a wifi roam, waking from a lock. So a healthy phone arms this
    /// timer, and 2.5 seconds later the old code declared "Connecting" **purely because no snapshot
    /// had arrived in that window**. On an app that synced five minutes ago and is sitting on a
    /// quiet document, no snapshot is ever going to arrive, because there is nothing to send. The
    /// label then stayed up until something unrelated happened to talk to the server.
    ///
    /// The old code did test `lastServerAnswer`, which reads like a guard and is not one: on a quiet
    /// app that value is ALWAYS older than the settle. It only ever caught a snapshot that raced the
    /// timer.
    ///
    /// ⚠️ SO IT ASKS INSTEAD OF ASSUMING. One `source: .server` read of the document the probe is
    /// already watching. It answers the actual question — can we reach the server right now — rather
    /// than inferring it from a quiet listener. Offline, Firestore fails this immediately and
    /// locally without a network attempt, so the cost of being wrong is nothing; online, it costs
    /// one small read on a path blip, which is the honest price of not lying on the header.
    ///
    /// ⚠️ RECOVERY IS STILL THE LISTENER'S JOB, not a poll. The probe carries
    /// `includeMetadataChanges: true`, so when a real connection returns Firestore delivers a
    /// metadata change and `noteSnapshot` puts the state back to `.online`. Nothing here re-arms.
    private func settleExpired() async {
        guard hasRoute else { return }
        pending = nil
        // A server answer may have landed while the timer slept, and `noteSnapshot` would have
        // cancelled us — but a cancellation that loses the race must not leave a stale label.
        guard Date().timeIntervalSince(lastServerAnswer) >= Self.settle else { return }
        // No probe means no account signed in yet, and nothing to ask. Say nothing rather than
        // announcing a connection problem that is really just a launch in progress.
        guard let uid = probeUid else { return }
        // One read in flight at a time. A read that hangs is the watchdog's to notice.
        guard probeReadStarted == nil else { return }
        probeReadGen += 1
        let gen = probeReadGen
        probeReadStarted = Date()
        armWatchdog()   // it judges a read that hangs
        do {
            _ = try await FirestoreHub.db.collection("users").document(uid)
                .getDocument(source: .server)
            if gen == probeReadGen { probeReadStarted = nil }
            serverAnswered()
        } catch {
            if gen == probeReadGen { probeReadStarted = nil }
            if hasRoute {
                setState(.connecting)
                scheduleRetry()
                // 2026-10-08 investigation, bug 8: a refusal or "unavailable" here used to show
                // "Connecting" and nothing else. SessionRecovery ignores every other code.
                SessionRecovery.noteRefusal(error, "connection probe read")
            }
        }
    }

    /// 2026-09-24 fix-all #216: a failed probe used to set "Connecting" and arm nothing, so the
    /// header stayed on it until some other listener happened to hear from the server, which on a
    /// quiet account could be never. It now probes again with a doubling wait (2.5s, 5s, 10s, 20s,
    /// then every 30s) until one answers; any server answer resets the wait.
    private var retryDelay: TimeInterval = ConnectionStatus.settle
    private func scheduleRetry() {
        guard hasRoute, pending == nil else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.settleExpired()
        }
    }
}

// ⛔ THE HEADER'S OWN LABEL — his screenshot: a small spinner, then the word, centred where the
// title sits.
//
// ⛔ ONE SIZE UNDER THE TITLE, SO IT FITS IN THE MIDDLE (owner 2026-10-28, "that text no centre").
// At `.headline` (17 pt) "Waiting for network" plus the arc was ~163 pt, and the Chats bar (Edit on
// the left, filter + compose on the right) has ~156 pt of centred room, so the system pushed it
// left. `.subheadline` semibold (15 pt) keeps the title's weight and fits centred.
//
// ⛔ CENTRED ON THE SCREEN, NOT ON THE SLOT (owner 2026-11-14, ringed screenshot). The Chats bar
// has one circle on the left and two on the right, so the system's principal slot is centred
// between them and sits ~26 pt left of the screen's middle. The label now measures its slot and
// shifts itself to the screen's centre, and narrows (the text shrinks) so the shift never runs
// it into the right-hand buttons. On a symmetric bar the shift is zero.
/// Where the header's left button ends and its right buttons begin, in window points (owner
/// 2026-11-19: "put the text in the centre between the left and right buttons"). Written by those
/// buttons' own geometry; the label never changes them, so there is no layout loop.
@Observable @MainActor final class HeaderEdges {
    var leadingMaxX: CGFloat = 0
    var trailingMinX: CGFloat = 0
    var known: Bool { leadingMaxX > 0 && trailingMinX > leadingMaxX }
}

extension View {
    /// Reports this header button's edge into `edges` (`.leading`: its right edge; `.trailing`: its left).
    func headerEdge(_ edges: HeaderEdges, leading: Bool) -> some View {
        onGeometryChange(for: CGFloat.self) { proxy in
            let r = proxy.frame(in: .global)
            return (leading ? r.maxX : r.minX).rounded()
        } action: { x in
            if leading { if edges.leadingMaxX != x { edges.leadingMaxX = x } }
            else if edges.trailingMinX != x { edges.trailingMinX = x }
        }
    }
}

struct ConnectionTitleLabel: View {
    let text: String
    /// The Chats header's buttons, when it reports them: the label centres between them.
    var edges: HeaderEdges? = nil
    @State private var slot: CGRect = .zero

    /// The reference app's title: 17 pt semibold (`.headline`), its spinner beside it.
    private static let font = Font.headline

    /// How far right the label moves, and how wide it may be once it has moved.
    private var placement: (shift: CGFloat, width: CGFloat?) {
        guard slot.width > 0 else { return (0, nil) }
        // ⛔ BETWEEN THE BUTTONS (owner 2026-11-19, the Chats header with one button on the left and
        // two on the right: the words sat to the left). The middle of the gap between the left
        // button and the right ones, and the whole gap (less 8 pt each side) to fit in.
        if let e = edges, e.known {
            let mid = (e.leadingMaxX + e.trailingMinX) / 2
            let room = e.trailingMinX - e.leadingMaxX - 16
            if room > 40 { return ((mid - slot.midX).rounded(), room) }
        }
        let mid = AppWindow.bounds.width / 2
        let shift = mid - slot.midX
        // Room either side of the screen's centre inside the slot; the label gets twice the smaller.
        let half = min(mid - slot.minX, slot.maxX - mid)
        // ⛔ NEVER SQUEEZED TO ONE LETTER (owner 2026-11-19, "W…" offline with three buttons on the
        // right). Centring on the screen is a nicety: when the room it leaves cannot hold the words
        // even at the smallest scale, the label stays in its slot and takes all of it instead.
        let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .headline).pointSize, weight: .semibold)
        let need = (text as NSString).size(withAttributes: [.font: font]).width * 0.7 + 19
        guard half > 0, half * 2 >= need else { return (0, nil) }
        return (shift, half * 2)
    }

    // ⛔ NEVER LET THE MEASUREMENT CHANGE THE SIZE (2026-11-18, owner's offline freeze, build 1221,
    // two 0x8BADF00D watchdog kills with the main thread in bar layout). The 11-14 version put the
    // measured width on the label itself, so the label resized, the bar re-laid its principal slot,
    // the slot moved, the label measured again, and so on forever while offline. Now the slot's size
    // comes from a hidden copy of the text only; the visible label sits in an overlay (no layout
    // effect) and only its offset and clamp follow the measurement. Measured x/width are rounded
    // and y is dropped, so sub-point jitter and large-title scrolling cannot re-trigger it either.
    var body: some View {
        let p = placement
        Text(text)
            .font(Self.font)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.leading, 21)   // the arc (15) + spacing (6), so the slot asks for the same room
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                label
                    // Never animated, not even inside the state change's own transaction
                    // (`ConnectionStatus.setState`): a new text moves the label at once, it never
                    // slides across the bar.
                    .animation(nil) { $0.frame(maxWidth: p.width).offset(x: p.shift) }
                    // Not drawn until the slot is measured, so the words never show at the slot's
                    // own position and then jump sideways to the centre; they fade in once placed.
                    // Only the opacity animates here, never the offset. No fade before the app is
                    // first up (a cold launch offline draws the words with its first frame).
                    .animation(ConnectionStatus.shared.animatesChanges ? Animation.easeOut(duration: 0.2) : nil) {
                        $0.opacity(slot.width > 0 ? 1 : 0)
                    }
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                let r = proxy.frame(in: .global)
                return CGRect(x: r.minX.rounded(), y: 0, width: r.width.rounded(), height: 0)
            } action: { new in
                if new != slot { slot = new }
            }
    }

    private var label: some View {
        HStack(spacing: 6) {
            // owner 2026-10-27: our own turning arc instead of the system's ticking spinner.
            BusyArc(size: 15, lineWidth: 2.2, color: .secondary)
            Text(text)
                .font(Self.font)
                .foregroundStyle(.primary)
                .lineLimit(1)
                // Never cut to "Waiting for netwo…" (owner 2026-10-28): shrink a little to fit the
                // slot between the bar's buttons instead.
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
        }
        // Announced as one phrase; the spinner is decoration and has nothing to say on its own.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// 2026-09-24 fix-all #173: the connection state on EVERY tab's header, not only Chats. Same rule
/// as the Chats header: a `.principal` item replaces the title, so it is added only while there
/// is something to say, and an ordinary header is untouched. Apply it inside the tab's
/// NavigationStack, on the root screen. Decision: a tab whose principal slot already holds a
/// control (the Calls All/Missed pill) gives it up while the status shows, the way the Chats
/// title does; the filter is back the moment the connection is.
/// `suppressed`: the screen's own title owns the slot right now (Select mode's "N Selected", as on
/// the Chats header, or a full-screen photo).
struct ConnectionTitleToolbar: ViewModifier {
    var suppressed = false
    func body(content: Content) -> some View {
        content.toolbar {
            if !suppressed, let status = ConnectionStatus.shared.state.label {
                ToolbarItem(placement: .principal) { ConnectionTitleLabel(text: status) }
            }
        }
    }
}

extension View {
    /// See `ConnectionTitleToolbar`.
    func connectionTitle(suppressed: Bool = false) -> some View {
        modifier(ConnectionTitleToolbar(suppressed: suppressed))
    }
}
