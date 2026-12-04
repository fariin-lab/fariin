import Foundation
import FirebaseFirestore

// ⛔ THE STICKER SWITCHES — video stickers, owner 2026-12-01 (vsticker SPEC 1.3 `config/stickers`, 3.1).
//
// One document, `config/stickers` (signed-in read, written only by the admin panel):
//   { host: "<sticker host name>", flags: { createVideo, publish, popular, search, strips } }
// Every flag is OFF until the panel turns it on, and each one can be turned off again without an app
// update (SPEC 10 #25):
//   • createVideo off: the maker offers photos only (no Videos album, no videos in Recents).
//     `createVideoUsers` (uids, missing = none) turns it on for those accounts only while the switch
//     is off: the owner's test door (owner 2026-12-03, "still not seeing the video folder");
//   • publish off: a sticker the server picked for the owner's Popular queue is not sent (SPEC 17:
//     there is no user "Share to Popular"; only owner-approved stickers show in Popular);
//   • popular off: no Popular icon tab ("Don't show in Popular" stays while `publish` is on);
//   • search off: the sticker search field searches my own stickers only;
//   • strips off: grids play through the stream engine (cap 8), not the strip engine (step 2b).
// Applied LIVE (they only open or close doors), and kept on disk so the first frame after a launch
// already knows them. `host` names where library and public sticker files are served from; nil = the
// server has not named one yet, and nothing is uploaded to the library (sends use the old path).
final class StickerConfig {
    static let shared = StickerConfig()
    private init() { state = Self.loadSaved() }

    struct Flags: Equatable, Codable {
        var createVideo = false
        /// Accounts that get `createVideo` while it is off for everyone. Optional so a copy saved
        /// on disk by an older build still decodes.
        var createVideoUsers: [String]? = nil
        var publish = false
        var popular = false
        var search = false
        var strips = false
    }

    private struct Saved: Codable, Equatable {
        var host: String?
        var flags = Flags()
    }

    /// Posted on main when the host or a flag changed.
    static let changed = Notification.Name("kulan.stickerConfigChanged")

    private static let storeKey = "stickerConfig.v1"
    private let lock = NSLock()
    private var state: Saved
    private var listener: ListenerRegistration?
    private var swapObserver: NSObjectProtocol?

    // MARK: Reads (any thread)

    var flags: Flags { lock.withLock { state.flags } }
    /// The sticker host ("stk.example.com"), nil until the server names one.
    var host: String? { lock.withLock { state.host } }

    // MARK: Listener

    /// Started with the other config listeners (RootView). A missing document or an error leaves the
    /// saved values alone.
    func start() {
        stop()
        watchSwaps()
        listener = FirestoreHub.db.collection("config").document("stickers")
            .addSnapshotListener { [weak self] snap, _ in
                guard let self, let snap, snap.exists, let d = snap.data() else { return }
                self.apply(d)
            }
    }

    func stop() { listener?.remove(); listener = nil }

    private func apply(_ d: [String: Any]) {
        var next = Saved()
        if let h = d["host"] as? String { next.host = Self.cleanHost(h) }
        let f = d["flags"] as? [String: Any] ?? [:]
        next.flags.createVideo = f["createVideo"] as? Bool ?? false
        let testers = ((f["createVideoUsers"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
        next.flags.createVideoUsers = testers.isEmpty ? nil : testers
        next.flags.publish = f["publish"] as? Bool ?? false
        next.flags.popular = f["popular"] as? Bool ?? false
        next.flags.search = f["search"] as? Bool ?? false
        next.flags.strips = f["strips"] as? Bool ?? false
        let changed: Bool = lock.withLock {
            guard state != next else { return false }
            state = next
            return true
        }
        guard changed else { return }
        if let data = try? JSONEncoder().encode(next) { UserDefaults.standard.set(data, forKey: Self.storeKey) }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    /// A bare host name only (no scheme, path, port or user part); anything else is refused.
    static func cleanHost(_ raw: String) -> String? {
        let h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !h.isEmpty, h.count <= 253,
              h.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
              h.contains("."), !h.hasPrefix("."), !h.hasSuffix(".") else { return nil }
        return h
    }

    private static func loadSaved() -> Saved {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let s = try? JSONDecoder().decode(Saved.self, from: data) else { return Saved() }
        return s
    }

    /// After `FirestoreHub.swap` the listener belongs to the stuck client: attach again on the new one.
    private func watchSwaps() {
        guard swapObserver == nil else { return }
        swapObserver = NotificationCenter.default.addObserver(
            forName: FirestoreHub.swapped, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.listener != nil else { return }
            FirestoreHub.drop([self.listener])
            self.listener = nil
            self.start()
        }
    }
}

/// The doors of the new sticker surfaces, one place (feature flag for every new screen and path).
enum StickerFeatures {
    /// ⛔ THE PANEL'S STICKER MAKER ROWS (owner 2026-12-04, Controls > "Sticker maker: photos" /
    /// "Sticker maker: videos", the same Off / everyone / some people drawer as News). Photos: no
    /// rule = on, as before the switch existed.
    static var createPhoto: Bool { FeatureRollout.ruleForMe(.stickerPhoto) ?? true }
    /// Either kind may be made: the maker opens at all.
    static var createAny: Bool { createPhoto || createVideo }

    /// The maker may pick a video. A panel rule (`stickerVideo`) decides when there is one;
    /// otherwise on for everyone, or for the accounts in `createVideoUsers`.
    static var createVideo: Bool {
        if let rule = FeatureRollout.ruleForMe(.stickerVideo) { return rule }
        let f = StickerConfig.shared.flags
        if f.createVideo { return true }
        guard let users = f.createVideoUsers, !users.isEmpty else { return false }
        let me = ChatService.uid
        return !me.isEmpty && users.contains(me)
    }
    /// A picked sticker's copy may go to the owner's approval queue (SPEC 17; the server still decides).
    static var publish: Bool { FeatureRollout.ruleForMe(.stickerPublish) ?? StickerConfig.shared.flags.publish }
    /// The Popular tab in the sticker keyboard.
    static var popular: Bool { FeatureRollout.ruleForMe(.stickerPopular) ?? StickerConfig.shared.flags.popular }
    /// The server half of sticker search (my own stickers are always searchable).
    static var search: Bool { FeatureRollout.ruleForMe(.stickerSearch) ?? StickerConfig.shared.flags.search }
    /// Grids on the strip engine (step 2b). Off = stream engine for grids, max 8.
    static var strips: Bool { StickerConfig.shared.flags.strips }
    /// Stickers I make are kept in the server library (seal once, send without upload). Needs the host.
    static var library: Bool { StickerConfig.shared.host != nil }
}
