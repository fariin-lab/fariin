import Foundation
import FirebaseFirestore
import Observation

/// FEATURE SWITCHES THE OWNER FLIPS FROM THE ADMIN PANEL (admin.fariin.com → Feature controls),
/// 2026-10-12. One document, `config/features`, written only by the adminApi function (the rules let
/// signed-in phones read it and nobody write it). Each key is a Bool.
///
/// How a switch resolves: the value from the server if it has one, otherwise the default this build
/// ships with (the old `static let`). Two kinds of switch, the owner's rule:
///   • finished features may go ON or OFF from the panel;
///   • unfinished ones (groups, group calls, call links, two-step) may only be turned OFF. A remote
///     `true` is ignored for them, so a half-built feature can never be switched on by accident; a
///     future build that ships one ON can still be killed from the panel.
///
/// WHEN IT APPLIES: the next time the app opens. The listener saves what the server says; the switches
/// read a snapshot taken once per launch. Changing a feature's doors under a screen that is already
/// drawn (a tab disappearing mid-scroll) is worse than waiting for the next open, and a snapshot is
/// also what lets these be read from any thread without a lock.
final class RemoteFeatures {
    static let shared = RemoteFeatures()
    private init() {}

    private static let storeKey = "remoteFeatures.v1"

    /// What the server said, as of the last launch. Read once; never changes while the app runs.
    private static let snapshot: [String: Bool] = {
        (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: Bool]) ?? [:]
    }()

    /// A finished feature: the server's value wins either way.
    /// 2026-11-13 flags: ConfigClient's launch snapshot (getAppConfig) first; this doc's snapshot is
    /// the fallback for an old server or a notReady reply.
    static func value(_ key: String, default shipped: Bool) -> Bool {
        ConfigClient.switchValue(key) ?? snapshot[key] ?? shipped
    }

    /// An unfinished feature: the server can only take it away.
    static func offOnly(_ key: String, default shipped: Bool) -> Bool {
        shipped && (ConfigClient.switchValue(key) ?? snapshot[key]) != false
    }

    private var listener: ListenerRegistration?

    /// Started with AppLimits. An error or a missing document leaves the saved values alone, the same
    /// rule AppLimits follows: a dropped listener is not a reason to undo the owner's last choice.
    func start() {
        stop()
        watchSwaps()
        // ⛔ SERVER ANSWERS ONLY, NEVER THE DISK CACHE (owner 2026-12-03: "sometimes I see the old
        // Stories page, then after some seconds News appears"). The first snapshot of a listener is
        // the client's cached copy of this doc, and that copy can be DAYS old: after a FirestoreHub
        // swap the server's updates land in the fresh client's cache, not the default one, and the
        // fresh client's own cache ("kulan-fresh-1", reused by name every launch) holds whatever it
        // saw at its last swap. That old copy had no `newsFeedUsers`, so it switched News off (and
        // wrote "off" to UserDefaults) until the server's copy arrived and switched it back on.
        // UserDefaults already holds the last SERVER answer from the first frame, so a cached
        // snapshot can only be the same or older: skip it. `includeMetadataChanges` so the server's
        // "nothing changed" confirmation (cache -> server, same data) still reaches us and applies.
        listener = FirestoreHub.db.collection("config").document("features")
            .addSnapshotListener(includeMetadataChanges: true) { snap, _ in
                guard let snap, snap.exists, !snap.metadata.isFromCache,
                      !snap.metadata.hasPendingWrites else { return }
                var out: [String: Bool] = [:]
                for (k, v) in snap.data() ?? [:] { if let b = v as? Bool { out[k] = b } }
                UserDefaults.standard.set(out, forKey: Self.storeKey)
                let cloud = MemberCloudSetting(snap.data()?["memberCloud"])
                UserDefaults.standard.set(cloud.stored, forKey: MemberCloudSetting.storeKey)
                let badges = NewBadges.parse(snap.data()?["newBadges"])
                UserDefaults.standard.set(badges, forKey: NewBadges.storeKey)
                let emoji = UploadedEmoji.parse(snap.data()?["customEmoji"])
                UserDefaults.standard.set(UploadedEmoji.stored(emoji), forKey: UploadedEmoji.storeKey)
                UploadedEmoji.set(emoji)
                NotifEmojiStills.refresh()   // banner stills: a new upload drawn, a removed one dropped
                // Built-in custom emoji the admin panel hid (owner 2026-11-06): left out of the picker.
                let hidden = Set((snap.data()?["customEmojiHidden"] as? [String]) ?? [])
                UserDefaults.standard.set(Array(hidden), forKey: "remoteFeatures.customEmojiHidden.v1")
                // The emoji each custom emoji stands for (owner 2026-11-30, the composer's suggestion
                // strip): `customEmojiAlt` {key: emoji}, plus an `emoji` on an uploaded entry.
                let alt = EmojiSuggest.parseAlt(map: snap.data()?["customEmojiAlt"], uploaded: snap.data()?["customEmoji"])
                UserDefaults.standard.set(alt, forKey: EmojiSuggest.altStoreKey)
                // Built-in wallpapers and bubble styles the admin panel hid: left out of the pickers only.
                let wpHidden = Set((snap.data()?["wallpapersHidden"] as? [String]) ?? [])
                UserDefaults.standard.set(Array(wpHidden), forKey: "remoteFeatures.wallpapersHidden.v1")
                let bsHidden = Set((snap.data()?["bubblesHidden"] as? [String]) ?? [])
                UserDefaults.standard.set(Array(bsHidden), forKey: "remoteFeatures.bubblesHidden.v1")
                // The chat list card (owner 2026-11-13): applied live like newBadges. Kept as plain
                // values only, so a malformed entry can never reach UserDefaults.
                let cards = ChatCard.parse(snap.data()?["chatCards"])
                UserDefaults.standard.set(cards.map(\.stored), forKey: ChatCard.storeKey)
                // Channels whose hidden-address links open without the "Open This Link?" question
                // (owner 2026-11-18, admin panel). Channel ids only; anything else is dropped.
                let trusted = Set(((snap.data()?["trustedLinkChannels"] as? [Any]) ?? []).compactMap { $0 as? String })
                UserDefaults.standard.set(Array(trusted), forKey: "remoteFeatures.trustedLinkChannels.v1")
                // Channels that get the article writer before `articles` is on for everyone (owner
                // 2026-12-01, SPEC.md 0.1-12): channel ids only; anything else is dropped.
                let artChannels = Set(((snap.data()?["articlesChannels"] as? [Any]) ?? []).compactMap { $0 as? String })
                UserDefaults.standard.set(Array(artChannels), forKey: "remoteFeatures.articlesChannels.v1")
                // The News feed testers (owner 2026-12-02, newsfeed SPEC 2): uids only, anything else
                // dropped; missing or not a list = nobody. `newsFeedOff: true` turns it off for everyone.
                let newsUsers = Set(((snap.data()?["newsFeedUsers"] as? [Any]) ?? []).compactMap { $0 as? String })
                let newsOff = (snap.data()?["newsFeedOff"] as? Bool) == true
                UserDefaults.standard.set(Array(newsUsers), forKey: "remoteFeatures.newsFeedUsers.v1")
                UserDefaults.standard.set(newsOff, forKey: "remoteFeatures.newsFeedOff.v1")
                // Feature rollouts (owner 2026-12-03, FeatureRollout.swift). Plain values only reach
                // UserDefaults; a malformed entry is dropped by the parse.
                let rollout = FeatureRollout.parse(snap.data()?["rollout"])
                UserDefaults.standard.set(FeatureRollout.stored(rollout), forKey: FeatureRollout.storeKey)
                DispatchQueue.main.async {
                    LiveFeatures.shared.values = out
                    LiveFeatures.shared.memberCloud = cloud
                    LiveFeatures.shared.newBadges = badges
                    if LiveFeatures.shared.customEmoji != emoji { LiveFeatures.shared.customEmoji = emoji }
                    if LiveFeatures.shared.customEmojiHidden != hidden { LiveFeatures.shared.customEmojiHidden = hidden }
                    if LiveFeatures.shared.customEmojiAlt != alt { LiveFeatures.shared.customEmojiAlt = alt }
                    if LiveFeatures.shared.wallpapersHidden != wpHidden { LiveFeatures.shared.wallpapersHidden = wpHidden }
                    if LiveFeatures.shared.bubblesHidden != bsHidden { LiveFeatures.shared.bubblesHidden = bsHidden }
                    if LiveFeatures.shared.chatCards != cards { LiveFeatures.shared.chatCards = cards }
                    if LiveFeatures.shared.trustedLinkChannels != trusted { LiveFeatures.shared.trustedLinkChannels = trusted }
                    if LiveFeatures.shared.articlesChannels != artChannels { LiveFeatures.shared.articlesChannels = artChannels }
                    // News-only follows leave or rejoin Chats with the flag (newsfeed SPEC 6.8, M37): the
                    // chat list and the live slots follow it now, not at the next snapshot.
                    let newsWasOn = ChannelFollows.shared.newsSplitOn
                    if LiveFeatures.shared.newsFeedUsers != newsUsers { LiveFeatures.shared.newsFeedUsers = newsUsers }
                    if LiveFeatures.shared.newsFeedOff != newsOff { LiveFeatures.shared.newsFeedOff = newsOff }
                    if LiveFeatures.shared.rollout != rollout { LiveFeatures.shared.rollout = rollout }
                    if ChannelFollows.shared.newsSplitOn != newsWasOn { ChannelFollows.shared.newsGateChanged() }
                }
            }
    }

    func stop() { listener?.remove(); listener = nil }

    /// 2026-10-20 (owner): after `FirestoreHub.swap` the listener belongs to the stuck client. Let go
    /// of it off-main and attach again on the fresh one. Added once, on the first `start()`.
    private var swapObserver: NSObjectProtocol?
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

/// ⛔ THE SWITCHES THAT APPLY AT ONCE — owner 2026-10-18 ("Create new groups" from the admin panel,
/// "without a new build", while the app is open). The snapshot above is deliberately once per launch;
/// a switch that only closes a door (a button that should not be offered) is safe to change under a
/// drawn screen, so those read this live copy instead. `@Observable`: a view reading a value redraws
/// when the panel flips it. Starts from what was saved last time.
@Observable final class LiveFeatures {
    static let shared = LiveFeatures()
    var values: [String: Bool] =
        (UserDefaults.standard.dictionary(forKey: "remoteFeatures.v1") as? [String: Bool]) ?? [:]
    /// The group page's member cloud (not a Bool, so it lives beside `values`).
    var memberCloud = MemberCloudSetting(UserDefaults.standard.dictionary(forKey: MemberCloudSetting.storeKey))
    /// Spots wearing "New", spot id -> end time in ms (see `NewBadges`).
    var newBadges: [String: Double] = NewBadges.parse(UserDefaults.standard.dictionary(forKey: NewBadges.storeKey))
    /// Custom emoji uploaded in the admin panel (see `UploadedEmoji`), in the panel's order.
    var customEmoji: [UploadedEmoji.Item] = UploadedEmoji.parse(UserDefaults.standard.array(forKey: UploadedEmoji.storeKey))
    /// Built-in custom emoji hidden in the admin panel ("ce_N"); the picker leaves them out.
    var customEmojiHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remoteFeatures.customEmojiHidden.v1") ?? [])
    /// The emoji each custom emoji stands for, key -> emoji(s) (owner 2026-11-30, `EmojiSuggest`).
    var customEmojiAlt: [String: String] =
        (UserDefaults.standard.dictionary(forKey: EmojiSuggest.altStoreKey) as? [String: String]) ?? [:]
    /// Built-in wallpaper ids (gradient and animated) hidden in the admin panel; pickers leave them out.
    var wallpapersHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remoteFeatures.wallpapersHidden.v1") ?? [])
    /// Bubble style ids hidden in the admin panel; pickers leave them out.
    var bubblesHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remoteFeatures.bubblesHidden.v1") ?? [])
    /// The panel's chat list cards (owner 2026-11-13), in the panel's order; see `ChatCard`.
    var chatCards: [ChatCard] = ChatCard.parse(UserDefaults.standard.array(forKey: ChatCard.storeKey))
    /// Channels the panel trusts (owner 2026-11-18): a hidden-address link in a post of one of these
    /// opens without the "Open This Link?" question. Every other chat keeps the question.
    var trustedLinkChannels: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remoteFeatures.trustedLinkChannels.v1") ?? [])
    /// Channels the panel lets write articles while `articles` is off for everyone (owner
    /// 2026-12-01, `config/features.articlesChannels`); see `ArticleFeature.writerOn`.
    var articlesChannels: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remoteFeatures.articlesChannels.v1") ?? [])
    /// Accounts that see the News feed in the Stories page (owner 2026-12-02,
    /// `config/features.newsFeedUsers`, uids); see `NewsFeature.isOn`. Empty = nobody.
    var newsFeedUsers: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "remoteFeatures.newsFeedUsers.v1") ?? [])
    /// The News kill switch (`config/features.newsFeedOff`): true = off for everyone, testers too.
    var newsFeedOff: Bool = UserDefaults.standard.bool(forKey: "remoteFeatures.newsFeedOff.v1")
    /// The panel's feature rollouts (owner 2026-12-03, `config/features.rollout`), key -> rule; see
    /// `FeatureRollout`. A feature without a rule here falls back to its older switch.
    var rollout: [String: RolloutRule] =
        FeatureRollout.parse(UserDefaults.standard.dictionary(forKey: FeatureRollout.storeKey))
    /// My own Plus, copied from `PlusStore.isPlus` so the rollout's Plus filter can be read off the
    /// main actor (ChannelFollows asks from any thread).
    var myPlus = false
    /// Bumped when MyCountry's device-location answer changes, so views asking a country rule redraw.
    var deviceCountryTick = 0
    /// The live switches as getAppConfig resolved them for this account (2026-11-13 flags); set by
    /// ConfigClient. Read through `bool(_:)`, which falls back to `values` (config/features).
    var config: [String: Bool] = ConfigClient.shared.liveBools()
    func bool(_ key: String) -> Bool? { config[key] ?? values[key] }
    private init() {}
}

/// ⛔ THE "NEW" BADGE ON A SETTINGS ROW — owner 2026-11-06, set from the admin panel; on any spot in
/// `NewBadgeSpots` since 2026-11-07: `config/features.newBadges = { "<spot id>": <end time, ms> }`. A row shows the badge while the
/// end time is still ahead. Opening the row does NOT remove it (owner's word): it leaves only when an
/// admin removes it or the end time passes. Applies live (LiveFeatures).
enum NewBadges {
    static let storeKey = "remoteFeatures.newBadges.v1"

    /// The Settings page's own rows, key -> title: `SettingsRowLabel` (and the settings search)
    /// finds a row's badge by its title. Every other spot names its id (`.newBadge`, see
    /// `NewBadgeSpots`, the catalog the panel offers).
    static let rows: [String: String] = [
        "subscriptions": "Subscriptions", "account": "Account", "devices": "Devices",
        "notifications": "Notifications", "appearance": "Appearance", "chats": "Chats",
        "stories": "Stories", "privacy": "Privacy & Security", "storage": "Storage and Data",
        "invite": "Invite Friends", "safety": "Safety", "help": "Help & About",
        "myProfile": "My Profile",
    ]
    private static let keyByTitle: [String: String] =
        Dictionary(uniqueKeysWithValues: rows.map { ($0.value, $0.key) })

    static func key(forTitle title: String) -> String? { keyByTitle[title] }

    /// Anything that is not a positive number, or not a spot in the catalog, is ignored.
    static func parse(_ raw: Any?) -> [String: Double] {
        guard let d = raw as? [String: Any] else { return [:] }
        var out: [String: Double] = [:]
        for (k, v) in d {
            if let n = v as? NSNumber, n.doubleValue > 0, NewBadgeSpots.all[k] != nil { out[k] = n.doubleValue }
        }
        return out
    }

    /// The end time of this row's badge, or nil. Read from a view, so it redraws when the panel
    /// changes it; the view compares it with the clock itself (see SettingsRowLabel).
    @MainActor static func until(_ key: String) -> Double? { LiveFeatures.shared.newBadges[key] }
}

/// THE GROUP PAGE'S BUBBLE CLOUD (owner 2026-10-19, admin panel): `config/features.memberCloud` =
/// `{ mode: "off" | "all" | "groups", groups: [conversationId] }`. Missing or anything unexpected
/// reads as off. Only shows or hides a card, so it applies live.
struct MemberCloudSetting: Equatable {
    static let storeKey = "remoteFeatures.memberCloud.v1"

    enum Mode: String { case off, all, groups }
    let mode: Mode
    let groups: Set<String>

    init(_ raw: Any?) {
        let d = raw as? [String: Any]
        let m = (d?["mode"] as? String).flatMap(Mode.init(rawValue:)) ?? .off
        let g = (d?["groups"] as? [Any])?.compactMap { $0 as? String } ?? []
        mode = m
        groups = Set(g)
    }

    func isOn(for cid: String) -> Bool {
        switch mode {
        case .off: return false
        case .all: return true
        case .groups: return groups.contains(cid)
        }
    }

    /// The shape saved for the next launch (plist types only).
    var stored: [String: Any] { ["mode": mode.rawValue, "groups": Array(groups)] }
}
