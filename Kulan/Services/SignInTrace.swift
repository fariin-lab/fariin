import Foundation

/// ⛔ THE "SIGNING IN…" SCREEN HAS A TIME LIMIT — owner 2026-11-29 (build 1277): tapping his saved
/// account left the black "Signing In…" page up for many minutes. The server answered the one-tap
/// sign-in in 3.3 s (resumeDeviceSession, 18:42:53 UTC) and the next try, after a relaunch, signed
/// in within 5 s (18:53:37 -> lastLoginAt 18:53:42). So the wait was most likely on the phone: the
/// screen awaited the callable's answer and Firebase's custom-token exchange with no limit of its
/// own (the log had no sign-in lines to say which one).
///
/// Now every sign-in step on that screen is timed into the diag log (`SIGNIN#`, with ms), and the
/// screen waits at most a few seconds past what a working connection needs. The step itself is never
/// cancelled: if it lands late, `late` gets its answer and the app goes in from there (a late
/// sign-in still opens the app; a late refusal only shows its text).
enum SignInTrace {
    static func ms(_ since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1000) }

    static func log(_ line: String) { DiagLog.add("SIGNIN# \(line)") }

    /// When the waiting starts. A step that first shows a sheet (Apple's or Google's own page) starts
    /// the clock only once the person has answered it: their own time never counts.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var startedAt: Date?
        init(started: Bool) { if started { startedAt = Date() } }
        func start() {
            lock.lock(); defer { lock.unlock() }
            if startedAt == nil { startedAt = Date() }
        }
        /// Seconds since `start`, nil while the person is still on the sheet.
        var elapsed: Double? {
            lock.lock(); defer { lock.unlock() }
            return startedAt.map { Date().timeIntervalSince($0) }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
        var isDone: Bool {
            lock.lock(); defer { lock.unlock() }
            return done
        }
    }

    /// A step that outlived the screen's wait and is still running (it may yet sign in). A new tap
    /// in that time would start a second sign-in next to it, so the screen asks for a moment
    /// instead. Forgotten after `lateWindow` seconds, so a step that never answers blocks nothing.
    private static let lateLock = NSLock()
    private static var lateSince: Date?
    private static let lateWindow: Double = 90

    static var lateStepRunning: Bool {
        lateLock.lock(); defer { lateLock.unlock() }
        guard let since = lateSince else { return false }
        return Date().timeIntervalSince(since) < lateWindow
    }

    private static func setLate(_ on: Bool) {
        lateLock.lock(); defer { lateLock.unlock() }
        lateSince = on ? Date() : nil
    }

    /// Waits for `op` until `limit` seconds have passed on `clock`. nil = the limit came first: the
    /// screen goes on, `op` keeps running, and its answer is handed to `late` on the main actor.
    static func wait<T>(_ step: String, limit: Double, clock: Clock,
                        _ op: @escaping () async -> T,
                        late: @escaping @MainActor (T) -> Void) async -> T? {
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            Task {
                let value = await op()
                if once.claim() {
                    cont.resume(returning: value)
                } else {
                    setLate(false)
                    log("\(step) answered late, after the screen let go")
                    await late(value)
                }
            }
            Task {
                // Also ends when the step answered first (a sheet cancelled before the clock started
                // would otherwise leave this loop ticking for good).
                while !once.isDone {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if let e = clock.elapsed, e >= limit { break }
                }
                if once.claim() {
                    setLate(true)
                    log("\(step) no answer in \(Int(limit))s, screen let go (step still running)")
                    cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: The route() that follows a sign-in

    private static var routeMark: Date?

    /// Set just before the sign-in screen hands over to RootView.route(), so that one route() logs
    /// its steps too (an ordinary launch does not).
    static func markRoute() {
        lateLock.lock(); defer { lateLock.unlock() }
        routeMark = Date()
    }

    /// The mark, taken once. A mark older than a minute belongs to no route that is starting now.
    static func takeRouteMark() -> Date? {
        lateLock.lock(); defer { lateLock.unlock() }
        defer { routeMark = nil }
        guard let mark = routeMark, Date().timeIntervalSince(mark) < 60 else { return nil }
        return mark
    }
}
