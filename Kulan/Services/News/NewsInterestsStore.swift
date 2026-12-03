import Foundation
import Observation
import FirebaseAuth

/// `interests.json`.
struct NewsInterestsSnapshot: Codable, Equatable {
    static let version = 1
    static let name = "interests.json"

    var v: Int = NewsInterestsSnapshot.version
    var answer: NewsInterestsAnswer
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
                self.apply(snap.answer)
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
        ready = false
        isLoading = false
    }

    // MARK: Private

    private func apply(_ a: NewsInterestsAnswer) {
        let known = Set(a.list.map(\.id))
        categories = a.list
        saved = a.selected.filter { known.contains($0) }
        selected = saved
        ready = a.ready
        topics = a.topics ?? []
        NewsForYouStore.shared.interestsChanged()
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
            self.apply(answer)
            if let pending { self.selected = pending.filter { id in answer.list.contains { $0.id == id } } }
            // The server's own hidden channels, so the Hidden Channels page can unhide them here too.
            if let hidden = answer.hidden { NewsForYouStore.shared.seedServerHidden(hidden) }
            NewsDisk.save(NewsInterestsSnapshot(answer: answer), name: NewsInterestsSnapshot.name, uid: me)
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
            categories = answer.list.isEmpty ? categories : answer.list
            ready = answer.ready
            if let t = answer.topics { topics = t }
            NewsForYouStore.shared.interestsChanged()
            NewsDisk.save(NewsInterestsSnapshot(answer: NewsInterestsAnswer(v: answer.v, list: categories,
                                                                            selected: pick, ready: ready,
                                                                            topics: topics)),
                          name: NewsInterestsSnapshot.name, uid: me)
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
