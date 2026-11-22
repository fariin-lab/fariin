import Foundation
import FirebaseFunctions

/// FARIIN PLUS: STORY REWATCH (feature `storyRewatch`, owner 2026-11-19).
///
/// On my own story's viewers sheet, a person who came back to it shows a small ↻ chip with how many
/// times. The counting is the server's: every repeat view receipt is counted there (functions-admin
/// `plusRewatchCount`, server-only `plusRewatch/{storyId}/v/{viewer}`), for everyone, and nothing
/// about it is readable by any app. Only the story's author, while Plus is visible to them and the
/// feature is "on", gets the numbers back from `plusStoryRewatch({storyId})`. Everyone else never
/// asks, and a server that says no answers as if the feature did not exist.
///
/// Memory only, per story, asked again at most every 20 seconds while the sheet stays open.
@MainActor
enum PlusRewatch {
    /// storyId -> (when asked, viewer uid -> repeat views).
    private static var store: [String: (at: Date, counts: [String: Int])] = [:]
    private static var inFlight: Set<String> = []
    /// Callers waiting for a story's ask to SETTLE (answered, failed or no longer wanted), each told
    /// once. The viewers sheet holds its list for this so the chips land with the rows (owner
    /// 2026-11-21: they still popped in after the rows).
    private static var settleWaiters: [String: [SettleWaiter]] = [:]

    @MainActor private final class SettleWaiter {
        private var cont: CheckedContinuation<Void, Never>?
        init(_ c: CheckedContinuation<Void, Never>) { cont = c }
        func fire() { cont?.resume(); cont = nil }
    }
    /// Everyone who asked while a call for that story was already running. All of them hear the
    /// answer, not only the first asker (the panel asks from init, then again when its list lands).
    private static var waiting: [String: [@MainActor ([String: Int]) -> Void]] = [:]

    /// Should the chips be drawn (and asked for) on this account at all.
    static var shows: Bool {
        PlusStore.shared.visible && PlusStore.shared.state("storyRewatch") == .on
    }

    /// OFFICIAL STORIES (owner 2026-11-22): the "Fariin" story's viewers list shows the same chips,
    /// keyed "official-<id>" (OfficialStoryViews.rawId). Official stories have no author and are not
    /// a Plus feature: an admin holding 'send' (the people who see that list) gets the numbers from
    /// `officialStoryRewatch({id})`, named viewers only.
    static func showsFor(_ storyId: String) -> Bool {
        OfficialStoryViews.rawId(storyId) != nil ? AdminStore.shared.can(.send) : shows
    }

    /// The numbers already in hand for a story ([:] when none or the feature is not on). Falls back
    /// to the last answer kept on this phone, so a reopened sheet draws the chips at once and the
    /// server's answer only corrects them (owner 2026-11-20: they appeared late).
    static func counts(_ storyId: String) -> [String: Int] {
        guard showsFor(storyId) else { return [:] }
        if let held = store[storyId]?.counts { return held }
        return disk()[storyId] ?? [:]
    }

    private static func diskKey() -> String? {
        guard let me = AuthService.shared.uid, !me.isEmpty else { return nil }
        return "plusRewatch.v1." + me
    }
    private static func disk() -> [String: [String: Int]] {
        guard let k = diskKey() else { return [:] }
        return (UserDefaults.standard.dictionary(forKey: k) as? [String: [String: Int]]) ?? [:]
    }
    /// Keeps the newest 30 stories' numbers (stories last a day or two; this stays tiny).
    private static func save(_ storyId: String, _ counts: [String: Int]) {
        guard let k = diskKey() else { return }
        var d = disk()
        d[storyId] = counts
        var order = (UserDefaults.standard.stringArray(forKey: k + ".order") ?? []).filter { $0 != storyId }
        order.append(storyId)
        while order.count > 30 { d[order.removeFirst()] = nil }
        UserDefaults.standard.set(d, forKey: k)
        UserDefaults.standard.set(order, forKey: k + ".order")
    }

    /// When my own story has no numbers in hand yet (none this sitting, none saved on this phone)
    /// and its ask is running, returns once that ask settles, or after `limit` seconds at most (a
    /// callable offline can hang for a minute; the list must not wait behind that). Everything else
    /// returns at once: numbers in hand draw with the rows and the answer only corrects them, and
    /// somebody else's story has no numbers to wait for. Starts no ask and adds no wait of its own.
    static func settle(_ storyId: String, limit: TimeInterval) async {
        guard shows, store[storyId] == nil, disk()[storyId] == nil, inFlight.contains(storyId),
              StoriesRepository.shared.mine?.stories.contains(where: { $0.id == storyId }) == true
        else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let w = SettleWaiter(c)
            settleWaiters[storyId, default: []].append(w)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
                w.fire()
            }
        }
    }

    private static func fireSettled(_ storyId: String) {
        let ws = settleWaiters[storyId] ?? []
        settleWaiters[storyId] = nil
        for w in ws { w.fire() }
    }

    /// Asks the server for a story's numbers, unless asked within the last 20 seconds. `done` runs on
    /// the main actor with the new numbers, only when they changed.
    static func refresh(_ storyId: String, done: @escaping @MainActor ([String: Int]) -> Void) {
        guard showsFor(storyId), !storyId.isEmpty, !storyId.contains("/"),
              let me = AuthService.shared.uid, !me.isEmpty else { return }
        if let held = store[storyId], Date().timeIntervalSince(held.at) < 20 { return }
        guard !inFlight.contains(storyId) else {
            waiting[storyId, default: []].append(done)
            return
        }
        inFlight.insert(storyId)
        waiting[storyId] = [done]
        Task { @MainActor in
            defer {
                inFlight.remove(storyId)
                waiting[storyId] = nil
                fireSettled(storyId)
            }
            let official = OfficialStoryViews.rawId(storyId)
            let r = try? await Functions.functions(region: "me-central1")
                .httpsCallable(official != nil ? "officialStoryRewatch" : "plusStoryRewatch")
                .call(official.map { ["id": $0] } ?? ["storyId": storyId])
            // Another account by now, or the feature went away: show nothing.
            guard AuthService.shared.uid == me, showsFor(storyId) else { return }
            let old = store[storyId]?.counts
            // No answer (offline, an error): keep what is held, and wait the same 20 seconds before
            // asking again, so a sheet whose list keeps moving does not ask on every change. Nothing
            // held yet means the copy on this phone, never an empty answer that would hide it.
            guard let d = r?.data as? [String: Any] else {
                store[storyId] = (Date(), old ?? disk()[storyId] ?? [:])
                return
            }
            var next: [String: Int] = [:]
            if (d["state"] as? String) == "on" {
                for (uid, v) in (d["counts"] as? [String: Any]) ?? [:] {
                    if let n = (v as? NSNumber)?.intValue, n > 0 { next[uid] = n }
                }
            }
            store[storyId] = (Date(), next)
            save(storyId, next)
            if old != next || old == nil {
                for cb in waiting[storyId] ?? [] { cb(next) }
            }
        }
    }

    /// Sign-out or account switch.
    static func clear() {
        if let k = diskKey() {
            UserDefaults.standard.removeObject(forKey: k)
            UserDefaults.standard.removeObject(forKey: k + ".order")
        }
        store = [:]
        inFlight = []
        waiting = [:]
        for (_, ws) in settleWaiters { for w in ws { w.fire() } }
        settleWaiters = [:]
    }
}
