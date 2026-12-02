import Foundation
import UIKit
import Observation
import FirebaseAuth
import FirebaseFirestore
import FirebaseStorage
import FirebaseFunctions

/// My profile + lookups for other users. The header avatar reads `me` (loaded
/// once at launch) — native TabView keeps it mounted, so no re-fetch/blink.
@Observable
final class ProfileStore {
    static let shared = ProfileStore()
    private init() {
        // 2026-09-28: back in after a refusal (see `SessionRecovery`). Idempotent while the privacy
        // listener is alive; attaches a fresh one if the refusal killed it.
        NotificationCenter.default.addObserver(forName: SessionRecovery.recovered, object: nil, queue: .main) { _ in
            ProfileStore.shared.startPrivacySync()
            Task { await ProfileStore.shared.refetchFailed() }   // 2026-10-08
        }
        // Owner, 2026-10-08: the network coming back also re-reads profiles whose read failed.
        NotificationCenter.default.addObserver(forName: .networkCameBack, object: nil, queue: .main) { _ in
            Task { await ProfileStore.shared.refetchFailed() }
        }
        // 2026-10-20 (owner): the Firestore client froze and `FirestoreHub` swapped in a fresh one. The
        // privacy listener belongs to the stuck client even when it looks alive: let it go off the
        // main thread and attach again on the new client.
        NotificationCenter.default.addObserver(forName: FirestoreHub.swapped, object: nil, queue: .main) { _ in
            let store = ProfileStore.shared
            guard store.privacyListener != nil else { return }
            FirestoreHub.drop([store.privacyListener])
            store.privacyListener = nil
            store.startPrivacySync()
            Task { await store.refetchFailed() }
        }
    }

    private var db: Firestore { FirestoreHub.db }
    var me: UserProfile?
    /// A photo change that is on screen but not yet on the server. Nothing blocks on it; it exists so
    /// a screen can say so if it wants to, and so two changes cannot overlap unnoticed.
    var photoUploading = false
    private var photoJobs = 0
    private var photoChain: Task<Void, Never>?
    /// Set when an optimistic photo change had to be put back. Cleared when the next one starts.
    var photoError: String?

    func loadMine() async {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        // Offline: fetch() returns nil after the server-timeout — keep the cached
        // profile instead of wiping `me` (which would bounce the user to onboarding).
        let fresh = await fetch(uid)
        // Still the same account? (audit, 2026-09-24) Boot runs this in a background Task nobody
        // cancels; signing out and into another account during that read would publish the OLD
        // account's profile as `me` and import its privacy switches into the new one's defaults.
        guard Auth.auth().currentUser?.uid == uid else { return }
        // Owner, 2026-10-08: refetchFailed calls this from a task group, so `me` is set on the main actor.
        await MainActor.run { self.me = fresh ?? self.me }
        Self.adoptServerPrivacy(me?.privacy)
        startPrivacySync()   // 2026-09-24 decision D11: keep them in step with my other devices
        // 2026-09-24 fix-all #136: a photo change the app was killed in the middle of is finished
        // now, through the same optimistic path, so it shows at once and uploads again.
        if me != nil, let pending = PendingProfilePhoto.load(uid: uid) {
            await MainActor.run {
                guard !self.photoUploading, Auth.auth().currentUser?.uid == uid else { return }
                self.setPhotoLocallyThenUpload(circle: pending.circle, poster: pending.poster)
            }
        }
        // 2026-09-25 photo privacy: a photo still published as a public download link moves to a
        // private name once, on this account's first launch of this build. The server then retires
        // the old link's token (see `onProfilePhotoChanged`), so the link stops working everywhere.
        if let url = me?.photoUrl, url.hasPrefix("https://"), url.contains("profiles%2F") {
            Task { await self.republishPhoto() }
        }
        // 2026-09-29: photos uploaded before the audience label existed get it now (see
        // `photoAudienceTag`). "checked" until the block list has loaded; its load corrects it.
        Task { await self.syncPhotoAudienceTag() }
        // Owner 2026-10-26: the phone's language for Group Statistics. Only off a fresh read, so a
        // cached profile never causes a write.
        if let fresh { Task { await self.syncMyLanguage(uid: uid, saved: fresh.lang) } }
    }

    /// Writes `users/{me}.lang` (2-letter ISO) once per launch, only when it differs from the saved one.
    private func syncMyLanguage(uid: String, saved: String?) async {
        guard let code = Locale.current.language.languageCode?.identifier.lowercased(),
              code.count == 2, code != saved else { return }
        guard Auth.auth().currentUser?.uid == uid else { return }
        try? await db.collection("users").document(uid).setData(["lang": code], merge: true)
    }

    /// BRING MY OWN PRIVACY SETTINGS BACK WITH ME (owner 2026-08-04: "after I close the app and sign
    /// in again, all of my settings are reset").
    ///
    /// The settings screen reads UserDefaults, `setMine` writes BOTH there and to `users/{uid}.privacy`,
    /// and signing out wipes the local copy on purpose — the next person on this phone must not
    /// inherit the last one's choices, and one of those choices silently auto-declines calls. What was
    /// never built is the other half: putting YOUR OWN settings back when YOU sign in. SessionWipe's
    /// own comment says it outright — "privacy is also published to the server, and nothing ever
    /// imports it back".
    ///
    /// ONLY FILLS WHAT IS MISSING. After a sign-out every key is absent, so everything is restored;
    /// if a key is present it was set on this device and stays, which is what keeps a change made
    /// offline from being overwritten by a stale read a second later.
    static func adoptServerPrivacy(_ privacy: [String: String]?) {
        guard let privacy, !privacy.isEmpty else { return }
        let d = UserDefaults.standard
        for (key, value) in privacy {
            // The on/off switches live under their own plain keys as Bools, not under "priv." as
            // audience strings — that is where the settings screen already reads them, and moving
            // them would be a migration for no gain. One map on the server, two shapes locally.
            if PrivacyPrefs.flagKeys.contains(key) {
                if d.object(forKey: key) == nil { d.set(value == "true", forKey: key) }
            } else if d.string(forKey: "priv.\(key)") == nil {
                d.set(value, forKey: "priv.\(key)")
            }
        }
    }

    // MARK: - Live privacy sync (2026-09-24 decision D11)

    /// 2026-09-24 decision D11: posted when another device's privacy change has been copied into
    /// this phone's prefs, so a page that seeded its selection once can re-read it.
    static let privacySynced = Notification.Name("ProfileStore.privacySynced")
    /// Posted (with the due Date) when another device schedules this account's deletion (bug hunt
    /// J-19): this phone goes to the Restore page now, not at its next launch.
    static let deletionScheduledElsewhere = Notification.Name("ProfileStore.deletionScheduledElsewhere")
    /// True while this phone is scheduling the deletion itself, so its own write is not "elsewhere".
    @ObservationIgnored var schedulingHere = false

    @ObservationIgnored private var privacyListener: ListenerRegistration?
    @ObservationIgnored private var privacyListenerUid: String?

    /// 2026-09-24 decision D11: PRIVACY SETTINGS FOLLOW THE ACCOUNT ACROSS DEVICES. `adoptServerPrivacy`
    /// only fills keys that are missing, once, at boot; a change made on another phone never reached
    /// this one after its first visit to the settings page. This listens to my own profile document
    /// and copies its `privacy` map over the local prefs whenever it changes. A snapshot already
    /// carries this phone's own unsent writes (Firestore applies them locally first), so it cannot
    /// undo a change made here a moment ago. Idempotent; started on every boot path via `loadMine`.
    func startPrivacySync() {
        guard let uid = Auth.auth().currentUser?.uid, !uid.isEmpty else { return }
        if privacyListener != nil, privacyListenerUid == uid { return }
        privacyListener?.remove()
        privacyListenerUid = uid
        schedulingHere = false   // a new sign-in: any deletion seen from here on was made elsewhere
        privacyListener = db.collection("users").document(uid).addSnapshotListener { snap, error in
            // 2026-09-28: an error ends this listener for good, and the guard at the top of this
            // method would have kept the dead one for the rest of the process. Let go of it so the
            // next `startPrivacySync()` (after `SessionRecovery`, or the next `loadMine`) attaches anew.
            if snap == nil, error != nil {
                Task { @MainActor in
                    if self.privacyListenerUid == uid {
                        self.privacyListener?.remove()
                        self.privacyListener = nil
                    }
                    SessionRecovery.noteRefusal(error, "my profile")
                }
                return
            }
            // 2026-10-12: my OWN badge rides this same live listener, so a badge granted or taken
            // away from the admin panel shows on my profile at once instead of after a restart.
            if let snap, snap.exists, Auth.auth().currentUser?.uid == uid {
                VerificationIndex.record(uid: uid, verification: Verification(snap.data()?["verification"] as? [String: Any]),
                                         fresh: !snap.metadata.isFromCache)
                // And the saved-account card on the log-in page, so it shows the badge after sign-out.
                Task { @MainActor in LastAccount.remember() }
            }
            // My Fariin Plus bubble style (owner 2026-11-19, `PlusBubbles`) rides this listener too,
            // so a style chosen on my other phone, or ended by the server, shows here at once.
            if let snap, snap.exists, Auth.auth().currentUser?.uid == uid {
                let raw = snap.data()?["plusBubble"]
                let plusBubble = PlusBubble(raw)
                Task { @MainActor in
                    guard Auth.auth().currentUser?.uid == uid else { return }
                    PlusBubbleStore.shared.record(plusBubble)
                }
            }
            // Deletion scheduled on another device (J-19).
            if let snap, snap.exists, !snap.metadata.isFromCache, Auth.auth().currentUser?.uid == uid,
               let ts = snap.data()?["deletionScheduledFor"] as? Timestamp {
                let due = ts.dateValue()
                Task { @MainActor in
                    guard Auth.auth().currentUser?.uid == uid, !self.schedulingHere,
                          self.me?.deletionScheduledFor == nil else { return }
                    NotificationCenter.default.post(name: Self.deletionScheduledElsewhere, object: due)
                }
            }
            // Clear Chat History on another device takes the call history here too (K-51).
            if let snap, snap.exists, Auth.auth().currentUser?.uid == uid,
               let ts = snap.data()?["callsClearedAt"] as? Timestamp {
                CallsCleared.record(ts.dateValue().timeIntervalSince1970 * 1000, uid: uid)
            }
            // Fariin Plus animatedAvatar: my own video, set or turned off by the server, shows at once.
            if let snap, snap.exists, Auth.auth().currentUser?.uid == uid {
                AvatarVideoIndex.record(uid: uid, raw: snap.data()?["avatarVideo"])
            }
            // Same account still signed in: a late snapshot must not write one account's choices
            // into the next account's prefs.
            guard let snap, snap.exists, Auth.auth().currentUser?.uid == uid,
                  let privacy = snap.data()?["privacy"] as? [String: String] else { return }
            Task { @MainActor in
                guard Auth.auth().currentUser?.uid == uid else { return }
                if Self.syncServerPrivacy(privacy) {
                    NotificationCenter.default.post(name: Self.privacySynced, object: nil)
                }
            }
        }
    }

    /// Sign-out (bug hunt K-39): queued photo changes belong to the account that made them. The
    /// jobs still waiting also check the uid before they run.
    @MainActor
    func cancelPhotoJobs() {
        photoChain?.cancel()
        photoChain = nil
        photoJobs = 0
        photoUploading = false
    }

    /// 2026-09-24 decision D11: sign-out stops the listener (SessionWipe).
    func stopPrivacySync() {
        privacyListener?.remove()
        privacyListener = nil
        privacyListenerUid = nil
    }

    /// Overwrites (unlike `adoptServerPrivacy`) every local pref the server map names, in the same
    /// two shapes. Returns whether anything changed.
    @discardableResult
    static func syncServerPrivacy(_ privacy: [String: String]) -> Bool {
        let d = UserDefaults.standard
        var changed = false
        for (key, value) in privacy {
            if PrivacyPrefs.flagKeys.contains(key) {
                let on = value == "true"
                if d.object(forKey: key) as? Bool != on { d.set(on, forKey: key); changed = true }
            } else if d.string(forKey: "priv.\(key)") != value {
                d.set(value, forKey: "priv.\(key)")
                changed = true
            }
        }
        return changed
    }

    /// Instant boot path: my profile straight from Firestore's on-disk cache, no
    /// network. Returns true if a completed profile (has a handle) was cached —
    /// the signal that this user finished onboarding and can go straight to .main.
    func loadCachedMine() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid, !uid.isEmpty else { return false }
        guard let snap = try? await db.collection("users").document(uid).getDocument(source: .cache),
              let data = snap.data() else { return false }
        let cached = UserProfile(id: uid, data: data)
        guard !cached.handle.isEmpty else { return false }
        me = cached
        // My own badge on the first frame; a cached copy only fills the gap (see VerificationIndex).
        VerificationIndex.record(uid: uid, verification: cached.verification, fresh: false)
        // The boot fast path reaches the app before loadMine's network round trip, so the settings
        // screen would show defaults for that whole moment. The cached doc already carries them.
        Self.adoptServerPrivacy(cached.privacy)
        return true
    }

    /// Another user's profile straight from Firestore's on-disk cache — LOCAL only, no network.
    /// Lets a profile paint its @handle and bio on the first frame for anyone we've loaded before,
    /// instead of the bio arriving a moment later and shoving the whole page down (most visible
    /// opening from the Calls tab, where nothing is warm). Same trick as `loadCachedMine`.
    func cachedPeer(_ uid: String) async -> UserProfile? {
        guard !uid.isEmpty, !uid.contains("/"),   // see `fetch`
              let snap = try? await db.collection("users").document(uid).getDocument(source: .cache),
              let data = snap.data() else { return nil }
        // fresh: false — an on-disk copy may predate a badge; it must never undo the server's answer.
        return Self.indexed(UserProfile(id: uid, data: data), fresh: false)
    }

    // MARK: - Last good copy + re-fetch after recovery (owner, 2026-10-08)

    /// Posted (object: the uid) when a profile that failed to load has now loaded, so a screen that
    /// drew the blank fallback can read it again.
    static let profileRefreshed = Notification.Name("ProfileStore.profileRefreshed")

    @ObservationIgnored private let memLock = NSLock()
    @ObservationIgnored private var lastGood: [String: UserProfile] = [:]
    @ObservationIgnored private var failedUids: Set<String> = []

    private func remember(_ p: UserProfile) {
        memLock.lock(); defer { memLock.unlock() }
        if lastGood.count > 3000 { lastGood.removeAll() }
        lastGood[p.id] = p
    }
    private func lastGoodCopy(_ uid: String) -> UserProfile? {
        memLock.lock(); defer { memLock.unlock() }
        return lastGood[uid]
    }
    /// The profile this run last read for `uid`, from memory only: no fetch, no disk. For a screen
    /// that can use a fresher name, photo or @username when it happens to be in hand (audit
    /// 2026-10-26 items 17 and 22: the group member list and search).
    func known(_ uid: String) -> UserProfile? { uid.isEmpty ? nil : lastGoodCopy(uid) }

    /// Members' @usernames for the member search (audit 2026-10-26 item 17). What this run already
    /// read, then the on-disk copies, then the server for the rest, eight at a time and at most
    /// `fetchCap` of them, so a big group never turns one search into thousands of reads.
    func handles(for uids: [String], fetchCap: Int = 200) async -> [String: String] {
        var out: [String: String] = [:]
        var missing: [String] = []
        for uid in uids where !uid.isEmpty {
            if let p = known(uid) { out[uid] = p.handle } else { missing.append(uid) }
        }
        var unread: [String] = []
        for uid in missing {
            if let p = await cachedPeer(uid) { out[uid] = p.handle } else { unread.append(uid) }
        }
        let toFetch = Array(unread.prefix(fetchCap))
        for start in stride(from: 0, to: toFetch.count, by: 8) {
            let chunk = Array(toFetch[start..<min(start + 8, toFetch.count)])
            let got = await withTaskGroup(of: (String, String?).self) { g -> [(String, String?)] in
                for uid in chunk { g.addTask { [self] in (uid, await fetch(uid)?.handle) } }
                var rows: [(String, String?)] = []
                for await r in g { rows.append(r) }
                return rows
            }
            for (uid, h) in got { if let h { out[uid] = h } }
        }
        return out.filter { !$0.value.isEmpty }
    }
    private func markFetch(_ uid: String, failed: Bool) {
        memLock.lock(); defer { memLock.unlock() }
        if failed { failedUids.insert(uid) } else { failedUids.remove(uid) }
    }
    /// L-10: my own profile's last read did not get an answer from the server (offline, refused,
    /// or a cache with nothing in it). "No profile" is then unknown, not "a new account".
    func myReadFailed() -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return false }
        return isFailed(uid)
    }
    private func isFailed(_ uid: String) -> Bool {
        memLock.lock(); defer { memLock.unlock() }
        return failedUids.contains(uid)
    }
    private func takeFailed() -> [String] {
        memLock.lock(); defer { memLock.unlock() }
        return Array(failedUids)
    }
    private func forget(_ uid: String) {
        memLock.lock(); defer { memLock.unlock() }
        lastGood[uid] = nil
    }

    /// On `SessionRecovery.recovered`: read again every profile whose read failed, four at a time,
    /// and tell screens. My own profile goes through `loadMine` (it also restarts the privacy sync).
    func refetchFailed() async {
        let uids = takeFailed()
        guard !uids.isEmpty else { return }
        debugLog("[Recovery] re-fetching \(uids.count) profile(s) that failed")
        let mine = Auth.auth().currentUser?.uid
        for start in stride(from: 0, to: uids.count, by: 4) {
            let chunk = Array(uids[start..<min(start + 4, uids.count)])
            await withTaskGroup(of: Void.self) { g in
                for uid in chunk {
                    g.addTask { [self] in
                        if uid == mine { await loadMine() } else { _ = await fetch(uid) }
                        // Only announce a uid that no longer sits in the failed set.
                        if !isFailed(uid) {
                            await MainActor.run {
                                NotificationCenter.default.post(name: Self.profileRefreshed, object: uid)
                            }
                        }
                    }
                }
            }
        }
    }

    func fetch(_ uid: String) async -> UserProfile? {
        // A uid with a "/" is a collection path, and `document(_:)` raises an uncatchable exception
        // on one rather than failing (audit, 2026-09-24). Uids arrive here from other people's data.
        guard !uid.isEmpty, !uid.contains("/") else { return nil }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            guard let data = snap.data() else {
                // owner, 2026-10-08: "no such document" only means deleted when the SERVER said so.
                // Answered from the on-disk cache with nothing in it, it means "unknown".
                if snap.metadata.isFromCache {
                    markFetch(uid, failed: true)
                    return lastGoodCopy(uid)
                }
                markFetch(uid, failed: false)
                forget(uid)
                return nil
            }
            markFetch(uid, failed: false)
            // Offline, getDocument() answers from the disk cache: that copy is not fresh.
            return Self.indexed(UserProfile(id: uid, data: data), fresh: !snap.metadata.isFromCache)
        } catch {
            debugLog("profile fetch failed:", error)
            markFetch(uid, failed: true)
            await MainActor.run { SessionRecovery.noteRefusal(error, "profile read") }
            // ⛔ A FAILED READ IS NOT A MISSING PERSON — 2026-09-28, owner: "every account looks like
            // a deleted account". This returned nil for an error exactly as it does for a document
            // that does not exist, so while the server was refusing this phone every profile page
            // lost its @username, bio and links. The last copy this phone saw is the honest answer
            // to "who is this" when the server will not say; a real deletion still comes back as a
            // snapshot with no data above, which is the only thing that means gone.
            // 2026-10-08: and when this phone never cached them, the copy from earlier in this run.
            if let c = await cachedPeer(uid) { return c }
            return lastGoodCopy(uid)
        }
    }

    /// EVERY read of a users document passes through here, so the profile header's synchronous index
    /// fills itself from work the app already does — building a conversation, opening a profile,
    /// listing a group's members. One hook, rather than a remember-to-call-it at each site.
    /// See [ProfilePhotoIndex] for why the header cannot ask the network this question.
    ///
    /// Not private, because "every read" turned out not to be true: user SEARCH builds its profiles
    /// straight from the query in ChatService and never came through here. That was invisible while
    /// the indexes only fed a photo, and stopped being invisible the moment a verified badge
    /// depended on one — search is the single place impersonation is actually attempted, and it was
    /// the one list that could never draw a mark.
    /// `fresh`: the profile came from the SERVER just now. A disk-cache copy passes false, so it can
    /// fill a gap in the verification index but never overrule what the server said (see
    /// VerificationIndex.record).
    static func indexed(_ p: UserProfile, fresh: Bool = true) -> UserProfile {
        ProfilePhotoIndex.record(uid: p.id, photo: p.photoUrl, poster: p.posterUrl,
                                 thumb: p.photoThumb, privacy: p.privacy)
        shared.remember(p)   // 2026-10-08: the in-memory last-good copy `fetch` falls back on
        // The same one hook feeds the call-privacy answer, so pressing the call button has something
        // to read on the frame it is pressed. See CallPrivacyIndex.
        CallPrivacyIndex.record(uid: p.id, privacy: p.privacy)
        // And verification, for the same reason and through the same door: a badge is drawn during a
        // layout pass and cannot await anything. Every profile the app already reads warms it, so no
        // screen ever fetches to find out whether to draw one. See VerificationIndex.
        VerificationIndex.record(uid: p.id, verification: p.verification, fresh: fresh)
        // Fariin Plus animatedAvatar: which big views may play a video for this person.
        AvatarVideoIndex.record(uid: p.id, video: p.avatarVideo)
        // And the @username, kept on disk, so the chat list's search finds "@name" in a chat this
        // run has not opened yet (the reference app indexes every username locally).
        // A server read with no @username means it was removed: the old one must stop finding
        // this chat. Only a fresh read, so an old cached copy never drops a newer name.
        if p.handle.isEmpty {
            if fresh { HandleIndex.remove(uid: p.id) }
        } else {
            HandleIndex.record(uid: p.id, handle: p.handle)
        }
        return p
    }

    /// ⛔ WHY A PROFILE PHOTO IS INSTANT NOW, AND WHAT MAKES IT SAFE.
    ///
    /// The reference app is not fast because it uploads faster. It is fast because it never makes you
    /// WAIT: the picture you cropped is on screen before a single byte has moved, and the upload
    /// happens behind you. Ours could not do that for one structural reason — a photo has no url
    /// until Storage answers, and every avatar in this app is driven by a url.
    ///
    /// So it is given one. A `fariin.local` url nothing on any server answers, seeded into the image
    /// cache before it is published, exactly as an uploading STORY already does it
    /// (`StoriesService.postStoryBackground` + `StoryImageSeed`). Every AvatarView, the poster
    /// header, the tab icon and the chat list resolve pictures through that cache, so all of them
    /// show the new photograph on the next frame with no change to any of them.
    ///
    /// When the real urls land, `uploadProfileImages` seeds the cache under THOSE and republishes
    /// `me` — both are cache hits, so the swap from the local url to the real one is invisible.
    ///
    /// FAILURE PUTS IT BACK. On a throw the previous profile is restored and `photoError` is set, so
    /// the picture reverts rather than sitting there looking saved. That is the honest half of going
    /// optimistic, and it is why this reports rather than retrying silently.
    @MainActor
    func setPhotoLocallyThenUpload(circle: UIImage, poster: UIImage?) {
        guard let uid = Auth.auth().currentUser?.uid, me != nil else { return }
        let previous = me
        let localCircle = "https://fariin.local/profile-\(UUID().uuidString).jpg"
        let localPoster = poster == nil ? nil : "https://fariin.local/profile-poster-\(UUID().uuidString).jpg"
        // Seeded BEFORE the urls are published, or the frame in between draws a letter.
        DiskImageCache.shared.store(circle, for: localCircle)
        if let poster, let localPoster { DiskImageCache.shared.store(poster, for: localPoster) }
        me?.photoUrl = localCircle
        if let localPoster { me?.posterUrl = localPoster }
        photoError = nil
        // The header does not ask `me`, it asks the index — so the index has to agree or the profile
        // page keeps drawing the old answer while every circle in the app shows the new picture.
        if let p = me {
            ProfilePhotoIndex.record(uid: p.id, photo: p.photoUrl, poster: p.posterUrl,
                                     thumb: p.photoThumb, privacy: p.privacy)
        }
        // The story row and the story viewer's header draw a picture captured when their groups were
        // built, and a profile change is not a story event — so nothing regrouped them. See
        // `StoriesRepository.refreshMyDisplay`.
        StoriesRepository.shared.refreshMyDisplay()
        photoUploading = true
        // One photo change at a time, in order (bug search 2026-11-01): a removal that overtook a slow
        // upload was undone when the upload landed.
        photoJobs += 1
        let prior = photoChain
        photoChain = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            // Queued by an account that has since signed out (bug hunt K-39): never run as the next one.
            guard Auth.auth().currentUser?.uid == uid else {
                await MainActor.run { self.photoJobs = max(0, self.photoJobs - 1); self.photoUploading = self.photoJobs > 0 }
                return
            }
            // 2026-09-24 fix-all #136: kept on disk until the upload lands, so a kill mid-upload is
            // resumed by the next launch's `loadMine` instead of silently losing the change.
            await Task.detached(priority: .utility) {
                PendingProfilePhoto.save(uid: uid, circle: circle, poster: poster)
            }.value
            do {
                try await self.uploadProfileImages(circle: circle, poster: poster)
                PendingProfilePhoto.clear()   // 2026-09-24 fix-all #136
            } catch {
                PendingProfilePhoto.clear()   // 2026-09-24 fix-all #136: reverted and reported, not resumed
                await MainActor.run {
                    // 2026-09-24 audit: only if this is still the account that started the upload
                    // (same guard as loadMine), or a sign-out mid-upload gets its profile put back.
                    guard Auth.auth().currentUser?.uid == uid else { return }
                    self.me = previous
                    if let p = previous {
                        ProfilePhotoIndex.record(uid: p.id, photo: p.photoUrl, poster: p.posterUrl,
                                                 thumb: p.photoThumb, privacy: p.privacy)
                    }
                    self.photoError = "Your photo could not be uploaded. \(error.localizedDescription)"
                }
            }
            await MainActor.run { self.photoJobs = max(0, self.photoJobs - 1); self.photoUploading = self.photoJobs > 0 }
        }
    }

    /// The same shape for removal: the letter is there immediately and the server catches up.
    @MainActor
    func removePhotoLocallyThenSync() {
        guard let uid = Auth.auth().currentUser?.uid, me != nil else { return }
        PendingProfilePhoto.clear()   // 2026-09-24 fix-all #136: a removal supersedes an unfinished change
        let previous = me
        me?.photoUrl = ""
        me?.posterUrl = ""
        me?.photoThumb = ""
        photoError = nil
        if let p = me {
            ProfilePhotoIndex.record(uid: p.id, photo: "", poster: "", thumb: "", privacy: p.privacy)
        }
        StoriesRepository.shared.refreshMyDisplay()   // see the note in `setPhotoLocallyThenUpload`
        photoUploading = true
        // One photo change at a time, in order (bug search 2026-11-01): a removal that overtook a slow
        // upload was undone when the upload landed.
        photoJobs += 1
        let prior = photoChain
        photoChain = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            // Queued by an account that has since signed out (bug hunt K-39): never run as the next one.
            guard Auth.auth().currentUser?.uid == uid else {
                await MainActor.run { self.photoJobs = max(0, self.photoJobs - 1); self.photoUploading = self.photoJobs > 0 }
                return
            }
            do { try await self.removePhoto() }
            catch {
                await MainActor.run {
                    guard Auth.auth().currentUser?.uid == uid else { return }   // 2026-09-24 audit, as above
                    self.me = previous
                    if let p = previous {
                        ProfilePhotoIndex.record(uid: p.id, photo: p.photoUrl, poster: p.posterUrl,
                                                 thumb: p.photoThumb, privacy: p.privacy)
                    }
                    self.photoError = "Your photo could not be removed. \(error.localizedDescription)"
                }
            }
            await MainActor.run { self.photoJobs = max(0, self.photoJobs - 1); self.photoUploading = self.photoJobs > 0 }
        }
    }

    /// Re-read MY profile and publish it. Anything that changes my account on the SERVER without
    /// going through `updateProfile` has to call this, or the app keeps showing what it last read —
    /// which is how a username could be claimed successfully and still never appear anywhere.
    func refreshMe() async {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        // `?? me` (audit, 2026-09-24): `fetch` answers nil on a failed read, and assigning that
        // straight in blanked my own profile (header photo, name, handle) on a bad connection.
        // Same rule `loadMine` already keeps; applied to every read-back in this file.
        let fresh = await fetch(uid)
        guard Auth.auth().currentUser?.uid == uid else { return }
        me = fresh ?? me
    }

    /// Set when a profile save that finished behind a closed sheet was not taken by the server. The
    /// Settings page shows it, the way it shows `photoError`.
    var profileSaveError: String?

    /// `finishInBackground` (loading audit 2026-11-17): only the username claim can be refused, so
    /// only it is awaited. The name and bio go on screen at once and the user-document write, the
    /// conversation fan-out and the read-back run behind the closed sheet. Onboarding keeps the
    /// awaited path because its next step needs the document to exist.
    func updateProfile(name: String, handle: String, about: String = "",
                       finishInBackground: Bool = false) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let h = handle.trimmingCharacters(in: .whitespaces)
        // No direction marks in a name (bug hunt K-5): one could draw "niiraF" as "Fariin".
        let n = BidiControls.strip(name).trimmingCharacters(in: .whitespaces)
        if finishInBackground {
            var claimedBG = false
            if h != (me?.handle ?? ""), !h.isEmpty {
                try await ChatService.claimHandle(h)
                claimedBG = true
            }
            var fields: [String: Any] = ["name": n]
            let bio = about.trimmingCharacters(in: .whitespacesAndNewlines)
            if me != nil { fields["about"] = bio }
            let previous = me
            await MainActor.run {
                self.profileSaveError = nil
                self.me?.name = n
                if self.me != nil { self.me?.about = bio }
                if claimedBG { self.me?.handle = h }
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.db.collection("users").document(uid).setData(fields, merge: true)
                    if fields["about"] != nil { await self.writeBioDoc(uid: uid, bio: bio) }   // A4
                    await self.fanOutName(uid: uid, name: n)
                    let fresh = await self.fetch(uid)
                    await MainActor.run {
                        guard Auth.auth().currentUser?.uid == uid else { return }
                        self.me = fresh ?? self.me
                    }
                } catch {
                    let fresh = await self.fetch(uid)
                    await MainActor.run {
                        guard Auth.auth().currentUser?.uid == uid else { return }
                        var back = previous
                        if claimedBG { back?.handle = h }   // the username did change: keep showing it
                        self.me = fresh ?? back
                        self.profileSaveError = "Your profile could not be saved. \(error.localizedDescription)"
                    }
                }
            }
            return
        }
        // THE HANDLE IS NOT WRITTEN HERE ANY MORE. Uniqueness is decided by one transaction on the
        // server (`claimUsername`), and a direct write from the client would walk straight around it
        // — which is the exact race the username system exists to close. Name and bio are ours to
        // write; the name is claimed, and a refusal throws so Save stops with the server's words.
        // Case counts as a change (2026-10-07): "Realwarya" for "realwarya" goes to the server,
        // which keeps the name and updates how it is written.
        var claimed = false
        if h != (me?.handle ?? ""), !h.isEmpty {
            try await ChatService.claimHandle(h)
            claimed = true
        }
        var fields: [String: Any] = ["name": n]
        // Without a loaded profile the bio field is only empty, not cleared by anyone.
        if me != nil { fields["about"] = about.trimmingCharacters(in: .whitespacesAndNewlines) }
        do {
            try await db.collection("users").document(uid).setData(fields, merge: true)
        } catch {
            if claimed { me = await fetch(uid) ?? me }   // the name did change: show it
            throw error
        }
        if let bio = fields["about"] as? String { await writeBioDoc(uid: uid, bio: bio) }   // A4

        // Fan the new name out to every conversation's names map (mirrors uploadPhoto's
        // photo fan-out) — chat lists read `names`, so contacts kept seeing the old name.
        //
        // BEST EFFORT AND CHUNKED (2026-09-24 audit). The name above is already saved; this is only
        // the copy chat lists read. It was one batch with a bare `try`, so past 500 conversations
        // (Firestore's batch cap) the commit threw and Save reported a failure for a name that had
        // in fact changed. 450 per batch, like `clearMyMessages`; a failed chunk leaves a stale copy
        // in those chats, not a wrong profile.
        await fanOutName(uid: uid, name: n)

        me = await fetch(uid) ?? me   // nil on a failed read must not blank `me` — see refreshMe
    }

    // MARK: - The bio in its own document (audit round 2, A4, 2026-11-26)
    //
    // ⛔ THE BIO'S AUDIENCE IS KEPT BY THE SERVER, NOT BY THE READER'S APP. users/{uid} has to stay
    // readable by every signed-in account (handles are looked up through it), and a rule cannot hide
    // one field of a readable document, so Bio > Nobody / My Chats only held in our own app. The bio
    // now also lives at users/{uid}/profile/bio { about }, whose read rule applies the owner's
    // privacy.bio audience and their block list (built like presence/state).
    //
    // Stage 1, both kept: `about` on users/{uid} is still written exactly as before, so older builds
    // of either app and the Android app keep showing bios; the copy here is written beside it. A later
    // admin migration copies `about` across for people who never save again, and only once old builds
    // are gone does `about` leave the public document.

    private func bioDoc(_ uid: String) -> DocumentReference {
        db.collection("users").document(uid).collection("profile").document("bio")
    }

    /// Best effort: a refusal (the rule not live yet, a bad connection) must not fail Save, because
    /// `users/{uid}.about` already holds the new bio and readers fall back to it.
    private func writeBioDoc(uid: String, bio: String) async {
        do {
            try await bioDoc(uid).setData(["about": bio], merge: true)
        } catch {
            debugLog("bio doc write failed:", error)
        }
    }

    /// May THIS viewer see someone else's bio? The bio doc is used ONLY as an audience gate; the
    /// text always comes from `users/{uid}.about` (the profile already fetched). The doc's own copy
    /// is written by our Save only, so a bio saved or deleted from an older build or the Android
    /// app would read stale from it (round-2 review).
    ///   • the rule refused the read → false: hide the bio (their audience, or they blocked me)
    ///   • allowed (doc present or missing) → true: show `users.about`
    ///   • no answer (offline, other error) → nil: today's client gate (`PrivacyPrefs.allows`) alone
    func bioVisibleToMe(_ uid: String) async -> Bool? {
        guard !uid.isEmpty, !uid.contains("/") else { return nil }   // see `fetch`
        do {
            _ = try await bioDoc(uid).getDocument(source: .server)
            return true
        } catch {
            if (error as NSError).domain == FirestoreErrorDomain,
               (error as NSError).code == FirestoreErrorCode.permissionDenied.rawValue { return false }
            debugLog("bio doc read failed:", error)
            return nil
        }
    }

    /// The names-map copy chat lists read. Best effort, 450 per batch (see `updateProfile`).
    private func fanOutName(uid: String, name n: String) async {
        if let snap = try? await db.collection("conversations")
            .whereField("users", arrayContains: uid).getDocuments() {
            let docs = snap.documents
            for start in stride(from: 0, to: docs.count, by: 450) {
                let batch = db.batch()
                for d in docs[start..<min(start + 450, docs.count)] {
                    batch.updateData(["names.\(uid)": n], forDocument: d.reference)
                }
                try? await batch.commit()
            }
        }
    }

    /// ⛔ THE PROFILE'S LINKS, WRITTEN ON THEIR OWN — owner, 2026-09-11. Separate from
    /// `updateProfile` deliberately: that one is the Save button on the Edit Profile sheet and it
    /// also fans the name out across every conversation, which is a batch over the whole chat list.
    /// Adding a link must not pay for that, and the links page saves as you leave it rather than
    /// behind a Save of its own.
    ///
    /// ⚠️ CAPPED HERE TOO, not only in the editor. The ceiling is a rule of the account, not a rule
    /// of one screen, and the rules file enforces the same number so a modified client gains
    /// nothing.
    func updateLinks(_ links: [ProfileLink]) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        try await db.collection("users").document(uid).setData([
            "links": ProfileLink.encode(links),
        ], merge: true)
        // Read back rather than assuming, so the page draws what the server actually kept.
        me = await fetch(uid) ?? me   // nil on a failed read must not blank `me` — see refreshMe
    }

    /// How long a deleted account can still be brought back.
    static let gracePeriodDays = 30

    /// SOFT DELETE (the normal path). Marks the account for deletion in `gracePeriodDays` and signs
    /// out, destroying nothing: the profile, username, chats and encryption key all survive so signing
    /// back in can restore everything. A scheduled server job performs the real purge once the date
    /// passes, and `deleteAccount()` below is that purge (also reachable from "Delete It Now").
    ///
    /// Apple's in-app-deletion rule (5.1.1(v)) is satisfied by deletion being STARTED in the app; a
    /// grace period is allowed, which is how the standard messengers do it.
    /// `reason`: owner 2026-10-18, the optional answer from the delete page (a fixed slug the server
    /// checks against its own list; empty = not answered). Stored by the server with no uid.
    /// `appleAuthorizationCode` (audit H2): the code from the Apple re-verify, so the server can
    /// revoke this account's Sign in with Apple token (functions-account apple-revoke.js).
    func scheduleDeletion(reasonCode: String = "", reasonText: String = "",
                          appleAuthorizationCode: String? = nil) async throws {
        guard Auth.auth().currentUser != nil else { throw AuthFlowError.notSignedIn }
        // 2026-09-24 decision D6: the server sets the date (its own now + 30 days) and `isHidden`;
        // the rules refuse this phone writing `deletionScheduledFor` itself. See
        // `scheduleAccountDeletion` in functions-account.
        // 2026-11-07 contract (same on both phones): `reasonCode` optional, `reasonText` only with
        // "other" and at most 255 characters; the answer carries `deleteAt` in epoch ms. The server
        // also sends the confirmation mail itself now, so nothing else is awaited before this.
        var payload: [String: Any] = [:]
        if !reasonCode.isEmpty { payload["reasonCode"] = reasonCode }
        let text = reasonText.trimmingCharacters(in: .whitespacesAndNewlines)
        if reasonCode == "other", !text.isEmpty { payload["reasonText"] = String(text.prefix(255)) }
        if let code = appleAuthorizationCode, !code.isEmpty { payload["appleAuthorizationCode"] = code }
        schedulingHere = true   // this phone's own change; reset by a failure or the sign-out
        let d: [String: Any]
        do { d = try await AccountCall.run("scheduleAccountDeletion", payload) } catch { schedulingHere = false; throw error }
        let raw = d["deleteAt"] ?? d["due"]
        if let ms = (raw as? NSNumber)?.doubleValue {
            me?.deletionScheduledFor = Date(timeIntervalSince1970: ms / 1000)
        } else {
            me?.deletionScheduledFor = Calendar.current.date(byAdding: .day, value: Self.gracePeriodDays, to: Date())
        }
    }

    /// Server-truth check used on the boot fast path. Returns the date when this account is scheduled
    /// for deletion, or nil. Read from the server rather than the cache on purpose: the deletion may
    /// have been scheduled on another device, and a stale cache would let the user straight in.
    func scheduledDeletionDate() async -> Date? {
        guard let uid = Auth.auth().currentUser?.uid else { return nil }
        guard let snap = try? await db.collection("users").document(uid).getDocument(),
              let ts = snap.data()?["deletionScheduledFor"] as? Timestamp else { return nil }
        // 2026-09-24 audit: no `due > Date()`. The phone's clock can run ahead, and the field still
        // being on a profile that still exists means the purge has not happened, whatever the date.
        return ts.dateValue()
    }

    /// Undo a scheduled deletion. Everything is still where it was, so this is just clearing the flags.
    func restoreAccount() async throws {
        guard let user = Auth.auth().currentUser else { throw AuthFlowError.notSignedIn }
        try await db.collection("users").document(user.uid).setData([
            "deletionScheduledFor": FieldValue.delete(),
            "isHidden": FieldValue.delete(),
        ], merge: true)
        me?.deletionScheduledFor = nil
        me = await fetch(user.uid)
    }

    /// "Delete it now", by the SERVER (owner 2026-10-18). `purgeAccountNow` (functions-loginalert)
    /// runs the same purge as the 30-day job, profile included. The phone-side `deleteAccount()`
    /// below cannot remove the profile (the rules have no delete on users/{uid}), so it left a named,
    /// hidden profile with no sign-in behind it, and that is how a deleted account's chat kept its
    /// composer. Kept only as the fallback while the function is not deployed yet.
    func deleteAccountNow() async throws {
        guard let user = Auth.auth().currentUser else { return }
        let uid = user.uid
        // Straight to the SDK, not `AccountCall.run`: that one rewrites every error into a sentence,
        // and the fallback below needs the raw "not found" code.
        do {
            _ = try await Functions.functions(region: "me-central1")
                .httpsCallable("purgeAccountNow").call()
        } catch let e as NSError where e.domain == FunctionsErrorDomain
                    && e.code == FunctionsErrorCode.notFound.rawValue {
            try await deleteAccount()
            return
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            // Same words the other account screens use; `reauth` = the sign-in is too old.
            if let details = e.userInfo["details"] as? [String: Any], details["reauth"] as? Bool == true {
                throw AccountCall.Failure.message("For your security, log out and log in again, then choose Delete it now.")
            }
            throw AccountCall.Failure.message(e.localizedDescription)
        }
        // The server removed the account; this phone's copies of its keys go too, as below.
        Crypto.shared.destroyIdentity(uid: uid)
        ChatPin.forgetLocalCopy(uid: uid)
        try? Auth.auth().signOut()
        me = nil
    }

    /// PERMANENTLY delete the account: removes the profile doc and the Firebase auth user.
    func deleteAccount() async throws {
        guard let user = Auth.auth().currentUser else { return }
        let uid = user.uid

        // ORDER MATTERS: Firebase refuses `user.delete()` unless the sign-in is recent, and this
        // used to be discovered only AFTER the stories/photo/profile doc were destroyed — leaving
        // the account half-deleted and unrecoverable (data gone, account alive, user stranded in
        // onboarding). DeleteAccountView now re-authenticates FIRST, so by the time we get here
        // the delete is expected to succeed. The guard stays as a backstop: bail while everything
        // is still intact rather than destroy data we can't finish deleting.
        guard !AuthService.shared.needsRecentLogin else {
            throw NSError(domain: "Fariin", code: 17014, userInfo: [NSLocalizedDescriptionKey:
                "Please verify it's you and try again — nothing has been deleted yet."])
        }

        // Remove the content I posted BEFORE the account goes away, so nothing of mine
        // stays visible to others (App Store 5.1.1(v) — deletion must remove my data).
        await StoriesService.shared.deleteAllMine()
        try? await Storage.storage().reference().child("profiles/\(uid).jpg").delete()
        // Clear my private sub-records (story seen-state + distribution lists) — Firestore
        // does not cascade subcollection deletes, so wipe them before the parent doc.
        // `devices` included (audit): it holds this account's push and VoIP tokens plus hardware
        // ids, and Firestore does not cascade, so a "permanently deleted" account was leaving those
        // records behind under a deleted parent doc.
        // ⚠️ `publicStories` ADDED, and it is the one with teeth. It is the PUBLIC mirror of every
        // "Everyone" story this account ever posted, and its read rule is signed-in-only with no
        // author check and no parent check — so leaving it behind meant a deleted account's story
        // records (caption, timestamps, thumbnail url, duration) stayed readable by anybody with an
        // account, for ever. The media bytes go with `deleteAllMine`, so this is metadata rather
        // than pictures, and it is still exactly what "delete my account" is promising not to keep.
        // Nothing expires these either, so they accumulate for live accounts too.
        // 2026-09-24 audit: `push` too. It holds the push and VoIP tokens the servers read, and left
        // behind it kept pushes coming to this phone from every group the deleted uid was still in.
        // (functions-chatpin onUserDeleted now also removes it and takes the uid out of its groups.)
        for sub in ["storyContexts", "storyLists", "storyAudiences", "devices", "publicStories", "push"] {
            if let docs = try? await db.collection("users").document(uid).collection(sub).getDocuments() {
                for d in docs.documents { try? await d.reference.delete() }
            }
        }
        try? await db.collection("users").document(uid).delete()
        try await user.delete()
        // The account is gone for good, so its private key has nothing left to decrypt —
        // remove it rather than leaving it on the device. (Sign-out deliberately KEEPS the key;
        // only real deletion destroys it.)
        Crypto.shared.destroyIdentity(uid: uid)
        // ⛔ AND THE CHAT KEY'S LOCAL COPY — audit S2's client half, 2026-09-11. The digits live in
        // this phone's Keychain under the account's uid, and nothing wiped them: an account deleted
        // for good left its key on the device for ever, under a uid nobody will ever sign in as
        // again. The server's copy of the hash goes with `onUserDeleted` (functions-chatpin), which
        // this delete triggers by removing the user document above.
        //
        // ⚠️ SIGN-OUT DELIBERATELY KEEPS IT, exactly like the identity key on the line above: signing
        // back in should find your own key where you left it. Only real deletion destroys it.
        ChatPin.forgetLocalCopy(uid: uid)
        me = nil
    }

    /// Upload a profile photo. Native Data -> Firebase Storage (no Hermes blob
    /// crash). Propagates the URL to the user doc + each conversation's photo map.
    /// Downscale only. THE SHAPE THE USER FRAMED IS THE SHAPE THAT GETS UPLOADED.
    ///
    /// This used to centre-crop to a square, which was correct while the cropper only ever produced
    /// squares. It is not any more: the poster header is taller than it is wide, the cropper now
    /// frames that exact shape and shows which band will be blurred, and squaring it here would
    /// silently throw away the part he was just asked to choose. Cropping a second time, behind the
    /// user, after they have already cropped, is the bug — not the aspect ratio.
    ///
    /// The round avatar is unaffected: it centre-crops what it is given at DRAW time, so it takes the
    /// middle of a tall photo exactly as it took the middle of a square one.
    ///
    /// `maxSide` is generous now (was a 512 square): the same file is the small circle in a chat list
    /// AND a full-width header, and 512 across a whole screen is visibly soft.
    static func squareJPEG(_ data: Data, maxSide: CGFloat = 1280, quality: CGFloat = 0.85) -> Data {
        guard let img = UIImage(data: data) else { return data }
        return squareJPEG(img, maxSide: maxSide, quality: quality) ?? data
    }

    /// The same downscale, but STARTING FROM THE IMAGE, which is the point of it existing.
    ///
    /// Save used to encode the picked photo to a full-resolution JPEG, hand that over, and have this
    /// decode it again just to throw most of it away. On a modern phone camera that is a 12MP encode
    /// and a 12MP decode per crop, twice over for the circle and the poster, all of it on the main
    /// thread while a spinner turns — and every byte of it discarded at 1280. That is most of the
    /// "saving is taking more time" the owner reported. Nothing is encoded now until it is the size
    /// it will actually be uploaded at.
    static func squareJPEG(_ image: UIImage, maxSide: CGFloat = 1280, quality: CGFloat = 0.85) -> Data? {
        guard let cg = image.cgImage else { return image.jpegData(compressionQuality: quality) }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        guard w > 0, h > 0 else { return image.jpegData(compressionQuality: quality) }
        let scale = min(1, maxSide / max(w, h))
        let src = UIImage(cgImage: cg, scale: 1, orientation: image.imageOrientation)
        guard scale < 1 else { return src.jpegData(compressionQuality: quality) }
        let size = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let out = UIGraphicsImageRenderer(size: size).image { _ in
            src.draw(in: CGRect(origin: .zero, size: size))
        }
        return out.jpegData(compressionQuality: quality)
    }

    /// The TALL header framing, stored beside the avatar rather than instead of it.
    ///
    /// Two images, because they are two different crops of one picture and the user now chooses each
    /// separately: the circle for every list in the app, this for the profile header. One file cannot
    /// serve both without centre-cropping one of them badly.
    ///
    /// Written to `users/{uid}.posterUrl` AND to each conversation's `posters` map, mirroring exactly
    /// how the avatar is propagated. The conversation copy is what lets a profile decide on its FIRST
    /// frame whether it has a poster to draw — reading it from the user document would arrive after
    /// the page is on screen, which is the flicker that was already fixed once.
    // One blob → its download URL. The two profile crops ride this concurrently from
    // uploadProfileImages, which is most of why Save stopped taking so long.
    // ⛔ NO DOWNLOAD URL — 2026-09-25, photo privacy. A download URL's token skips the storage rules,
    // so publishing one made "No One" a screen-level hide. The name returned is a private reference
    // that only `ProfilePhotoURLProtocol` can fetch, through the rules. `v` is the upload time, so a
    // new photo is a new name and misses every cache.
    private func putJPEG(_ data: Data, path: String) async throws -> String {
        // profilePhotoMB (owner 2026-11-13, same words as Android): checked before the upload.
        guard Limits.profilePhotoBytes <= 0 || data.count <= Limits.profilePhotoBytes else {
            throw ChatService.LimitReached(message: "That photo is too large. Choose a smaller one.")
        }
        let ref = Storage.storage().reference().child(path)
        let meta = StorageMetadata(); meta.contentType = "image/jpeg"
        meta.customMetadata = [Self.audienceKey: await photoAudienceTag()]
        _ = try await ref.putDataAsync(data, metadata: meta)
        return ProfilePhotoURLProtocol.reference(path: path, version: Self.nowMs())
    }

    // MARK: - The photo file's own audience label

    /// ⛔ THE FILE SAYS WHETHER EVERYONE MAY SEE IT — owner, 2026-09-29: "people I chat with can't
    /// see my profile picture", on a fresh account with the photo set to Everyone. Since 2026-09-25
    /// every read of `profiles/…` asked Firestore from inside the Storage rules (`canSeePhoto`), and
    /// that lookup does not work in this project: this rules file has recorded `firestore.get` as
    /// "unreliable in this project" since August, the Storage agent lacked its role until today, and
    /// with the role granted and the rules re-released it still refused. Only the owner, whose check
    /// needs no lookup, could see any photo set since.
    ///
    /// So the answer for the common case travels ON THE FILE: `audience = everyone` when my photo is
    /// Everyone, my Hide From list is empty and I have blocked nobody, which the rules read with no
    /// lookup at all. Anything narrower is tagged `checked` and still goes through `canSeePhoto`, so
    /// a restricted photo is never opened by this. Kept current by `syncPhotoAudienceTag`, which
    /// every change of the three inputs calls.
    static let audienceKey = "audience"

    func photoAudienceTag() async -> String {
        // ⚠️ THE SERVER'S SETTING MUST AGREE, not only this phone's. `PrivacyPrefs.mine` falls back to
        // its default (Everyone) when nothing is stored locally, which after a reinstall with the
        // profile not yet fetched would label a "No One" photo "everyone" (2026-09-29 review). So my
        // fetched record has to be here and say Everyone (a missing key is Everyone, as in
        // storage.rules). Any doubt is "checked", which only ever falls back to the full check.
        guard let me, me.id == Auth.auth().currentUser?.uid,
              (me.privacy["photo"] ?? "everyone") == "everyone" else { return "checked" }
        let everyoneAndNoHides = await PhotoPrivacy.shared.publishesCover()
        let noBlocks = BlockList.shared.isLoaded && BlockList.shared.entries.isEmpty
        return everyoneAndNoHides && noBlocks ? "everyone" : "checked"
    }

    /// Re-labels my photo files when the label is out of date. Metadata only, never the bytes.
    func syncPhotoAudienceTag() async {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let tag = await photoAudienceTag()
        for path in ["profiles/\(uid).jpg", "profiles/\(uid)-poster.jpg"] {
            let ref = Storage.storage().reference().child(path)
            guard let current = try? await ref.getMetadata() else { continue }   // no such file
            let now = current.customMetadata?[Self.audienceKey]
            guard now != tag else { continue }
            // The server writes finer labels than this phone can (`except`, `contacts`, each with
            // its list of people). Writing `checked` over one of those hid the photo from everybody
            // until the server put its label back, at every launch. `checked` from here only ever
            // closes an `everyone` or labels an unlabelled file; the server owns the rest.
            if tag == "checked", let now, now != "everyone" { continue }
            let update = StorageMetadata()
            update.customMetadata = [Self.audienceKey: tag]
            _ = try? await ref.updateMetadata(update)
        }
    }

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// ⛔ MY OWN ENTRY IN EVERY CHAT'S PHOTO MIRRORS IS KEPT RIGHT BY MY PHONE — 2026-09-25 photo audit.
    ///
    /// Every conversation carries `photos.{uid}` / `posters.{uid}` so a list can draw on its first
    /// frame. Two things left mine missing or stale: a photo change's fan-out is best-effort (a failed
    /// chunk or group write is simply skipped), and a group I was added to by a non-admin never got my
    /// poster (the members-can-add rule does not allow that field). The rules DO let any member write
    /// their own entry, so my phone compares and repairs, per conversation, whenever the list changes.
    ///
    /// ⚠️ NEWER ONLY, NEVER BACKWARDS. `me` is fetched, not listened to, so it can be older than a
    /// change made on my other phone. Each name carries its upload time (`?v=`), so this writes only
    /// when my copy is strictly newer than the mirror's. A removed photo is not healed here for the
    /// same reason (an empty value has no time to compare); `removePhoto` clears every copy itself and
    /// a group I join afterwards reads my empty profile when I am added.
    @ObservationIgnored private var healWritten: [String: String] = [:]   // cid -> the value last attempted, one try each

    func healMyMirrors() async {
        guard let uid = Auth.auth().currentUser?.uid, let me, me.id == uid else { return }
        let photo = me.photoUrl ?? "", poster = me.posterUrl ?? ""
        // ⚠️ PUBLISHED NAMES ONLY. While a new photo uploads, `me` holds the optimistic
        // `https://fariin.local/…` placeholder (see `setPhotoLocallyThenUpload`), which only this
        // phone can draw; written into a mirror it would be a broken photo for everyone else.
        // Only a `fariin-photo://` reference, the one the upload publishes, is ever copied out.
        guard !photo.isEmpty, Self.isPublished(photo) else { return }
        for c in ConversationsRepository.shared.conversations where c.users.contains(uid) {
            var fields: [String: Any] = [:]
            if Self.isNewer(photo, than: c.photos[uid]) { fields["photos.\(uid)"] = photo }
            if !poster.isEmpty, Self.isPublished(poster), Self.isNewer(poster, than: c.posters[uid]) {
                fields["posters.\(uid)"] = poster
            }
            guard !fields.isEmpty else { continue }
            let attempt = "\(photo)|\(poster)"
            guard healWritten[c.id] != attempt else { continue }
            healWritten[c.id] = attempt
            try? await db.collection("conversations").document(c.id).updateData(fields)
        }
    }

    /// `mine` is a strictly later upload than `theirs`, or `theirs` is missing. A legacy download link
    /// with no `v` counts as time zero, so it is always replaced by a private name.
    static func isNewer(_ mine: String, than theirs: String?) -> Bool {
        guard mine != theirs else { return false }
        guard let theirs, !theirs.isEmpty else { return true }
        return version(mine) > version(theirs)
    }

    static func isPublished(_ url: String) -> Bool {
        URL(string: url).flatMap { ProfilePhotoURLProtocol.storagePath($0) } != nil
    }

    static func version(_ url: String) -> Int64 {
        URLComponents(string: url)?.queryItems?.first(where: { $0.name == "v" })?.value.flatMap { Int64($0) } ?? 0
    }

    /// The photo half of Edit Profile's Save, as ONE pass. This replaced uploadPhoto +
    /// uploadPoster called in sequence, which was the owner's "save takes too long": two storage
    /// uploads one after the other, THREE separate conversation sweeps (photo batch, poster
    /// per-doc loop awaited one at a time, then the name's), and a profile re-fetch after each.
    /// Now the two blobs upload IN PARALLEL (wall time = the slower one, not the sum), the user
    /// doc takes both urls in one write, ONE conversation query feeds one combined fan-out, and
    /// the profile is re-fetched once.
    ///
    /// Fan-out shape: 1:1 conversations go in ONE fatal batch — the circle in every chat list is
    /// the point of the save, and 1:1 rules accept any field so the batch cannot be refused for a
    /// rules reason. GROUP docs are written per-doc, best-effort, concurrently: the rules now let
    /// a plain member touch their own names/photos/posters entry (own-uid map diff, deployed
    /// 2026-08-03), but a refusal there must degrade to "that group falls back on the user doc",
    /// never fail the save — and one refused group in a shared batch would have killed the 1:1
    /// writes with it.
    /// SAVE RETURNS AS SOON AS YOUR PROFILE IS ACTUALLY CHANGED, not when every last copy of it has
    /// been rewritten.
    ///
    /// The owner reported Save taking too long a second time, and the shape of it was: encode both
    /// crops at full resolution on the main thread, decode them again to downscale, upload, write the
    /// user document, then QUERY EVERY CONVERSATION, batch-write the one-to-ones, write each group
    /// ONE AT A TIME, and re-fetch the profile — with the sheet held open on a spinner through all
    /// of it.
    ///
    /// Only the first half of that is your profile changing. The conversation `photos` map is a
    /// denormalised copy, kept so a chat list can draw the right avatar on its first frame before the
    /// user document arrives; nobody is looking at it in the second Save takes, and the disk cache is
    /// already seeded with the new picture before any URL is published. So the sweep and the re-fetch
    /// were moved off the path you wait on. If the sweep fails, the user document is still right and
    /// every screen still resolves the correct photo, one round trip later instead of none.
    func uploadProfileImages(circle: UIImage, poster: UIImage?) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        // Off the main actor: this is the resize and the only JPEG encode either crop gets.
        // ⚠️ THE CIRCLE IS NOT A POSTER AND MUST NOT BE UPLOADED LIKE ONE. Both crops went over at
        // 1280 and quality 0.85, and the two upload in parallel, so what you wait on is the LARGER
        // of them — but the circle is never drawn above 120pt (360px on a 3x screen), so more than
        // half of every profile save was bytes for pixels no screen ever shows. 640 is still nearly
        // double what the biggest circle needs.
        //
        // The poster keeps its 1280, because that one IS drawn full width. Its quality comes down to
        // 0.78: the bottom half of it is deliberately blurred into the page, and the top half at 0.78
        // is indistinguishable at this size while costing roughly a third less to send.
        let encoded = await Task.detached(priority: .userInitiated) { () -> (Data?, Data?) in
            (Self.squareJPEG(circle, maxSide: 640, quality: 0.8),
             poster.flatMap { Self.squareJPEG($0, maxSide: 1280, quality: 0.78) })
        }.value
        guard let circleData = encoded.0 else { return }
        let posterData = encoded.1

        let circleURL: String
        var posterURL: String?
        if let posterData {
            async let c = putJPEG(circleData, path: "profiles/\(uid).jpg")
            async let p = putJPEG(posterData, path: "profiles/\(uid)-poster.jpg")
            (circleURL, posterURL) = try await (c, p)
        } else {
            circleURL = try await putJPEG(circleData, path: "profiles/\(uid).jpg")
        }

        // Seed the cache BEFORE publishing the URLs: every AvatarView cache-hits the new
        // photo the instant photoUrl lands — no re-download, no placeholder blink. Also
        // covers the change-photo case where the URL stays identical (same storage path)
        // and a stale cached image would otherwise keep showing.
        if let ui = UIImage(data: circleData) { DiskImageCache.shared.store(ui, data: circleData, for: circleURL) }
        if let posterURL, let posterData, let ui = UIImage(data: posterData) {
            DiskImageCache.shared.store(ui, data: posterData, for: posterURL)
        }

        // ⛔ THE COVER TRAVELS WITH THE RECORD, exactly as a story's does. Written in the SAME
        // document write as the url, so there is no window where an account is known to have a
        // photograph and has nothing of it to draw — which is the whole bug: opening somebody's
        // profile straight after they changed their picture showed the big letter on flat colour
        // until the download finished. About 400-700 bytes.
        // The blurry cover is readable by anyone who can read the user record, so it is only
        // published when the photo is public to everyone (see `PhotoPrivacy.publishesCover`).
        let cover = await PhotoPrivacy.shared.publishesCover() ? StoriesService.blurThumbBase64(circleData) : ""
        var userFields: [String: Any] = ["photoUrl": circleURL, "photoThumb": cover]
        if let posterURL { userFields["posterUrl"] = posterURL }
        try await db.collection("users").document(uid).setData(userFields, merge: true)
        // Saved, so it joins the Edit Photo page's Recents (owner, 2026-09-25). The full crop, not
        // the 640 upload, so picking it again later still gives the poster a sharp picture.
        let saved = poster ?? circle
        Task.detached(priority: .utility) { ProfilePhotoHistory.record(saved, uid: uid) }

        // EVERYTHING BELOW HAPPENS BEHIND THE DISMISS. See the note on this function for why it is
        // safe: the user document above is the source of truth and it has already landed.
        var convFields: [String: Any] = ["photos.\(uid)": circleURL]
        if let posterURL { convFields["posters.\(uid)"] = posterURL }
        let fields = convFields
        Task { [weak self] in
            guard let self else { return }
            do {
                let snap = try await self.db.collection("conversations")
                    .whereField("users", arrayContains: uid).getDocuments()
                let groups = snap.documents.filter { ($0.data()["type"] as? String) == "group" }
                let oneToOnes = snap.documents.filter { ($0.data()["type"] as? String) != "group" }
                // 2026-09-24 fix-all #228: chunked at 450 like `removePhoto` and the name fan-out.
                // One batch past Firestore's 500-write cap threw, and the throw also skipped every
                // group below. Best-effort per chunk: a failed chunk leaves a stale copy only.
                for start in stride(from: 0, to: oneToOnes.count, by: 450) {
                    let batch = self.db.batch()
                    for d in oneToOnes[start..<min(start + 450, oneToOnes.count)] {
                        batch.updateData(fields, forDocument: d.reference)
                    }
                    try? await batch.commit()
                }
                // Concurrently, not one after another. A member of fifteen groups was waiting for
                // fifteen sequential round trips; they do not depend on each other.
                await withTaskGroup(of: Void.self) { g in
                    for d in groups {
                        g.addTask { try? await d.reference.updateData(fields) }
                    }
                }
            } catch {
                // A failed sweep costs a stale denormalised copy, not a wrong profile. Every screen
                // still resolves the real photo from the user document.
            }
            // On the main actor explicitly. This used to be reached from a caller that was already
            // there; now it is not, and `me` is observed by SwiftUI.
            // 2026-09-24 audit: SAME ACCOUNT GUARD AS loadMine. This finishes long after the dismiss;
            // a sign-out or deletion in between wiped `me`, and publishing here brought the departed
            // account's profile back. And a failed read keeps `me` rather than blanking it.
            let fresh = await self.fetch(uid)
            await MainActor.run {
                guard Auth.auth().currentUser?.uid == uid else { return }
                self.me = fresh ?? self.me
            }
        }
    }

    /// Notification preferences the PUSH SERVER reads per recipient (onNewMessage):
    /// preview = show sender name in the push; sound = bundled tone name ("default" = system).
    func setNotifPrefs(preview: Bool? = nil, sound: String? = nil) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        var data: [String: Any] = [:]
        if let preview { data["notifPreview"] = preview }
        if let sound { data["notifSound"] = sound }
        guard !data.isEmpty else { return }
        try await db.collection("users").document(uid).setData(data, merge: true)
    }

    /// Remove the profile photo entirely (back to the initials avatar) — the mirror of
    /// uploadPhoto: clear users.photoUrl, clear my photos.{uid} in every conversation,
    /// and delete the storage object so the old image is really gone, not just unlinked.
    func removePhoto() async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        // BOTH CROPS, EVERYWHERE. This used to clear only `photoUrl` and `photos.{uid}`, and the
        // poster is a SECOND stored image with its own field, its own conversation mirror and its
        // own file — so removing your picture left a full `posterUrl` behind, and everyone else's
        // copy of your profile still described you as somebody with a photo. That is what opened the
        // tall header on people who had no picture at all, and the header then corrected itself a
        // beat later when the load came back empty (owner: "after a few seconds they switch back").
        // A half-cleared record is the bug; clearing all of it is the fix.
        try await db.collection("users").document(uid)
            .setData(["photoUrl": "", "posterUrl": "", "photoThumb": ""], merge: true)

        let snap = try await db.collection("conversations")
            .whereField("users", arrayContains: uid).getDocuments()
        let fields: [String: Any] = ["photos.\(uid)": "", "posters.\(uid)": ""]
        // 1:1s in one batch (any-field rules, cannot be refused); GROUPS per document and
        // best-effort, because their rules whitelist fields and one refusal must not roll back the
        // 1:1 clears — the same split `uploadProfileImages` makes for the same reason.
        let groups = snap.documents.filter { ($0.data()["type"] as? String) == "group" }
        let oneToOnes = snap.documents.filter { ($0.data()["type"] as? String) != "group" }
        // Chunked at 450 and best-effort (2026-09-24 audit): one batch threw past Firestore's
        // 500-write cap and failed the removal after the profile itself was already cleared.
        for start in stride(from: 0, to: oneToOnes.count, by: 450) {
            let batch = db.batch()
            for d in oneToOnes[start..<min(start + 450, oneToOnes.count)] {
                batch.updateData(fields, forDocument: d.reference)
            }
            try? await batch.commit()
        }
        for d in groups { try? await d.reference.updateData(fields) }

        // Best-effort: a failed storage delete must not leave the profile half-updated.
        try? await Storage.storage().reference().child("profiles/\(uid).jpg").delete()
        try? await Storage.storage().reference().child("profiles/\(uid)-poster.jpg").delete()

        let fresh = await fetch(uid)
        // 2026-09-24 audit: same-account guard as loadMine; a sign-out during the sweep wiped `me`.
        guard Auth.auth().currentUser?.uid == uid else { return }
        me = fresh ?? me   // nil on a failed read must not blank `me` — see refreshMe
    }

    /// ⛔ RUN AFTER ANY CHANGE TO WHO MAY SEE MY PHOTO — 2026-09-25, photo privacy. The audience or
    /// the Hide From list changed, so:
    ///  1. the photo gets a NEW private name (same files, new `v`). Every viewer's cached copy is
    ///     keyed by the old name, so the next draw misses the cache and `storage.rules` is asked
    ///     again; someone who may no longer see it gets the initial instead;
    ///  2. the blurry cover is published or withdrawn to match (`PhotoPrivacy.publishesCover`);
    ///  3. the copies in every conversation are updated, as a photo change does.
    /// An account still on an old public download link is moved to a private name by this too.
    /// ⛔ RETRIED, NOT BEST-EFFORT ONCE — owner, 2026-09-27: "when I hide my photo and show it
    /// again, does it work". The new name is what makes every viewer ask the rules again instead of
    /// trusting the refusal they got while it was hidden; this gave up silently on one failed read
    /// or write, and the photo stayed "hidden" for them. Three tries, 2s and 6s apart. A photo that
    /// is genuinely not there is an answer, not a failure, and ends it.
    func republishPhoto() async {
        // Every photo-audience or Hide From change comes through here: the file's label follows.
        defer { Task { await self.syncPhotoAudienceTag() } }
        for delay in [0.0, 2.0, 6.0] {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            if await republishPhotoOnce() { return }
        }
    }

    private func republishPhotoOnce() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        guard let current = await fetch(uid) else { return false }
        guard let oldCircle = current.photoUrl, !oldCircle.isEmpty else { return true }
        let v = Self.nowMs()
        let circle = ProfilePhotoURLProtocol.reference(path: "profiles/\(uid).jpg", version: v)
        let poster = (current.posterUrl ?? "").isEmpty
            ? nil : ProfilePhotoURLProtocol.reference(path: "profiles/\(uid)-poster.jpg", version: v)

        // My own screens keep drawing without a blink: the bytes I already hold move to the new name.
        var circleData = await DiskImageCache.shared.rawData(for: oldCircle)
        if circleData == nil, let u = URL(string: circle) {
            circleData = try? await MediaSession.shared.data(from: u).0
        }
        if let d = circleData, let ui = UIImage(data: d) { DiskImageCache.shared.store(ui, data: d, for: circle) }
        if let oldPoster = current.posterUrl, let poster,
           let d = await DiskImageCache.shared.rawData(for: oldPoster), let ui = UIImage(data: d) {
            DiskImageCache.shared.store(ui, data: d, for: poster)
        }

        let cover = await PhotoPrivacy.shared.publishesCover()
            ? (circleData.map { StoriesService.blurThumbBase64($0) } ?? "") : ""
        var userFields: [String: Any] = ["photoUrl": circle, "photoThumb": cover]
        if let poster { userFields["posterUrl"] = poster }
        do {
            try await db.collection("users").document(uid).setData(userFields, merge: true)
        } catch {
            debugLog("[photoPrivacy] republish failed: \(error.localizedDescription)")
            return false
        }

        var fields: [String: Any] = ["photos.\(uid)": circle]
        if let poster { fields["posters.\(uid)"] = poster }
        if let snap = try? await db.collection("conversations")
            .whereField("users", arrayContains: uid).getDocuments() {
            // Same split as a photo change: one refused group write must not sink a whole batch.
            let groups = snap.documents.filter { ($0.data()["type"] as? String) == "group" }
            let oneToOnes = snap.documents.filter { ($0.data()["type"] as? String) != "group" }
            for start in stride(from: 0, to: oneToOnes.count, by: 450) {
                let batch = db.batch()
                for d in oneToOnes[start..<min(start + 450, oneToOnes.count)] {
                    batch.updateData(fields, forDocument: d.reference)
                }
                try? await batch.commit()
            }
            for d in groups { try? await d.reference.updateData(fields) }
        }
        if let refreshed = await fetch(uid), Auth.auth().currentUser?.uid == uid { me = refreshed }
        return true
    }
}

/// 2026-09-24 fix-all #136: THE PHOTO CHANGE THAT HAS NOT LANDED YET, ON DISK. The optimistic path
/// shows the new picture at once and uploads behind it; a kill in between used to lose the change
/// with no error, because the only copy was in memory. Written before the upload starts, cleared
/// when it lands or is reported as failed, and replayed by `ProfileStore.loadMine` on the next
/// launch for the same account only. Application Support, excluded from backup, like the image cache.
enum PendingProfilePhoto {
    private static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingProfilePhoto", isDirectory: true)
    }
    private static var uidFile: URL { dir.appendingPathComponent("uid.txt") }
    private static var circleFile: URL { dir.appendingPathComponent("circle.jpg") }
    private static var posterFile: URL { dir.appendingPathComponent("poster.jpg") }

    static func save(uid: String, circle: UIImage, poster: UIImage?) {
        guard let c = circle.jpegData(compressionQuality: 0.9) else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var d = dir
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? d.setResourceValues(rv)
            try c.write(to: circleFile, options: .atomic)
            if let p = poster?.jpegData(compressionQuality: 0.9) { try p.write(to: posterFile, options: .atomic) }
            // The uid goes last: its presence is what marks the set complete.
            try Data(uid.utf8).write(to: uidFile, options: .atomic)
        } catch {
            try? fm.removeItem(at: dir)
        }
    }

    /// The pending change for `uid`, or nil. A set left by another account is dropped.
    static func load(uid: String) -> (circle: UIImage, poster: UIImage?)? {
        guard let owner = try? String(contentsOf: uidFile, encoding: .utf8) else { return nil }
        guard owner == uid,
              let circle = (try? Data(contentsOf: circleFile)).flatMap(UIImage.init(data:)) else {
            clear(); return nil
        }
        let poster = (try? Data(contentsOf: posterFile)).flatMap(UIImage.init(data:))
        return (circle, poster)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: dir)
    }
}

/// uid -> @username for every profile this phone has read, on disk, so the chat list's search can
/// match "@name" on the keystroke even after a relaunch (`ProfileStore.known` is memory only).
/// Public information; still cleared with the session. A lock, not an actor, for the same reason
/// as `CallPrivacyIndex`: it is read during a synchronous filter and written from async fetches.
enum HandleIndex {
    private static let key = "handleIndex.v1"
    private static let cap = 5000
    private static let lock = NSLock()
    private static var map: [String: String] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
    private static var saveQueued = false

    static func record(uid: String, handle: String) {
        guard !uid.isEmpty, !handle.isEmpty else { return }
        lock.lock()
        if map[uid] == handle { lock.unlock(); return }
        if map.count >= cap { map.removeAll() }
        map[uid] = handle
        let schedule = !saveQueued
        saveQueued = true
        lock.unlock()
        // Many profiles arrive together (a member list, a search answer): one write for all of them.
        if schedule { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { save() } }
    }

    /// The account no longer has a @username (removed, or the account deleted it with itself).
    static func remove(uid: String) {
        guard !uid.isEmpty else { return }
        lock.lock()
        guard map.removeValue(forKey: uid) != nil else { lock.unlock(); return }
        let schedule = !saveQueued
        saveQueued = true
        lock.unlock()
        if schedule { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { save() } }
    }

    static func handle(_ uid: String) -> String? {
        guard !uid.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        return map[uid]
    }

    private static func save() {
        lock.lock()
        let copy = map
        saveQueued = false
        lock.unlock()
        UserDefaults.standard.set(copy, forKey: key)
    }

    static func wipe() {
        lock.lock()
        map = [:]
        saveQueued = false
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: key)
    }
}
