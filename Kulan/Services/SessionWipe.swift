import Foundation
import UserNotifications
import FirebaseAuth
import FirebaseFirestore
import StoryUI

/// Every piece of account-scoped state that lives on this DEVICE, wiped in one place.
/// Called on sign-out and account deletion — the singletons otherwise outlive the
/// account, so a NEW sign-up on the same phone saw the previous account's chat list,
/// stories and call log (and silently reused its E2EE keypair). Firestore's own disk
/// cache is safe to keep: its queries are uid-scoped, so the new account matches none
/// of the old documents.
@MainActor
enum SessionWipe {
    /// What a sign-out would throw away that never left this phone: queued messages and drafts.
    /// nil when there is nothing. Read BEFORE the wipe; Log Out and the session-ended notice say it.
    static func unsentSummary() -> String? {
        let unsent = SendQueue.pendingCount
        let drafts = Drafts.shared.map.values.filter { !$0.isEmpty }.count
        var parts: [String] = []
        if unsent > 0 { parts.append(unsent == 1 ? "1 unsent message" : "\(unsent) unsent messages") }
        if drafts > 0 { parts.append(drafts == 1 ? "1 draft" : "\(drafts) drafts") }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    /// What every sign-out does while it still has auth: stop pushes and call rings, drop this phone's
    /// row in Devices, go offline, end any call. ⛔ BOUNDED, now about 3 s (bug search 2026-11-01, was 20 s): Firestore
    /// writes never finish offline, so Log Out sat on "Signing Out..." for ever and the only way out
    /// was to kill the app, still signed in. A tighter limit would drop these on a weak signal; with
    /// no signal they cannot run at all, and the account still leaves this phone.
    ///
    /// ⛔ BOUND TO THE LEAVING ACCOUNT (2026-11-07, log out then log in to another account froze):
    /// when the cap fired the steps kept running, so a late "offline" or device delete could land
    /// after the next account had signed in, and the step functions read whoever was signed in by
    /// then. Now the uid is taken once, here; the cap cancels the steps, and each step runs only
    /// while that same uid is still signed in (the steps check it again themselves via `onlyFor`).
    @MainActor static func cleanUpBeforeSignOut() async {
        let uid = Auth.auth().currentUser?.uid
        // F-8: cleared only when the token removal lands; still set after the cap = delete the token.
        if uid != nil { Push.markRetire() }
        let (finished, done) = AsyncStream.makeStream(of: Void.self)
        let steps = Task { @MainActor in
            defer { done.yield(); done.finish() }
            guard let uid else {
                // Nobody signed in: only the handset's own jobs (topics, a call still up).
                OfficialPushTopics.leaveAll()
                await endCallsBeforeSignOut()
                return
            }
            let stillOurs = { !Task.isCancelled && Auth.auth().currentUser?.uid == uid }
            guard stillOurs() else { return }
            // In parallel (loading audit 2026-11-17): the four steps touch different documents and
            // none needs another's answer, so the wait is the slowest one, not the sum. Each step
            // still checks the uid itself (`onlyFor`).
            await withTaskGroup(of: Void.self) { group in
                group.addTask { if await Push.unregister(onlyFor: uid) { Push.clearRetire() } }
                group.addTask { await DeviceRegistry.shared.removeThisDevice(onlyFor: uid) }
                group.addTask { await PresenceService.set(online: false, onlyFor: uid) }
                // audit M-015: before signOut the rules still allow the end write. It ends the
                // calls at once and then waits up to about 3 s for the writes on its own.
                group.addTask { await endCallsBeforeSignOut() }
                await group.waitForAll()
            }
            if !stillOurs() { DiagLog.add("sign-out cleanup: account changed or capped") }
        }
        // ⛔ About 3 s, not 20 (loading audit 2026-11-17): with the steps in parallel a working
        // connection finishes well inside this; a dead one could not run them at any length.
        let cap = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            steps.cancel()
            done.yield(); done.finish()
        }
        for await _ in finished { break }
        cap.cancel()
        Push.finishRetire()
    }

    /// Set while a gate screen's Log Out runs (region block, two-step, restore).
    private static var gateSignOutRunning = false

    /// The plain Log Out of the gate screens, one at a time (bug hunt K-8). Nothing changes on
    /// screen during the cleanup, so people tap again, and the second run read uid = nil after the
    /// first had signed out and wiped the kept 1:1 media, the only copy. Now the uid is read once
    /// before any await and a second tap is ignored. With Auth already empty the uid captured at
    /// sign-in is used; with no uid at all the caches and settings still go (no media is kept), so
    /// nothing reaches the next account. Returns false only for an ignored second tap.
    @discardableResult
    static func gateSignOut(_ signOut: @MainActor () async -> Void) async -> Bool {
        guard !gateSignOutRunning else { return false }
        gateSignOutRunning = true
        defer { gateSignOutRunning = false }
        let known = Auth.auth().currentUser?.uid ?? AuthService.shared.uid
        guard let leaving = known, !leaving.isEmpty else {
            await signOut()
            wipeAccountData()
            return true
        }
        LiveLocationSharer.shared.stop(cid: nil)
        await cleanUpBeforeSignOut()
        await signOut()
        // A sign-out, not a deletion: keep the media for their return.
        wipeAccountData(keepingMediaFor: leaving)
        return true
    }

    /// audit M-015, 2026-10-07: every sign-out path ran `Auth.signOut()` BEFORE the wipe ended the
    /// call, so the 1:1 "ended" write, the chat record and the live-row cleanup were all refused by
    /// the rules (no auth any more) and the other phone sat on a dead line. The callers now call this
    /// first, while we are still signed in: it ends the 1:1, the group/link call and any group ring,
    /// then waits a short, bounded time for those writes to reach the server. Nothing to end = no wait.
    static func endCallsBeforeSignOut() async {
        let oneToOne = CallService.shared.state != .idle && CallService.shared.state != .ended
        let group = GroupCallService.shared
        let inGroup = group.isActive || group.connecting || group.waitingForApproval
        if oneToOne { CallService.shared.endLocally() }   // 1:1 audit r2 C6, 2026-10-08: my end, not a system end
        endGroupCall()
        guard oneToOne || inGroup else { return }
        // `hangUp` hands the record to a Task that reads the row before writing it, and the group
        // leave runs in its own Task, so give those a moment to queue (and the group one to finish,
        // so the wipe's own net does not run `end()` a second time), then wait for the pending
        // writes. Capped at about 3 s in all so a dead network cannot hold the sign-out.
        let deadline = Date().addingTimeInterval(3)
        try? await Task.sleep(nanoseconds: 800_000_000)
        while inGroup, group.isActive || group.connecting || group.waitingForApproval, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let left = UInt64(max(0.2, deadline.timeIntervalSinceNow) * 1_000_000_000)
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask { try? await FirestoreHub.db.waitForPendingWrites() }
            tasks.addTask { try? await Task.sleep(nanoseconds: left) }
            await tasks.next()
            tasks.cancelAll()
        }
    }

    /// audit M-015, 2026-10-07: the group side of the teardown, shared by both paths above.
    private static func endGroupCall() {
        let group = GroupCallService.shared
        if group.isActive || group.connecting || group.waitingForApproval { group.end() }
        // A group ring still up on CallKit for this account. This ends it quietly (no decline is
        // sent, the room is just remembered as finished), which is what a sign-out should do.
        GroupCallRinging.shared.oneToOneTookOver()
    }

    /// `keepingMediaFor`: a plain Sign Out passes the account's uid, and its received photos,
    /// videos and voice notes stay on the phone for when it signs back in — see `claimKeptMedia`.
    /// Everything else (deletion, a revoked device) passes nil and the media goes now.
    static func wipeAccountData(keepingMediaFor keptUid: String? = nil) {
        // A live call does not survive its account (2026-09-24 audit): signing out mid-call left
        // the audio, the call record and CallKit running under nobody.
        if CallService.shared.state != .idle { CallService.shared.endLocally() }   // 1:1 audit r2 C6, 2026-10-08
        VideoPiP.shared.stopFloating()   // a floating video does not outlive its account (2026-11-28)
        // audit M-015, 2026-10-07: the group/link call too. Only the 1:1 was ended here, so a
        // group call kept its room connected with the mic (and camera) live under nobody, and the
        // next account on this phone was refused every call as "busy". `end()` also withdraws a
        // knock still waiting at a link's door. The callers now run `endCallsBeforeSignOut()`
        // first, while the writes are still allowed; this stays as the net for any other path.
        endGroupCall()
        // A live location share ends with its account (bug hunt J-37): the GPS and the blue pill
        // kept running after a remote sign-out.
        LiveLocationSharer.shared.stop(cid: nil)
        // A Back Up Now waiting for Wi-Fi, or running, ends with its account (bug hunt K-9).
        ChatBackupRunner.shared.reset()
        // The call screen's cached names and photos passed this account's privacy check
        // (audit M-079 follow-up, verifier V4): the next account must not see them.
        GroupCallStage.clearPeerProfiles()
        // Nor does a voice note (owner, 2026-09-29: "I play a voice message, log out, and it keeps
        // playing"). The engine outlives every screen on purpose; it must not outlive the account.
        VoiceNotePlayer.shared.dismiss()
        InAppNotify.shared.reset()
        // The previous account's imported wallpaper photos, per-chat wallpapers and custom colours
        // showed in the next account's pickers (2026-09-24 audit).
        WallpaperStore.shared.reset()
        // And the blurred / header copies made from them, in memory and in Caches (2026-11-11).
        WallpaperBlur.wipe()
        ChatColorStore.shared.reset()
        BubbleStyles.removeChatOverrides()   // each chat's own bubble style (2026-11-07)
        BubbleStyles.removeAccountKeys()     // the all-chats style, decorations, team flag
        // Save to Photos and its saved-list are this account's choice, not the phone's.
        UserDefaults.standard.removeObject(forKey: AutoSaveToPhotos.defaultsKey)
        UserDefaults.standard.removeObject(forKey: AutoSaveToPhotos.defaultsKey + ".done")
        UserDefaults.standard.removeObject(forKey: AutoSaveToPhotos.sinceKey)   // audit L24
        AutoSaveToPhotos.removeChatChoices()   // the per-chat overrides (2026-10-18), their start dates too
        ChatService.clearSharedMediaCache()
        ConversationsRepository.shared.reset()
        StoriesRepository.shared.reset()
        CallsRepository.shared.reset()
        CallLinkService.shared.reset()   // saved call links are per account
        ScheduledMessages.shared.reset()   // this account's waiting messages (owner 2026-11-28)
        // The official channel and the admin rights that go with it are per-account: the next person
        // to sign in on this phone must not inherit the last one's read watermark, their mute, or —
        // the sharp one — their admin permissions, which would put a live Send Announcement screen in
        // a stranger's Settings until the listener caught up.
        OfficialChannelStore.shared.reset()
        OfficialStories.shared.reset()   // the Fariin row in Stories: this account's answer only
        // Its launch copy is a separate key and `reset()` does not touch it — it is per-uid, but the
        // next account should not inherit a row at all, not even for the frame before its own
        // listeners answer.
        OfficialChannelStore.clearCachedEntry()
        AdminStore.shared.reset()
        OfficialConfig.shared.stop()
        // The limits listener goes with it. Its VALUES are left where they are on purpose — they
        // describe the app rather than the person, so there is nothing here for the next account on
        // this phone to inherit, and dropping them would put a raised limit back to the shipped one
        // for the gap between this sign-out and the next snapshot. Which tier they resolve to is
        // read live off `ProfileStore.me`, and that is nil'd a few lines below.
        AppLimits.shared.stop()
        MsgPolicy.shared.stop()   // owner 2026-10-18: my override goes with the account
        RemoteFeatures.shared.stop()   // saved switches stay: they describe the app, not the person
        ConfigClient.shared.stop()     // per-account cache stays on disk; live values back to defaults
        PlusStore.shared.stop()        // Fariin Plus: state and badges are this account's only
        PlusRewatch.clear()            // story rewatch numbers: this account's stories only
        PlusBubbleStore.shared.clear() // my Fariin Plus bubble style: this account's only
        SendEffects.reset()            // which message effects this account has already seen
        AvatarVideoIndex.shared.clear() // video profile pictures this account was allowed to fetch
        ChatFoldersStore.shared.clear()   // Plus chat folders: memory and this phone's copy (the server keeps them)
        // The story audiences are a list of the last person's friends by name, mirrored to disk so
        // the share sheet can open instantly. Left behind, the next account's Share Story sheet
        // would open holding a stranger's custom lists.
        StoryAudienceStore.shared.clear()
        // Glow is the same class of leak, one step worse: these are two sets of uids naming people
        // the PREVIOUS account has a relationship with. Left behind, the next account's Glowers
        // audience would resolve to a stranger's people and post to them.
        GlowService.shared.stop()
        ActivityStore.shared.wipe()   // 2026-11-09: the Activity page's items, the chat-list row and its pin
        // And the grid built FROM those uids, which is a file on disk naming the previous account's
        // glow people and holding their photographs. It is keyed per account so a stranger could not
        // read it anyway, but a signed-out account's own cache has no reason to outlive the session,
        // and clearing it is also what puts the first-run skeleton back for whoever signs in next.
        GlowStoriesCache.clear()
        ExploreCache.wipe()   // 2026-11-11: Explore's kept channel and group lists, every account's
        OfficialViewersCache.clear()   // 2026-11-17: official story viewers (staff-only list)
        MessageSearch.kept = nil   // 2026-11-17: the global search's kept index (decrypted text)
        GroupDirectory.PreviewDisk.wipe()   // 2026-11-17: kept public group pages (member/requested are mine)
        QuotesCache.shared.wipe()   // 2026-11-15: the Quotes sheet's kept first pages
        ChatHistoryPreloader.shared.stopAll()
        RowPlanStore.removeAllChats()
        ThreadMessageCache.shared.removeAll()   // decrypted messages
        ChannelHistoryStore.shared.removeAll()   // 2026-11-09: channel stores (decrypted posts), memory + disk
        NewsSession.wipeAll()   // 2026-12-02 News: the Added window, thumbnails, every account's News folder
        GalleryCache.removeAll()   // 2026-10-17: All Media's decrypted items, memory + disk
        StickerStore.shared.wipe() // 2026-10-17: my made stickers + recents belong to the account
        ProfileStore.shared.me = nil
        ProfileStore.shared.stopPrivacySync()   // 2026-09-24 decision D11: stop mirroring this account's privacy
        ProfileStore.shared.cancelPhotoJobs()   // bug hunt K-39: a queued photo change never runs as the next account
        BlockList.shared.stop()                 // 2026-09-24 decision D8: the account's block list goes with it
        // The name Apple handed over at the last sign-up (audit 2026-09-24). Nothing cleared it, so
        // an account that signed up with Apple and left before onboarding had its real name prefilled
        // into the NEXT account's onboarding on this phone.
        AuthService.shared.pendingDisplayName = nil
        Drafts.shared.clear()                   // unsent plaintext
        PlayedVoice.shared.clear()
        ContactNames.shared.clear()
        // Who has a profile photo, and who may see it — both are answers about OTHER people, read
        // through the last account's contact relationships. The next account must ask again.
        ProfilePhotoIndex.reset()
        // Quote cards and replies pages are answers to THIS account's access (2026-11-06 audit).
        Task { @MainActor in QuoteStore.shared.reset(); RepliesModel.reset() }
        ProfilePhotoLoader.shared.reset()       // and the avatars drawn for it (memory; disk goes below)
        Task { @MainActor in PhotoPrivacy.shared.reset() }   // my Hide From list: never the next account's
        Task { @MainActor in DeliveryReceipts.reset() }      // which chats this account confirmed
        SendQueue.removeAll()                   // queued unsent plaintext
        PendingOutbox.removeAll()               // forwarded bubbles waiting for a chat to be opened
        StoryOutbox.removeAll()                 // unfinished story posts — never inherited
        VideoStoryOutbox.removeAll()            // and unfinished video posts, clips included
        // ⛔ THE RECEIVED MEDIA IS THE ONLY COPY — owner, 2026-09-26: "when I log out and log in
        // again I lose my messages. Never lose my messages." Under the mailman model the server
        // deletes a delivered 1:1 photo, video or voice note once this phone has it, so these three
        // caches are not caches: wiping them on an ordinary Sign Out destroyed that history for good,
        // and signing back in could not bring it back. The Keychain key already survives sign-out
        // per account for the same reason. The media now does too: kept, and wiped only if a
        // DIFFERENT account signs in next (`claimKeptMedia`), or right here on deletion/revocation.
        if let keptUid, !keptUid.isEmpty {
            UserDefaults.standard.set(keptUid, forKey: keptMediaKey)
        } else {
            wipeReceivedMedia()
        }
        // ⛔ AND THE THREE DECRYPTED STORES THIS LIST COULD NOT SEE. Each one was missed for the
        // same reason: the two lines above name the caches that hold RECEIVED media, and these hold
        // the same content by another route.
        //
        //   · The recorded-but-unsent voice note. It is parked to disk when you leave a chat mid
        //     recording, and it is not "decrypted" — it was NEVER encrypted. The account it belongs
        //     to could be signed out and the next person still had the audio.
        //   · The in-flight folder, same story for a note whose upload had not finished.
        //   · The in-chat search corpus: decrypted message TEXT in a process-lifetime static. It
        //     outlives the screen, so a signed-out phone kept the last-searched conversations
        //     readable in memory for the life of the process.
        AudioRecorder.wipeAllDrafts()
        MessageSearch.invalidateAll()
        // ⛔ THE PHOTOS. This list named the decrypted audio and video caches and never the image one,
        // so every decrypted chat photo — up to a 250 MB budget — survived sign-out and the next
        // account's whole session. The new account cannot reach them through the UI, because files
        // are named by a hash of a URL it never learns, but the bytes are there and readable by
        // anything with file access. `wipeEverything` rather than `clear`, because the owned tier is
        // deliberately spared by every cache-management path — and an account leaving the device is
        // not cache management.
        // (The decrypted photos are wiped with the other received media above — or kept with it.)
        // ⛔ AND THE STAGED UPLOADS. `PendingUploadStore` sits beside the three outboxes above and was
        // missed: it holds the previous account's staged ciphertext and its private upload addresses,
        // and the resume-at-launch path would hand them to whoever signs in next, under their
        // credentials, retrying forever because a job that cannot finish is kept for the next launch.
        PendingUploadStore.removeAll()
        SendCancel.removeAll()   // the cancelled-send list names this account's messages
        // Audit H9: the Add files page keeps plain copies of every file this account sent, and
        // opening, sending, retrying, sharing and exporting leave plain copies in tmp. None of them
        // is the only copy of anything, and none is the next account's.
        FileRecents.wipeAll()
        removeTempCopies()
        // Audit M3: the diagnostic log is this account's trail, never to be uploaded under the next.
        DiagLog.wipe()
        // Audit M19: the stories the leaving account could see, close-friends ones included: the
        // 1 GB URLCache the viewer reads first, its own photo and clip folders, and the decoded
        // photos and frames in memory. All re-downloadable, so a plain Sign Out takes them too.
        URLCache.shared.removeAllCachedResponses()
        // The tray's own downloads first (audit M19 check): a clip that landed after the wipe was
        // written back into the story cache, under the next account.
        StoryPrefetcher.cancelAll(stopTransfers: true)
        StoryStorage.removeAll()
        // The story cards and covers in the image cache, which a plain Sign Out otherwise keeps.
        DiskImageCache.shared.removeStoryEntries()
        StoryVideoFrames.clearAll()
        AppRouter.shared.pendingChatId = nil
        AppRouter.shared.pendingChatName = nil
        AppRouter.shared.pendingChatPhoto = nil
        AppRouter.shared.pendingInviteCode = nil
        AppRouter.shared.pendingUserHandle = nil   // 2026-09-24 decision D4: same as the invite code
        AppRouter.shared.pendingUserHandleIsName = false   // L-48
        AppRouter.shared.pendingStoryId = nil
        AppRouter.shared.pendingStoryHandle = nil
        AppRouter.shared.pendingStoryPush = nil   // a story push tapped for the account that left
        AppRouter.shared.pendingPostLink = nil
        AppRouter.shared.pendingPublicGroup = nil  // 2026-10-19 groups v2: a public group's join page
        // Audit X14: the reply, quote and message intents too. `pendingQuote` has no time limit, so the
        // next account could open that chat with the old account's quote above its composer.
        AppRouter.shared.pendingRepliesPost = nil
        AppRouter.shared.pendingReplyTarget = nil
        AppRouter.shared.pendingOpenMid = nil
        AppRouter.shared.pendingMessageId = nil
        AppRouter.shared.pendingQuote = nil
        AppRouter.shared.pendingForward = nil   // a staged forward is the old account's messages
        AppRouter.shared.pendingVoiceNoteCid = nil   // bug hunt K-70: never starts the mic for the next account
        Task { @MainActor in LiveGroupCalls.shared.stopAll() }   // 2026-10-20 live calls on the Calls tab
        ThreadRepository.clearCuts()   // 2026-10-20 chat history cut-offs, per account
        HandleIndex.wipe()   // 2026-12-01 the search's on-disk uid -> @username map
        // 2026-09-24 audit: the signed-out account's notifications and badge. Left behind, the icon
        // kept showing its unread count on the Welcome screen, and a banner still in Notification
        // Center could be tapped under the NEXT account and open a chat that account is not in.
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
        NotificationCleaner.forgetBadge()
        wipeAccountPrefs()
        CallPrivacyIndex.clear()                // who-refuses-calls is per-account too
        VerificationIndex.clear()               // and who is verified — the next account starts blank
        SafetyKeyLog.wipe()                     // whose key we have seen: per account, never inherited
        ProfilePhotoHistory.wipe()              // past profile photos: never shown to the next account
        // The launch cache. A plain Sign Out keeps the leaving account's OWN copy: the list is loaded
        // per uid, so nobody else can be handed it, and `claimKeptMedia` wipes it before a different
        // account's first frame. Signing back in then draws the list at once, the way the reference
        // apps draw from their local store, instead of a skeleton and then "…" (owner, 2026-09-26).
        // Deletion and revocation pass nil and take every copy, as before.
        ConversationsDiskCache.shared.wipeAll(keeping: keptUid)
        Crypto.shared.wipeIdentity()            // fresh keypair for the next account
    }

    /// Audit H9: the plain copies of files in tmp, by the names their writers give them: a document
    /// opened ("open-"), sent ("sent-file-"), waiting for Resend ("pending-file-", "pending-video-"),
    /// shared ("share-"), exported from Photos ("photo-files"), a one-time voice note ("voice-once-")
    /// and the account's data export ("FariinExport"). Upload staging is left to `PendingUploadStore`.
    private static func removeTempCopies() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        // Audit H9 check: also my own just-recorded voice note ("local-"), reposted story clips
        // ("repost-"), picked media ("pick-"), story saves ("story-save-") and a Recent file sent
        // again ("recent-send").
        let prefixes = ["open-", "sent-file-", "pending-file-", "pending-video-", "share-",
                        "photo-files", "voice-once-", "FariinExport",
                        "local-", "repost-", "pick-", "story-save-", "recent-send"]
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? []
        where prefixes.contains(where: { name.hasPrefix($0) }) {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    nonisolated private static let keptMediaKey = "session.keptMediaFor"

    private nonisolated static func wipeReceivedMedia() {
        UserDefaults.standard.removeObject(forKey: keptMediaKey)
        AudioCache.removeAll()                  // decrypted voice notes on disk
        // The streams FIRST: each waits for its own work, and a clip being promoted when the wipe
        // starts moves its whole clear file into VideoCache when it finishes. Wiped before them,
        // VideoCache would take that file in after its wipe and keep it for the next account.
        ChatVideoStream.removeAll()             // partly streamed plain videos
        EncVideoStream.removeAll()              // partly streamed sealed (encV 2) videos, ciphertext only
        VideoCache.removeAll()                  // decrypted videos on disk
        // `wipeEverything` rather than `clear`: the owned tier is spared by every cache-management
        // path, and an account leaving the device is not cache management.
        DiskImageCache.shared.wipeEverything()
    }

    /// Called at every sign-in with the uid that signed in. Media kept by a Sign Out belongs to one
    /// account: the same account gets it back untouched; any other account wipes it first, so the
    /// photos of the last person on this phone never sit under the next one's session.
    nonisolated static func claimKeptMedia(for uid: String) {
        guard let kept = UserDefaults.standard.string(forKey: keptMediaKey) else { return }
        if kept == uid {
            UserDefaults.standard.removeObject(forKey: keptMediaKey)
        } else {
            wipeReceivedMedia()
            ConversationsDiskCache.shared.wipeAll()   // and the chat list the Sign Out kept
        }
    }

    /// ACCOUNT-SCOPED PREFERENCES (audit). These are plain global UserDefaults keys, so the next
    /// person to sign in on this phone inherited the previous account's choices. The sharpest case:
    /// `priv.calls` is read on-device by the callee-side gate, so account A setting Calls to "No One"
    /// silently auto-declined account B's incoming calls. Privacy is also published to the server, and
    /// nothing ever imports it back, so B's screen showed A's settings while B's server map said
    /// something else. Story prefs (hidden authors, seen items, likes, notify list) are the same
    /// class: B inherited A's hidden people and grey rings for stories B never watched.
    private static func wipeAccountPrefs() {
        let d = UserDefaults.standard
        let exact = [
            // privacy audiences + their reciprocity flags
            // the custom emoji tab's recents (2026-11-28)
            "customEmoji.recents.v1",
            "priv.photo", "priv.bio", "priv.lastSeen", "priv.calls", "priv.groups", "priv.messages",
            "readReceipts", "typingIndicators", "shareLastSeen",
            // notifications
            "notif.push", "notif.preview", "notif.sound",
            "notif.inAppSound", "notif.inAppVibrate", "notif.inAppPreview",
            // stories
            "storyViewReceipts", "storyViewReceiptsOffAt", "storiesOptedOut",
            "hiddenStories", "seenStoryItems", "notifyStories", "likedStories",
            // ⚠️ THESE TWO WERE MISSED, and both are account-scoped like everything above them.
            // `oneTimeUsed` is the burn list for view-once stories and it HARD-FILTERS them out of
            // every list, so a story account A used its single view on was invisible to account B on
            // the same phone — B's own view, silently spent by somebody else. `storyAudienceNames`
            // holds the private names of the author's custom audiences ("Close friends", and worse),
            // which is the one piece of story state that is explicitly nobody else's business.
            "oneTimeUsed", "storyAudienceNames",
            // ⚠️ AND THE VIEW-COUNT CACHE, which is as account-scoped as everything around it: it
            // is how many people watched THIS account's stories, keyed by story id, and account B
            // would inherit A's numbers on the same phone. Added with the cache itself
            // (2026-09-11) rather than found later, which is how the two above got missed.
            "storyViewCounts",
            // ⚠️ AND THE STAMPED FORM OF THE SAME THREE. `StoryPrefs` keeps seen / liked / burned as
            // id-to-timestamp dictionaries under a `.at` suffix so they can be pruned by AGE rather
            // than by a count that forgot live stories. They are exactly as account-scoped as the
            // keys above them, and a sign-out that took only the old names would hand the next
            // account this one's burn list.
            "seenStoryItems.at", "likedStories.at", "oneTimeUsed.at",
            // misc account-scoped state
            "defaultDisappearSeconds", "callsSeenAt", "callsSeenIds",
            // the multi-action swipe switch and its up / down actions (2026-11-08)
            MultiSwipe.onKey, MultiSwipe.upKey, MultiSwipe.downKey,
            // the old phone-wide Scratch Card reveal list (2026-11-30). The per-uid lists
            // ("scratch.revealed.v2.<uid>") stay on purpose; this is a backstop so the legacy list
            // never folds into the next account.
            "scratch.revealed.v1",
        ]
        for k in exact { d.removeObject(forKey: k) }
        HiddenMessages.clear()   // stored key + its in-memory mirror
        ScratchReveal.clear()    // drops only the in-memory copy: reveals are kept per account (2026-11-30)
        HiddenLast.clear()       // the sealed "line before" of chats whose newest I deleted (J-34)
        LastGoodPreview.clear()   // each chat's last chat-list line (2026-11-15)
        LocalLineMatch.clear()    // the server line each chat's newest was first seen with (H-31)
        // Per-chat sounds are keyed by cid, so they have to be swept by prefix.
        // Where each chat's history starts (ThreadRepository, 2026-11-08), per account.
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("thread.wholeFrom.") { d.removeObject(forKey: k) }
        // Last two-step and channel API key status per account / channel (2026-11-17).
        for k in d.dictionaryRepresentation().keys
        where k.hasPrefix(TwoStepStatusCache.prefix) || k.hasPrefix(ChannelApiKeyStatusCache.prefix) {
            d.removeObject(forKey: k)
        }
        // The chat list's hidden Archived row, per account (2026-11-29), and the old shared key.
        d.removeObject(forKey: "chatList.archiveDoorHidden")
        // Same text as `ChatsView.archiveDoorHiddenPrefix`.
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("chatList.archiveDoorHidden.") {
            d.removeObject(forKey: k)
        }
        RecentTags.clearAll()   // the composer's recent #tags, per account (2026-11-29)
        ThreadRepository.forgetWholeFrom()
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("sound_") {
            d.removeObject(forKey: k)
        }
        StoryPrefs.dropCaches()   // the in-memory mirror of the story keys above
    }
}

/// ⛔ A DELETED ACCOUNT'S LEFTOVERS GO WHEN THE SERVER PURGES IT (audit 2026-11-26 A43).
/// Delete Account schedules the deletion and signs out. The key pair, chat-key digits and the
/// decrypted message database are kept on purpose, so a restore inside the 30 days can still read
/// old messages. But nothing remembered that the uid was waiting, and once the server purged it no
/// sign-in or recovery path ever ran for it again: its history stayed on the phone for good (and the
/// Keychain half even survives deleting the app).
///
/// So the uid and its date are kept here, in the Keychain (which outlives a reinstall, as the
/// leftovers do; `SessionWipe` never touches it). A launch or a signed-in session after the date
/// plus a margin, with an account signed in, asks the server and destroys that uid's copies only
/// once users/{uid} is confirmed gone (see `sweep`). The entry goes, without wiping, whenever that
/// uid is signed in again (a restore). Never for the signed-in uid; never by date alone.
enum PendingAccountPurge {
    private static let key = "accountPurge.pending.v1"
    private static let margin: TimeInterval = 2 * 86_400

    private struct Entry: Codable, Equatable {
        let uid: String
        let deleteAtMs: Double
    }

    private static func load() -> [Entry] {
        guard let raw = Keychain.get(key), let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return list
    }

    private static func save(_ list: [Entry]) {
        guard !list.isEmpty else { Keychain.delete(key); return }
        guard let data = try? JSONEncoder().encode(list), let raw = String(data: data, encoding: .utf8) else { return }
        Keychain.set(key, raw)
    }

    /// Delete Account, right after the server scheduled it.
    static func remember(uid: String, deleteAt: Date) {
        guard !uid.isEmpty else { return }
        var list = load().filter { $0.uid != uid }
        list.append(Entry(uid: uid, deleteAtMs: deleteAt.timeIntervalSince1970 * 1000))
        save(list)
    }

    /// At launch and whenever an account is signed in: that account is alive, so its entry goes;
    /// every other entry past its date (plus the margin) has its copies destroyed and goes too.
    ///
    /// ⛔ NEVER BY DATE ALONE (review 2026-11-26): the account may have been restored on another
    /// phone, or this phone may be on another account. A due entry is wiped only after the server
    /// answers that users/{uid} no longer exists; any error, a cached answer or a live doc keeps it,
    /// and the next sweep asks again. With no account signed in nothing is wiped (see below).
    static func sweep(signedIn current: String?) {
        let list = load()
        guard !list.isEmpty else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let keep = list.filter { $0.uid != current }   // signed in again: restored, nothing to wipe
        if keep != list { save(keep) }
        let due = keep.filter { now >= $0.deleteAtMs + margin * 1000 }
        guard !due.isEmpty else { return }
        // ⛔ SIGNED OUT: NOTHING IS WIPED (triple check 2026-11-26). A wipe by date while signed out
        // destroyed an account that was RESTORED on another phone (nothing on this phone learns of
        // that), and with a new key pair there, this phone held the only key to the old history. The
        // entry waits: the next sign-in here can ask the server (below). Closing the signed-out gap
        // needs a server answer that works without signing in; until then, keeping is the safe side.
        guard Auth.auth().currentUser != nil else { return }
        Task {
            for e in due {
                guard let snap = try? await FirestoreHub.db.collection("users").document(e.uid)
                        .getDocument(source: .server),
                      !snap.metadata.isFromCache, !snap.exists else { continue }
                await MainActor.run {
                    // Signed into this very account while the read was out: it is alive.
                    guard Auth.auth().currentUser?.uid != e.uid else { return }
                    Crypto.shared.destroyLeftoverIdentity(uid: e.uid)
                    ChatPin.forgetLocalCopy(uid: e.uid)
                    save(load().filter { $0.uid != e.uid })
                }
            }
        }
    }
}
