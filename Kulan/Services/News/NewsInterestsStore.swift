import Foundation
import Observation
import FirebaseAuth

/// `interests.json`.
struct NewsInterestsSnapshot: Codable, Equatable {
    static let version = 1
    static let name = "interests.json"

    var v: Int = NewsInterestsSnapshot.version
    var answer: NewsInterestsAnswer
    /// `answer.excluded` is this phone's change the server does not have yet (2026-12-03); nil in
    /// copies written before it (= in step).
    var excludedDirty: Bool? = nil
}

/// For you interest chips (newsfeed SPEC 6.4, 5.6). Fetched once a launch (the disk copy shows
/// first). A chip toggle shows at once and the whole selection is saved 1.0 s after the last toggle;
/// a failed save goes back to the saved selection; CATEGORY_ID_INVALID refetches the list. After a
/// save, an empty For you refreshes. The block is never drawn while `ready` is false or the list is
/// empty (`showsBlock`).
@MainActor @Observable final class NewsInterestsStore {
    static let shared = NewsInterestsStore()
    static let saveDelay: Double = 1.0
    /// With this many interests picked the server stops sending the block (SPEC 7.3); a block already
    /// on the list goes at the next batch (never while the chips are being tapped).
    static let enough = 3

    var categories: [NewsCategory] = []
    var selected: [Int] = []
    /// The For you topic chips in the server's order (2026-12-03); empty until the server sends them.
    var topics: [NewsTopic] = []
    /// FILTER TOPICS WITH MANY (owner 2026-12-03): the topics turned off (unticked on the sheet). The
    /// server keeps them for the account and leaves their posts out of For you. A change shows on the
    /// sheet at once, goes to disk at once, and is sent when the sheet closes (`saveExcluded`); one the
    /// server has not taken stays marked (`excludedDirty`) and is sent again at the next fetch.
    var excluded: [NewsTopicKey] = []
    /// The block is never drawn while false or while `categories` is empty.
    var ready = false
    var isLoading = false

    /// The interests block may be drawn.
    var showsBlock: Bool { ready && !categories.isEmpty }

    @ObservationIgnored private var uid: String?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var fetched = false
    /// The selection the server has.
    @ObservationIgnored private var saved: [Int] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveGen = 0
    /// The answer's `v`, kept for the disk copy.
    @ObservationIgnored private var listV = 0
    /// `excluded` holds a change the server has not taken yet.
    @ObservationIgnored private(set) var excludedDirty = false
    /// The list the server is known to hold; nil = not known (a disk copy with an unsent change).
    @ObservationIgnored private var serverExcluded: [NewsTopicKey]? = nil
    /// The `excluded` send running now; the next one waits for it.
    @ObservationIgnored private var excludedSave: Task<Bool, Never>?
    @ObservationIgnored private var excludedToken = 0

    func load() {
        guard NewsFeature.isOn, let me = Auth.auth().currentUser?.uid else { return }
        if uid != me {
            reset()
            uid = me
            let ep = epoch
            Task { @MainActor [weak self] in
                let snap = await NewsDisk.load(NewsInterestsSnapshot.self, name: NewsInterestsSnapshot.name, uid: me)
                guard let self, self.epoch == ep, self.uid == me, let snap, snap.v == NewsInterestsSnapshot.version,
                      self.categories.isEmpty else { return }
                // A tick changed meanwhile (the sheet open before the copy was read) stays.
                let local = self.excludedDirty ? self.excluded : nil
                self.apply(snap.answer)
                if let local {
                    self.excluded = local
                    self.excludedDirty = true
                    self.serverExcluded = nil
                } else if snap.excludedDirty == true {
                    self.excludedDirty = true
                    self.serverExcluded = nil
                }
            }
        }
        guard !fetched, !isLoading else { return }
        fetch()
    }

    /// The server's INTERESTS_MAX (functions-groups lib/news/state.js).
    static let maxSelected = 16

    func isSelected(_ id: Int) -> Bool { selected.contains(id) }

    func toggle(_ id: Int) {
        guard uid != nil, categories.contains(where: { $0.id == id }) else { return }
        if let i = selected.firstIndex(of: id) {
            selected.remove(at: i)
        } else {
            // The server refuses more than INTERESTS_MAX (16) picks: a 17th tap does nothing.
            guard selected.count < NewsInterestsStore.maxSelected else { return }
            selected.append(id)
        }
        saveGen += 1
        let gen = saveGen
        let ep = epoch
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NewsInterestsStore.saveDelay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.epoch == ep, self.saveGen == gen else { return }
            await self.save(gen: gen)
        }
    }

    func reset() {
        epoch += 1
        saveTask?.cancel()
        saveTask = nil
        uid = nil
        fetched = false
        saved = []
        categories = []
        selected = []
        topics = []
        excluded = []
        excludedDirty = false
        serverExcluded = nil
        excludedSave = nil
        listV = 0
        ready = false
        isLoading = false
    }

    // MARK: Filter Topics (2026-12-03)

    /// A tick on the Filter Topics sheet: shows at once and goes to disk; sent when the sheet closes.
    func setExcluded(_ keys: [NewsTopicKey]) {
        guard let me = uid, keys != excluded else { return }
        excluded = keys
        // Off and on again = what the server has: nothing to send, no restart.
        excludedDirty = serverExcluded.map { keys != $0 } ?? true
        persist(me)
    }

    /// Sends the topics turned off when this phone has a change the server lacks (one send at a
    /// time; a change made while one runs goes in the next). True when the server took a new list, so
    /// the caller starts For you over; false when there was nothing to send or it failed (the change
    /// stays marked and goes again at the next fetch or close).
    @discardableResult func saveExcluded() async -> Bool {
        while let running = excludedSave { _ = await running.value }
        guard let me = uid, excludedDirty else { return false }
        excludedToken += 1
        let tok = excludedToken
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            let ok = await self.sendExcluded(me)
            if self.excludedToken == tok { self.excludedSave = nil }
            return ok
        }
        excludedSave = task
        return await task.value
    }

    private func sendExcluded(_ me: String) async -> Bool {
        let ep = epoch
        var took = false
        while excludedDirty, epoch == ep, uid == me {
            let sent = excluded
            // An answer without `excluded` is a server that does not keep the list yet: not taken.
            guard let answer = try? await NewsAPI.interests(set: nil, exclude: sent),
                  epoch == ep, uid == me, answer.excluded != nil else { break }
            took = true
            if let t = answer.topics { topics = t }
            serverExcluded = sent
            excludedDirty = excluded != sent
            persist(me)
        }
        return took
    }

    // MARK: Private

    private func apply(_ a: NewsInterestsAnswer) {
        let known = Set(a.list.map(\.id))
        listV = a.v
        categories = a.list
        saved = a.selected.filter { known.contains($0) }
        selected = saved
        ready = a.ready
        topics = a.topics ?? []
        excluded = a.excluded ?? []
        excludedDirty = false
        serverExcluded = excluded
        NewsForYouStore.shared.interestsChanged()
    }

    /// The disk copy of what this phone holds now (the saved interests, the topics turned off).
    private func persist(_ me: String) {
        let a = NewsInterestsAnswer(v: listV, list: categories, selected: saved, ready: ready, topics: topics,
                                    excluded: excluded)
        NewsDisk.save(NewsInterestsSnapshot(answer: a, excludedDirty: excludedDirty), name: NewsInterestsSnapshot.name, uid: me)
    }

    private func fetch() {
        guard let me = uid else { return }
        isLoading = true
        let ep = epoch
        Task { @MainActor [weak self] in
            var answer: NewsInterestsAnswer? = nil
            do { answer = try await NewsAPI.interests(set: nil) } catch {}
            guard let self, self.epoch == ep, self.uid == me else { return }
            self.isLoading = false
            guard let answer else { return }
            self.fetched = true
            // A toggle waiting to be saved keeps what the user picked.
            let pending = self.saveTask != nil ? self.selected : nil
            // Topics turned off here and not yet taken by the server win over its list, and go again.
            let localExcluded = self.excludedDirty ? self.excluded : nil
            self.apply(answer)
            if let pending { self.selected = pending.filter { id in answer.list.contains { $0.id == id } } }
            if let localExcluded {
                self.excluded = localExcluded
                self.excludedDirty = localExcluded != self.serverExcluded
            }
            // The server's own hidden channels, so the Hidden Channels page can unhide them here too.
            if let hidden = answer.hidden { NewsForYouStore.shared.seedServerHidden(hidden) }
            var copy = answer
            copy.excluded = self.excluded
            NewsDisk.save(NewsInterestsSnapshot(answer: copy, excludedDirty: self.excludedDirty),
                          name: NewsInterestsSnapshot.name, uid: me)
            // A change an earlier send lost goes again; the pages served after it follow it (the
            // rows on screen stay, no restart under the reader).
            if self.excludedDirty {
                Task { @MainActor [weak self] in _ = await self?.saveExcluded() }
            }
        }
    }

    private func save(gen: Int) async {
        guard let me = uid else { return }
        let ep = epoch
        let pick = selected
        do {
            let answer = try await NewsAPI.interests(set: pick)
            guard epoch == ep, uid == me else { return }
            if saveGen == gen { saveTask = nil }
            saved = pick
            listV = answer.v
            categories = answer.list.isEmpty ? categories : answer.list
            ready = answer.ready
            if let t = answer.topics { topics = t }
            NewsForYouStore.shared.interestsChanged()
            // The topics turned off ride along in the same copy (never lost by an interests save).
            persist(me)
            if NewsForYouStore.shared.postCount == 0 {
                _ = await NewsForYouStore.shared.refresh(reason: .open)
            }
        } catch {
            guard epoch == ep, uid == me else { return }
            if saveGen == gen {
                saveTask = nil
                selected = saved
            }
            if NewsError(error).isCategoryInvalid {
                fetched = false
                fetch()
            }
        }
    }
}
