import UIKit
import SwiftUI
import FirebaseCore
import FirebaseFirestore
import FirebaseAuth
import FirebaseMessaging
import FirebaseStorage
import UserNotifications
import PushKit
import Intents

// App delegate: configures Firebase, owns the APNs/FCM token handshake, and saves
// the device's FCM token to users/{uid}/push/tokens so the Cloud Function can push
// to it. (Firebase config lives here so it runs before any messaging setup.)
//
// STAGE 3 OF THE PUSH-TOKEN MOVE. Tokens used to live on the user doc itself
// (users/{uid}.fcmTokens / .voipTokens) — a document ANY signed-in account can
// read if it knows the uid. Read a token there, write it onto your own profile,
// and the server's reconcile hands you the victim's messages and calls. So this
// build writes tokens ONLY to users/{uid}/push/tokens (owner-only readable, see
// firestore.rules) and strips its own token from the old fields. The server reads
// BOTH places until every phone has this build (stage 4 removes the old fields).
final class AppDelegate: NSObject, UIApplicationDelegate, MessagingDelegate, UNUserNotificationCenterDelegate, PKPushRegistryDelegate {

    private var voipRegistry: PKPushRegistry?

    /// Siri asks the app itself to find the person and start a call (SiriCalls).
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        intent is INStartCallIntent ? StartCallIntentHandler() : nil
    }

    // OrientationLock decides: the iPhone's list, chats and Settings turn (owner 2026-11-16), full
    // screen covers stay upright, the call and video screens turn on their own terms.
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { OrientationLock.mask(for: window) }
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { OrientationLock.installPresentationWatch() }   // owner 2026-11-16
        // Notes screenshots taken in the app, so the chat's screenshot card never offers them.
        MainActor.assumeIsolated { RecentScreenshot.shared.start() }
        // The screen scale for stills drawn off the main thread (the chat list's custom emoji).
        TGSSticker.captureScreenScale()
        // The custom emoji stills the notification banners show (owner 2026-11-29, NotifEmojiStills).
        // Foreground only: a background launch (VoIP push, silent push) must not spend its few
        // seconds drawing stills. Also once on the first activation; the refresh coalesces.
        if application.applicationState != .background { NotifEmojiStills.start() }
        NotifEmojiStills.startOnFirstActivation()
        // Large PERSISTENT URLCache — this is the story viewer's cache tier (StoryUI's image loader +
        // its AVPlayer both read URLCache.shared first). It was left at the tiny iOS default, so warmed
        // story images/videos were evicted between launches and re-downloaded. A 100 MB memory / 1 GB
        // disk store keeps story media on disk across relaunches. Set FIRST, before any URLSession runs.
        var storyCacheDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("URLCache", isDirectory: true)
        let storyCache = URLCache(memoryCapacity: 100 * 1024 * 1024,
                                  diskCapacity: 1024 * 1024 * 1024,
                                  directory: storyCacheDir)
        URLCache.shared = storyCache
        // Repost to Story's leftover video drafts from an earlier run (`PostStoryTemp`), off the main thread.
        DispatchQueue.global(qos: .utility).async { PostStoryTemp.sweep() }
        // Audit M19: re-downloadable story media, up to 1 GB, has no place in the iCloud backup.
        // The folder is made here if URLCache has not made it yet, so the flag can be set on it.
        try? FileManager.default.createDirectory(at: storyCacheDir, withIntermediateDirectories: true)
        var noBackup = URLResourceValues()
        noBackup.isExcludedFromBackup = true
        try? storyCacheDir.setResourceValues(noBackup)

        // 2026-09-24 fix-all #161: App Check provider, installed before configure (see AppCheckSetup).
        AppCheckSetup.install()
        DiagLog.launched()
        PerfTrace.start()   // owner 2026-10-21: the phone's own speed numbers (PERF# lines)
        StoryTraceBridge.install()   // the story player's timeline into the same log (2026-10-14)
        FirebaseApp.configure()
        // Feature flags (2026-11-13): the launch snapshot of the signed-in account's cached values,
        // taken now so nextLaunch switches never move during this run. See ConfigClient.
        ConfigClient.shared.takeLaunchSnapshot()
        // Audit 2026-11-26 (A43): a deleted account's leftovers, once the server has purged it.
        PendingAccountPurge.sweep(signedIn: Auth.auth().currentUser?.uid)
        // Production monitoring (owner 2026-10-21): Crashlytics keys, Telemetry, MetricKit reports.
        Telemetry.start()
        HealthReports.shared.start()
        // Background App Refresh (owner 2026-10-17): registered before launch ends, asked for again
        // each time the app goes to the background. See `BackgroundRefresh`.
        BackgroundRefresh.register()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { _ in BackgroundRefresh.schedule() }

        // ⚠️ A DEAD UPLOAD MUST FAIL, NOT HANG. Firebase Storage's default `maxUploadRetryTime` is
        // 600 SECONDS: on a bad connection `putDataAsync` retries quietly for ten minutes before it
        // ever throws. Nothing is wrong with that as a network policy and everything is wrong with
        // it as a user-facing one — the story card sits on "Uploading…" the whole time, because the
        // code that clears it is in the catch that never runs. That is his "it never finishes".
        //
        // 120s is well past any upload that is genuinely going to succeed and well short of a wait
        // anybody will sit through. When it does expire, `postStory`'s catch already deletes both
        // halves and `uploadError` already carries the reason to the UI.
        //
        // Set once here rather than per call site, because chat photos, voice notes and profile
        // pictures all had the same ten-minute silence waiting for them.
        Storage.storage().maxUploadRetryTime = 120
        Storage.storage().maxOperationRetryTime = 60   // downloadURL, delete, metadata
        // Downloads too (2026-11-26 audit A49): left at the 600 s default, a private avatar on a weak
        // network retried for ten minutes before its fallback showed. 120 s matches uploads; it
        // bounds only the retry wait, not a large file that is still moving.
        Storage.storage().maxDownloadRetryTime = 120

        // Transfers the SYSTEM was still carrying for a process that no longer exists. Nobody is
        // waiting on them and nothing will attach their result to a message, so they are cancelled
        // rather than left to finish into storage we pay for. See `BackgroundUploader.adopt`.
        if UploadEngine.backgroundEnabled {
            BackgroundUploader.shared.adopt()
            // ⚠️ AND `adopt` CANCELLING THOSE TASKS LOSES NOTHING, which is only true because of the
            // line below. The SERVER still holds every byte it received; the resume asks it how many
            // and sends the rest. Cancelling the orphaned task just stops us paying to finish a
            // transfer whose result nobody in this process is waiting for.
        }

        // REAL on-disk offline persistence (the win the JS SDK couldn't do in Hermes).
        let settings = FirestoreSettings()
        settings.cacheSettings = PersistentCacheSettings()
        FirestoreHub.db.settings = settings
        // Finish uploads a killed app left half done. Runs whether or not the background engine is
        // on (owner 2026-11-09): the ordinary upload now writes its record too, so a video whose
        // bytes landed just before the app died still gets its `videoUrl`. After the settings line
        // on purpose: the attach is a Firestore write, and the settings must be set before first use.
        Task { await ChatService.resumePendingUploads() }

        Messaging.messaging().delegate = self
        UNUserNotificationCenter.current().delegate = self

        // Init CallKit early (sets WebRTC manual-audio) + register for VoIP push so
        // calls ring natively even when the app is killed.
        _ = CallKitManager.shared
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        voipRegistry = registry
        return true
    }

    // MARK: - VoIP (PushKit)

    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        Push.latestVoipToken = token
        Push.saveVoipToken()   // saves if signed in; re-saved on login otherwise
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { completion(); return }
        let d = payload.dictionaryPayload
        // owner, 2026-10-06: a group ring (an invitation to a multi-person call, or a group chat's
        // call starting). GroupCallRinging reports a call to CallKit on EVERY path and `completion`
        // runs from that report, as iOS requires; nothing is awaited before it. The registry's
        // queue is main; anywhere else still gets its CallKit report.
        // Audit M-004, 2026-10-07: the group ring stopped on the server (the call ended, or I
        // answered or declined elsewhere): functions-groups sends kind "groupringcancel". Reported
        // to CallKit first, as every push must be, then the ring for that room stops.
        if d["kind"] as? String == "groupringcancel" {
            // Group call audit 2026-10-23 (H1): with Recents off, so a cancel never leaves a call entry.
            // Bug hunt K-58: under the room's own ring UUID when that ring is still here, else a live
            // 1:1's. iOS answers "already exists" and shows nothing; a fresh UUID flashed a second
            // "Call" screen over the ring. A fresh one only when no call is up at all.
            var uuid = UUID()
            if Thread.isMainThread {
                let roomId = d["roomId"] as? String ?? ""
                if let ring = MainActor.assumeIsolated({ GroupCallRinging.shared.ringUUID(roomId: roomId) }) {
                    uuid = ring
                } else if let live = CallKitManager.shared.activeUUID {
                    uuid = live
                }
            }
            CallKitManager.shared.reportGroupDiscard(uuid: uuid, completion: completion)
            if Thread.isMainThread {
                MainActor.assumeIsolated { GroupCallRinging.shared.handleCancelPush(d) }
            }
            return
        }
        if d["kind"] as? String == "groupring" {
            if Thread.isMainThread {
                MainActor.assumeIsolated { GroupCallRinging.shared.handlePush(d, completion: completion) }
            } else {
                CallKitManager.shared.reportAndDiscard(completion: completion)
            }
            return
        }
        let callId = d["callId"] as? String ?? ""
        // 2026-09-24 audit: no call id means no call document to ring for (an empty id is not a
        // valid Firestore path). Still reported to CallKit, as iOS requires, then ended at once.
        guard !callId.isEmpty else { CallKitManager.shared.reportGroupDiscard(completion: completion); return }
        // 2026-11-08: which 1:1 pushes reach this phone, for the diag upload (call id head only).
        DiagLog.add("VOIP# \((d["kind"] as? String) ?? "ring") \(callId.prefix(6)) cancel=\(Self.isCancelPush(d))")
        // Audit M-004, 2026-10-07: the caller hung up before an answer (server cancel push). The
        // ring for that call stops here; a late ring push for it is not rung at all. PushKit still
        // gets its report, like every other push.
        // The server's payload: {callId, kind: "callcancel", cancel: true, ...} (F6).
        if d["kind"] as? String == "callcancel" || Self.isCancelPush(d) {
            Self.noteCancelled(callId)
            CallKitManager.shared.noteCancelPush(callId: callId)   // 2026-11-19: no hold for this one
            // Recents off, ended as answered elsewhere (audit 05 F1): the plain discard added a
            // "Call" row to the Phone app's Recents for every ring the caller gave up on.
            // Owner, 2026-11-08 ("the call ends, but another incoming call keeps appearing"): the
            // cancel was reported as a NEW "Call" ring, a second screen right as the real ring
            // stopped. Reported under the call's own UUID now (`discardPush`), so iOS shows nothing.
            CallKitManager.shared.discardPush(callId: callId, completion: completion)
            // Round 2 (V3 N2): the server's reason, so a ring settled on my other phone is not
            // reported to iOS as missed.
            CallKitManager.shared.endCancelledRing(callId: callId, endReason: d["endReason"] as? String)
            // CallService's own side of the cancel, at once (F1's hook): a suspended app's ring
            // watcher may not be running to notice the caller gave up.
            // With the reason (round 2): busy / declined on my other phone ends quietly, no
            // "Missed call" row; hangup / timeout stay missed.
            let reason = d["endReason"] as? String
            Task { @MainActor in CallService.shared.remoteCancelled(callId: callId, reason: reason) }
            return
        }
        // Audit M-157, 2026-10-07: nobody signed in here (a sign-out whose token cleanup did not
        // land). The ghost-call guard reads the call doc, which a signed-out phone cannot do, so it
        // rang anyway. Reported, as iOS requires, and ended at once.
        guard Auth.auth().currentUser != nil, !Self.wasCancelled(callId) else {
            CallKitManager.shared.discardPush(callId: callId, completion: completion)   // 2026-11-08: same UUID as its cancel
            return
        }
        // Owner, 2026-11-08: a ring push for a call that already rang here and is over (the
        // listener rang it and it ended before APNs delivered the push) rang a second time under a
        // new UUID. Reported under that call's old UUID instead: no new screen. A call this phone
        // never reported goes on below exactly as before.
        if CallKitManager.shared.discardLateRing(callId: callId, completion: completion) { return }
        let uid = d["callerUid"] as? String ?? ""
        // 1:1 audit r2 G5, 2026-10-08: the push no longer carries a name or photo. The name comes
        // from this phone's own copy by uid (an older server's `callerName` only as a fallback),
        // then "Kulan"; CallService corrects it from the profile while it rings.
        let pushedName = (d["callerName"] as? String).flatMap { $0.isEmpty || $0 == "Call" ? nil : $0 }
        let name = CallService.cachedCallerName(uid) ?? pushedName ?? "Fariin"
        let photo = (d["photo"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let video = (d["type"] as? String) == "video"   // M1: show the right CallKit UI for a video call
        // iOS 13+: MUST report to CallKit before completion or the app is terminated.
        CallService.shared.prepareIncoming(callId: callId, name: name, uid: uid, photo: photo, video: video)
        // owner, 2026-10-06: one ring at a time. A group ring still up stops for the 1:1 call;
        // nothing below changes.
        // Audit M-046, 2026-10-07: only once this push really became the ringing call. It ran
        // before any check, so a refused, duplicate, busy or blocked 1:1 push killed the group ring
        // and marked it finished for 30 minutes. Before `reportIncoming`, as before, so the group
        // ring's CallKit call is gone when the 1:1 one is reported.
        let service = CallService.shared
        if service.state == .incoming, service.callId == callId, Thread.isMainThread {
            MainActor.assumeIsolated { GroupCallRinging.shared.oneToOneTookOver() }
        }
        // M-001: `fromPush`, so a push for a call the listener already rang is still reported.
        CallKitManager.shared.reportIncoming(callId: callId, name: CallService.displayName(for: uid, fallback: name), video: video,
                                            callerUid: uid, fromPush: true) { completion() }
    }

    // MARK: - Cancelled 1:1 rings (audit M-004, 2026-10-07)

    /// Call ids the server said were cancelled, kept a few minutes so a ring push delivered after
    /// its cancel (APNs does not keep order) never rings. Main queue only (PushKit's queue).
    nonisolated(unsafe) private static var cancelledCalls: [String: Date] = [:]

    /// The server's cancel push carries `cancel: true` (a JSON boolean; a 1 or "true" is taken too).
    static func isCancelPush(_ d: [AnyHashable: Any]) -> Bool {
        if let b = d["cancel"] as? Bool { return b }
        if let n = d["cancel"] as? NSNumber { return n.boolValue }
        if let s = d["cancel"] as? String { return s == "true" || s == "1" }
        return false
    }

    private static func noteCancelled(_ callId: String) {
        let now = Date()
        cancelledCalls = cancelledCalls.filter { now.timeIntervalSince($0.value) < 300 }
        cancelledCalls[callId] = now
    }

    static func wasCancelled(_ callId: String) -> Bool {   // CallService reads it too (2026-11-19)
        guard let at = cancelledCalls[callId] else { return false }
        return Date().timeIntervalSince(at) < 300
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Messaging.messaging().apnsToken = deviceToken
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        debugLog("push: APNs registration failed:", error)
    }

    /// Silent pushes (content-available, no banner), sent to iOS tokens only:
    /// · `type: "remove"` + `mid` (J-28): a message was deleted for everyone, so its banner goes
    ///   from the lock screen, words and all.
    /// · `type: "ack"` + `cid`, `ackUid`, `ack` (K-77): a muted 1:1 chat sends no banner, so the
    ///   notification extension never runs; this posts the same signed "it reached my phone" the
    ///   extension does, or the sender keeps one tick and reads it as a block.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        switch userInfo["type"] as? String {
        case "remove":
            // The fetch handler is called only once the banner is gone: called first, iOS may
            // suspend the app before the delivered list has even been read.
            guard let mid = userInfo["mid"] as? String, !mid.isEmpty else { completionHandler(.noData); return }
            NotificationCleaner.remove(messageId: mid) { completionHandler(.noData) }
        case "ack":
            guard let cid = userInfo["cid"] as? String,
                  let uid = userInfo["ackUid"] as? String,
                  let ack = userInfo["ack"] as? String,
                  uid == Auth.auth().currentUser?.uid,
                  let body = try? JSONSerialization.data(withJSONObject: ["cid": cid, "uid": uid, "ack": ack]),
                  let url = URL(string: "https://me-central1-kulan-2ef85.cloudfunctions.net/ackDelivered")
            else { completionHandler(.noData); return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            req.timeoutInterval = 8
            URLSession.shared.dataTask(with: req) { _, _, _ in completionHandler(.newData) }.resume()
        default:
            completionHandler(.noData)
        }
    }

    /// iOS finished carrying an upload while the app was not running and has woken it only to say
    /// so. The handler MUST be called once the session has delivered its events, or the watchdog
    /// kills the app — `BackgroundUploader` calls it from `urlSessionDidFinishEvents`.
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundUploader.sessionIdentifier else { completionHandler(); return }
        BackgroundUploader.shared.systemCompletionHandler = completionHandler
        BackgroundUploader.shared.adopt()   // recreating the session is what delivers those events
    }

    // FCM rotation token → save it so the Cloud Function can target this device.
    func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        guard let token = fcmToken, let uid = Auth.auth().currentUser?.uid else { return }
        // HONOR THE TOGGLE (audit): turning Show Notifications off unregisters the tokens, but this
        // delegate fires on every launch and token rotation and put them straight back, so pushes
        // resumed at the next cold start while the switch still read OFF.
        guard UserDefaults.standard.object(forKey: "notif.push") as? Bool ?? true else { return }
        // F-8: a signed-out account may still list this token; it is deleted first, never reused.
        guard !Push.retirePending else { Push.finishRetire(); return }
        Push.saveToken(field: "fcmTokens", token: token, uid: uid)
        // Also on this device's own row, so signing it out from another phone can strip
        // exactly this token and leave the other devices' tokens alone.
        Task { @MainActor in DeviceRegistry.shared.recordFCMToken(token) }
    }

    // Foreground banner — but NOT for the chat you're already looking at.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        // Something happened on the server while the app is open: if no listener hears of it within a
        // few seconds, ConnectionStatus asks the server whether the stream is behind (perf E4).
        await MainActor.run { ConnectionStatus.shared.pushArrived() }
        // A multi-person call invitation while the app is open: the full-screen invitation
        // (IncomingGroupCallLayer) is already up from the live listener, so no banner on top of it.
        if content.userInfo["type"] as? String == "adhoccall" { return [] }
        // A call link's nudge (owner 2026-10-23): our dark capsule with a Join pill, not the system
        // banner. The push's own sound still plays.
        // A group call nudge too (owner 2026-10-28, "groupnudge"): the same capsule with Join.
        if ["linknudge", "groupnudge"].contains(content.userInfo["type"] as? String ?? "") {
            guard var nudge = LinkNudge(content.userInfo) else { return [] }
            if !nudge.callerUid.isEmpty, BlockList.snapshot.contains(nudge.callerUid) { return [] }
            if !nudge.callerUid.isEmpty {
                nudge.photoUrl = await ProfileStore.shared.cachedPeer(nudge.callerUid)?.photoUrl
            }
            let shown = nudge
            await MainActor.run { InAppBannerCenter.shared.showNudge(shown) }
            return [.sound]
        }
        // ⛔ A REPLY ALERT (answer, mention, reaction, quote) IS NOT A CHAT MESSAGE (audit X5). It was
        // hidden whenever its channel was on screen, though the reply sits in a sheet that is not; and
        // otherwise it drew our chat banner, with the channel's last message as its words and a tap
        // that opened the channel only. It takes the system banner: the server's own words, and a tap
        // that goes through `didReceive` to the post's Replies at the comment. The in-app toggles and
        // the screen-capture rule below apply to it too.
        if Self.isReplyAlert(content.userInfo) {
            let d = UserDefaults.standard
            let captured = await MainActor.run { UIScreen.main.isCaptured }
            let preview = !captured && (d.object(forKey: "notif.inAppPreview") as? Bool ?? true)
            var opts: UNNotificationPresentationOptions = [.list]
            if preview { opts.insert(.banner) }
            if d.object(forKey: "notif.inAppSound") as? Bool ?? true { opts.insert(.sound) }
            return opts
        }
        // A story push from someone whose stories I hid or whom I blocked (owner 2026-12-03): none,
        // even one already on its way when I hid them.
        if (content.userInfo["kind"] as? String) == "story", content.userInfo["cid"] == nil, let author = content.userInfo["aid"] as? String,
           StoryPrefs.isHidden(author) || BlockList.snapshot.contains(author) {
            return []
        }
        let cid = content.userInfo["cid"] as? String
        if let cid, cid == AppRouter.shared.activeChatId || cid == AppRouter.shared.repliesChatId { return [] }
        // A CHAT notification gets OUR banner, not the system one. The iOS drop-down reads as
        // "something outside the app happened" while you are looking at the app; every messenger
        // draws its own instead. Anything that is not a chat keeps the system banner — there is
        // nothing for ours to route to.
        guard let cid else { return [.banner, .sound, .badge] }
        // 2026-09-26 block rebuild: NOTHING FROM SOMEBODY I BLOCKED, even when the push was already on
        // its way when I blocked them (the server skips it from then on). The sender is `aid`, or
        // the other half of a 1:1 id for a push from an older server. 2026-10-18: `aid`, not `from`,
        // which FCM reserves and refused (every push failed); `from` is still read for safety.
        let me = Auth.auth().currentUser?.uid ?? ""
        let from = (content.userInfo["aid"] as? String) ?? (content.userInfo["from"] as? String)
            ?? (cid.contains("_") ? cid.split(separator: "_").map(String.init).first { $0 != me } : nil)
        if let from, BlockList.snapshot.contains(from) { return [] }
        // My own message coming back (owner 2026-10-29): a phone whose token also sits under the
        // other account got their banner for what I had just sent. Never show me my own message.
        if let author = content.userInfo["aid"] as? String, !me.isEmpty, author == me { return [] }
        // THE THREE IN-APP TOGGLES ARE READ HERE (audit). They were only ever read by
        // InAppNotify.process, whose feed was removed, so Settings > Notifications > In-App Sounds /
        // Vibrate / Preview did nothing at all: the banner appeared and the tone played regardless,
        // and vibrate could never fire. This is the surviving foreground path, so it owns them.
        let d = UserDefaults.standard
        // Audit M-030, 2026-10-07: no banner while the screen is being recorded, mirrored or
        // shared. The banner carries the decrypted message, restricted chats included, and anyone
        // watching the capture read it. The sound, vibration and badge still come.
        let captured = await MainActor.run { UIScreen.main.isCaptured }
        // ⛔ 2026-10-17, REVERSED ON HIS WORD: Fariin's security messages ("New login", "Password
        // added") get the banner again, now drawn as Fariin with its own mark (InAppBannerCenter.show).
        // The 2026-10-16 rule hid it.
        let wantPreview = !captured
            && (d.object(forKey: "notif.inAppPreview") as? Bool ?? true)
        let wantSound = d.object(forKey: "notif.inAppSound") as? Bool ?? true
        let wantVibrate = d.object(forKey: "notif.inAppVibrate") as? Bool ?? true
        if wantPreview {
            // Bug hunt K-30: the chat's last line only for a message push from the person who
            // wrote that line. A reaction, a reply alert or a message request keeps the push's own
            // words (a request holds its text back on purpose).
            let kind = content.userInfo["kind"] as? String ?? ""
            let notMessage = Self.isReplyAlert(content.userInfo) || ["react", "reaction", "request"].contains(kind)
            let request = await MainActor.run { () -> Bool in
                guard let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }) else { return true }
                return MessageRequests.stance(c, myUid: me) == .incoming
            }
            var line: String?
            if !notMessage, !request { line = await InAppBannerCenter.previewBody(cid: cid, from: from) }
            let body = line ?? content.body   // a let: the main-actor closure below reads it
            await MainActor.run {
                InAppBannerCenter.shared.show(cid: cid, title: content.title, body: body)
            }
        }
        if wantVibrate {
            await MainActor.run { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        }
        // Play the chat's CHOSEN message sound (real, foreground) and suppress the system push
        // sound. Background pushes still use the server payload's sound (per-chat sound there is
        // a follow-up). "None" → silent banner.
        let sound = SoundStore.sound(cid, .message)
        guard wantSound, sound.id != "none" else { return [.badge] }
        SoundPlayer.shared.playAlert(sound)
        return [.badge]
    }

    // Tapping a push opens the right chat (works from background AND cold launch —
    // MainShell consumes the pending route once the conversation list is loaded).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        // An invitation into a multi-person call opens the invitation, not a chat (it has none).
        let info = response.notification.request.content.userInfo
        if info["type"] as? String == "adhoccall", let roomId = info["roomId"] as? String {
            await Task { @MainActor in await GroupCallService.shared.showInvite(roomId: roomId) }.value
            return
        }
        // A call link's nudge, tapped (owner 2026-10-23): the call's full-screen invitation, with
        // Ignore and Join; not straight into the call.
        if ["linknudge", "groupnudge"].contains(info["type"] as? String ?? "") {
            if var nudge = LinkNudge(info) {
                if !nudge.callerUid.isEmpty {
                    nudge.photoUrl = await ProfileStore.shared.cachedPeer(nudge.callerUid)?.photoUrl
                }
                let shown = nudge
                await MainActor.run { GroupCallRinging.shared.openNudge(shown) }
            }
            return
        }
        // ⛔ "POSTED A NEW STORY" OPENS THAT STORY (owner 2026-12-03), not just the app: the author's
        // stories in the viewer, starting at the new one. The push has carried `aid` and `storyId`
        // since it was added. MainShell spends the intent (cold start, background and the foreground
        // banner alike); a story gone, hidden or blocked lands on the Stories page instead.
        // A chat push never takes this door (it carries `cid`; a story push never does).
        if (info["kind"] as? String) == "story", info["cid"] == nil {
            let aid = (info["aid"] as? String) ?? ""
            let sid = (info["storyId"] as? String) ?? ""
            guard !aid.isEmpty, !aid.contains("/"), !sid.contains("/") else { return }
            await MainActor.run { AppRouter.shared.pendingStoryPush = StoryPushTap(author: aid, storyId: sid, at: Date()) }
            return
        }
        // A cid becomes a Firestore document id in ThreadView, where an empty or slashed one raises
        // an uncatchable exception (audit, 2026-09-24). Our own pushes never carry one; refuse it anyway.
        let tapInfo = response.notification.request.content.userInfo
        // The Activity item this alert is about (audit A13): read once tapped, as a tap on its
        // Activity row would be. Sent by the server as `act` ("r_<aid>", "x_<rid>_<aid>", ...).
        if let act = tapInfo["act"] as? String, !act.isEmpty, !act.contains("/"), Self.isReplyAlert(tapInfo) {
            Task { @MainActor in await ActivityStore.shared.markRead(ids: [act]) }
        }
        // A quote of my post made in a public channel (audit X6): the push lands where the Activity
        // row for the same quote does, the quoting message in that channel. `wcid`/`wmid` are sent
        // only for a public channel, like the row's `where`.
        if tapInfo["kind"] as? String == "postQuote",
           let wcid = tapInfo["wcid"] as? String, let wmid = tapInfo["wmid"] as? String,
           !wcid.isEmpty, !wcid.contains("/"), !wmid.isEmpty, !wmid.contains("/") {
            let wtitle = tapInfo["wtitle"] as? String ?? ""
            // A public channel I do not follow (2026-11-21): its visitor page at the quoting post,
            // the way the Activity row opens it (`ChannelPostLink.open`), AT ONCE. `wcid` is sent
            // only for a public channel, so nothing is asked first (the gate's refused document
            // read and public-page call took seconds); the page itself says so if the server
            // refuses, swaps itself for the chat if I do follow it, and the post is checked behind.
            let known = await MainActor.run {
                ConversationsRepository.shared.conversations.contains { $0.id == wcid }
                    || ChannelFollows.shared.conversations.contains { $0.id == wcid }
            }
            if !known {
                await MainActor.run {
                    AppRouter.shared.pendingRepliesPost = nil
                    AppRouter.shared.pendingReplyTarget = nil
                }
                _ = await ChannelPostLink.open(ChannelPostLink.Target(name: nil, cid: wcid, mid: wmid), push: false)
                Task {
                    if await OpenGate.postGone(cid: wcid, mid: wmid) {
                        await MainActor.run { ToastNotice.show("This message was deleted") }
                    }
                }
                return
            }
            let gate = await OpenGate.check(cid: wcid, mid: wmid)
            await MainActor.run {
                let r = AppRouter.shared
                r.pendingRepliesPost = nil
                r.pendingReplyTarget = nil
                switch gate {
                case .open:
                    r.pendingOpenMid = r.activeChatId == wcid ? nil : (wcid, wmid, Date())
                    r.pendingChatName = wtitle.isEmpty ? nil : wtitle
                    r.pendingChatId = wcid
                case .postGone:
                    // The quoting message was deleted: the channel opens at its newest, and says so.
                    r.pendingOpenMid = nil
                    r.pendingChatId = wcid
                    ToastNotice.show("This message was deleted")
                case .chatGone, .refused, .visitor:
                    let note = OpenGate.notice(gate)
                    if !note.isEmpty { ToastNotice.show(note) }
                }
            }
            return
        }
        if let cid = tapInfo["cid"] as? String,
           !cid.isEmpty, !cid.contains("/") {
            // A reply alert (owner 2026-11-06): the channel opens, then that post's Replies.
            let info = tapInfo
            let mid = info["mid"] as? String ?? ""
            let rid = info["rid"] as? String ?? ""
            let kind = info["kind"] as? String ?? ""
            let isReply = Self.isReplyAlert(info)
            // ⛔ A REPLY ALERT ABOUT A POST THAT IS GONE (audit X1/X9): the channel opens without the
            // sheet, and says the post was deleted, instead of a sheet saying "Couldn't load replies".
            let postValid = isReply && !mid.isEmpty && !mid.contains("/")
            // Speed item 10 (2026-12-02): a message alert's chat starts loading while the open's own
            // checks below run. Only a 1:1 or group already in my list (`warmNow(cid:)`), never a
            // channel; the chat still opens only when the gate says so.
            if !isReply { await MainActor.run { ChatHistoryPreloader.shared.warmNow(cid: cid, reason: "push") } }
            let gate = await OpenGate.check(cid: cid, mid: postValid ? mid : nil)
            // ⛔ A PUBLIC CHANNEL I DO NOT FOLLOW (2026-11-26 audit A32): an answer, mention or
            // reaction to my comment there came back `.visitor` from the 11-21 gate and the guard
            // below dropped the tap without a word. Its visitor page opens at the post instead, the
            // way the postQuote branch above does (the visitor page has no Replies sheet).
            if gate == .visitor {
                await MainActor.run {
                    AppRouter.shared.pendingRepliesPost = nil
                    AppRouter.shared.pendingReplyTarget = nil
                }
                _ = await ChannelPostLink.open(ChannelPostLink.Target(name: nil, cid: cid, mid: postValid ? mid : ""), push: false)
                return
            }
            guard gate == .open || gate == .postGone else {
                // Any alert a refusal has a word for says it (2026-11-26 audit A32), not only a reply alert.
                let note = OpenGate.notice(gate)
                if !note.isEmpty { await MainActor.run { ToastNotice.show(note) } }
                return
            }
            // On a reply alert `aid` is the answer, when the alert is about one.
            let aid = (info["aid"] as? String).flatMap { $0.isEmpty || $0.contains("/") ? nil : $0 }
            await MainActor.run {
                if gate == .postGone { ToastNotice.show(OpenGate.notice(gate)) }
                if postValid, gate == .open {
                    // A quote opens the post's sheet on its Quotes tab (audit A14/X6).
                    AppRouter.shared.pendingRepliesPost = (cid, mid, Date(), kind == "postQuote")
                    // Then that comment, its thread open (an older server sends no rid: the top).
                    AppRouter.shared.pendingReplyTarget = rid.isEmpty || rid.contains("/") ? nil : (mid, rid, aid, Date())
                    // ⛔ THE CHANNEL ALREADY ON SCREEN (audit X5): it will not appear again to spend
                    // the intent, so it is told to now. It opens the sheet (closing any other first).
                    if AppRouter.shared.activeChatId == cid {
                        NotificationCenter.default.post(name: .openPendingReplies, object: nil)
                    }
                } else {
                    AppRouter.shared.pendingRepliesPost = nil   // any other alert replaces an older one
                    AppRouter.shared.pendingReplyTarget = nil
                }
                // A message alert (owner 2026-11-07): the chat opens on THAT message, the newest, even
                // when the phone's cached rows do not hold it yet. Not for the chat already on screen,
                // which follows a live arrival by itself.
                if !isReply, !mid.isEmpty, !mid.contains("/"),
                   AppRouter.shared.activeChatId != cid {
                    AppRouter.shared.pendingOpenMid = (cid, mid, Date())
                } else {
                    AppRouter.shared.pendingOpenMid = nil
                }
                AppRouter.shared.pendingChatId = cid
            }
        }
    }

    /// A reply alert: an answer, a mention, a reaction or a quote about a channel post (they open
    /// that post's Replies), not a message alert. A push with a reply id is one whatever its kind.
    /// A reaction to my comment (2026-11-09) comes as kind "replyReact".
    static func isReplyAlert(_ info: [AnyHashable: Any]) -> Bool {
        let kind = info["kind"] as? String ?? ""
        let rid = info["rid"] as? String ?? ""
        return ["postReplies", "replyAnswer", "postMention", "replyReact", "react", "postQuote"].contains(kind) || !rid.isEmpty
    }
}

/// ⛔ MAY THIS CHAT (AND THIS POST IN IT) BE OPENED? One gate for a notification tap and an Activity
/// row tap (audit X1/A5: a row about a deleted post or channel opened a channel, then a sheet that
/// said "Couldn't load replies" and "This reply was deleted"; a deleted channel pushed a blank chat).
/// 2026-09-24 audit: a notification can also outlive its account (sign out of A, sign in as B, tap
/// A's banner, and B was pushed onto a chat it is not in). A chat already in this account's list is
/// fine; otherwise the server is asked. Only a definite answer refuses: offline or any other error
/// still opens, because a real chat the list has not loaded yet must not become a dead tap.
enum OpenGate {
    enum Result: Equatable {
        case open
        /// A public channel or group I am not in and do not follow (2026-11-21): it opens as a
        /// visitor (`ChannelPostLink.open`, the public page), not as my chat.
        case visitor
        /// Not this account's to open (not a member of a private chat, banned, refused by the rules).
        case refused
        /// The chat is no longer there.
        case chatGone
        /// The chat is there; the post is not (deleted, or never was).
        case postGone
    }

    /// The message to show for a refusal, "" for none.
    static func notice(_ r: Result) -> String {
        switch r {
        case .open, .visitor, .refused: return ""
        case .chatGone: return "This channel is no longer available"
        case .postGone: return "This post was deleted"
        }
    }

    static func check(cid: String, mid: String?) async -> Result {
        guard let me = Auth.auth().currentUser?.uid else { return .refused }
        // ⛔ THE OFFICIAL CHAT HAS NO CONVERSATION DOCUMENT (2026-09-28). It is built on the phone
        // from the announcements, so it is never in the chat list's repository and never at
        // `conversations/official-fariin`, and the checks below dropped every tap on its banner.
        // Every signed-in account has it; there is no one it could be the wrong chat for.
        if cid == OfficialChannel.cid { return .open }
        let conv = FirestoreHub.db.collection("conversations").document(cid)
        // A channel I follow is not in the chat repository (2026-11-06: reply alerts go to followers).
        let known = await MainActor.run { ConversationsRepository.shared.conversations.contains { $0.id == cid }
            || ChannelFollows.shared.conversations.contains { $0.id == cid } }
        var visitor = false
        if !known {
            do {
                let snap = try await conv.getDocument()
                guard snap.exists else { return .chatGone }
                // A deleted channel keeps its doc, archived (server grouparchive): gone, not refused.
                if snap.data()?["archivedAt"] != nil { return .chatGone }
                guard let users = snap.data()?["users"] as? [String] else { return .refused }
                // A public channel opens for anyone (2026-11-06 audit: a reply alert to someone who
                // replied without following was dropped).
                let publicChannel = snap.data()?["channel"] as? Bool == true && snap.data()?["isPublic"] as? Bool == true
                if !publicChannel, !users.contains(me) { return .refused }
            } catch {
                // 7 = permissionDenied, by wire number (see StoriesService on why not the SDK enum).
                let ns = error as NSError
                guard ns.domain == FirestoreErrorDomain && ns.code == 7 else { return .open }
                // ⛔ THE RULES REFUSE A CONVERSATION DOCUMENT TO ANYONE NOT IN IT OR FOLLOWING IT,
                // PUBLIC OR NOT (owner 2026-11-21: an Activity quote from public channel "vhh" said
                // "You can't open this channel"). The server's public page answers instead: found =
                // public, open as a visitor; not found / banned / closed = refused, as before.
                let page = await GroupDirectory.preview(name: nil, cid: cid)
                guard case .found = page else { return .refused }
                visitor = true
            }
        }
        // The post: gone when its document is missing or is a tombstone. A read that fails (offline,
        // refused) does not decide anything; the chat opens and says what it can.
        if let mid, await postGone(cid: cid, mid: mid) { return .postGone }
        return visitor ? .visitor : .open
    }

    /// The post alone: true when the server says its document is missing or a tombstone. Any read
    /// that fails or comes from the cache (offline, refused) says nothing, so false. Asked after a
    /// tap has already opened the chat (a public channel's quote, 2026-11-21), and by `check`.
    static func postGone(cid: String, mid: String) async -> Bool {
        guard !cid.isEmpty, !cid.contains("/"), !mid.isEmpty, !mid.contains("/") else { return false }
        let doc = FirestoreHub.db.collection("conversations").document(cid).collection("messages").document(mid)
        guard let m = try? await doc.getDocument(), m.metadata.isFromCache == false else { return false }
        return !m.exists || m.data()?["deleted"] as? Bool == true
    }
}

extension Notification.Name {
    /// A reply alert was tapped for the channel already on screen: that channel's `ThreadView`
    /// spends `AppRouter.pendingRepliesPost` / `pendingReplyTarget` now (audit X5), since it will not
    /// appear again to do it on its own.
    static let openPendingReplies = Notification.Name("AppRouter.openPendingReplies")
}

/// A tapped story push: whose story, which one (may be empty from an odd sender), and when.
/// Equatable so MainShell can key a task on it; `at` makes two taps on the same story distinct.
struct StoryPushTap: Equatable {
    let author: String
    let storyId: String
    let at: Date
}

// App-wide navigation intents (deep links) + which chat is on screen.
@Observable final class AppRouter {
    static let shared = AppRouter()
    private init() {}
    var pendingChatId: String?    // a chat to open from a notification tap
    var pendingAddStory = false   // the widget's Add story: open the story camera
    var pendingChatName: String?  // fallback header name when the conv isn't in the cache yet
    var pendingChatPhoto: String? // fallback header photo
    /// The pending chat is pushed ON TOP of whatever page is showing, with the system's slide,
    /// instead of replacing the stack. Set by a tap made inside a chat (a profile card's Send
    /// Message); a notification tap leaves it false. Cleared with the intent.
    var pendingChatPush = false
    /// The pending chat is pushed AT ONCE, without animation, under the sheet that asked for it, and
    /// only then does that sheet slide down (owner 2026-11-15, the reference app's order: the chosen
    /// chat is already open behind the Forward / Quote sheet as it leaves). Skips every cover wait
    /// in `MainShell.openPendingChat`. Set only by `ForwardPicker`'s one-chat tap; cleared with the
    /// intent. Tagged with the chat it is for: a `pendingChatId` naming any other chat (a
    /// notification tap in the same moment) does not take the immediate path, and clears it.
    /// `afterImmediatePush` is that sheet's dismiss, run one turn after the push.
    /// `immediateToken` tells the picker's 0.5 s fallback whether its own request is still waiting.
    @ObservationIgnored var pendingChatImmediateCid: String?
    @ObservationIgnored var afterImmediatePush: (() -> Void)?
    @ObservationIgnored var immediateToken: UUID?
    /// ⛔ A STORY'S "VIEW POST": THE CHANNEL OPENS UNDER THE STORY (owner 2026-11-15, the reference
    /// app's order). Set by `StoryUnderPush.run`; taken by the stack of the tab on screen (Chats or
    /// Stories), which pushes the chat with no animation while the viewer is still up and writes
    /// `underStoryTaken`; the viewer then drifts away over it. Nobody takes it = the old path.
    var pendingUnderStory: UnderStoryPush?
    @ObservationIgnored var underStoryTaken: UUID?
    /// The shell's selected tab (0 Stories, 1 Calls, 2 Chats), so only that tab's stack takes it.
    @ObservationIgnored var visibleTab = 2
    /// Drops the immediate request, handing back the sheet's dismiss so the caller can run it.
    @discardableResult func takeImmediate() -> (() -> Void)? {
        let close = afterImmediatePush
        pendingChatImmediateCid = nil
        afterImmediatePush = nil
        immediateToken = nil
        return close
    }
    /// The chat takes the place of the page on top (a public group's page that learned I am a
    /// member), in one update, so Back still returns to where that page came from (audit N3).
    var pendingChatReplaceTop = false
    /// Owner, 2026-10-14: "Record voice message" on the No answer page opens this chat with the
    /// voice recorder already running, hands-free. Spent by `ThreadView` when that chat appears.
    /// Stamped (bug hunt K-70): an intent nobody spent at once must not start the mic later.
    var pendingVoiceNoteCid: String? {
        didSet { pendingVoiceNoteAt = pendingVoiceNoteCid == nil ? nil : Date() }
    }
    @ObservationIgnored private(set) var pendingVoiceNoteAt: Date?
    /// A channel post being quoted (owner 2026-11-06): the chat it goes to and the server's quote.
    /// Spent by that chat's `ThreadView`, which shows it above the composer.
    /// A quote on its way into a chat (owner 2026-11-06): the token `QuoteStore.made` resolves, the
    /// card as the post looked on screen, and its picture if one was at hand.
    var pendingQuote: (cid: String, token: String, card: QuoteCard, picture: UIImage?)?
    /// Messages tapped onto one chat in the Forward sheet (owner 2026-11-15): spent by that chat's
    /// `ThreadView`, which stages them above the composer until Send.
    var pendingForward: StagedForward?
    var pendingInviteCode: String? // a kulan://g/<code> invite link to resolve into a Join sheet
    /// A channel admin invite link, fariin.com/a/<code> (2026-10-29): its Accept / Decline sheet.
    var pendingAdminInvite: String?
    /// 2026-09-24 decision D4: a kulan://u/<handle> link, kept like the invite code above until the
    /// app is signed in and on its main screen (RootView opens it then). A link tapped while signed
    /// out used to be dropped, because the lookup needs a session.
    var pendingUserHandle: String?
    /// L-48: `pendingUserHandle` came from a bare fariin.com/<name> link tapped before sign-in, which
    /// may be a public group: RootView asks `GroupDirectory.resolve` first.
    var pendingUserHandleIsName = false
    /// L-48: a story or channel post link tapped before sign-in, opened once the app is on its main screen.
    var pendingStoryId: String?
    var pendingStoryHandle: String?
    /// A tapped "Posted a new story" push (owner 2026-12-03), spent by MainShell.
    var pendingStoryPush: StoryPushTap?
    var pendingPostLink: ChannelPostLink.Target?
    /// 2026-10-19 groups v2: the public group join page to show (GroupDirectory.open → `PublicGroupSheet` on the Chats tab).
    var pendingPublicGroup: PublicGroupTarget?
    var activeChatId: String?     // the chat currently on screen (suppresses its own banners)
    /// Moves each time a chat screen sets `activeChatId`. SwiftUI does not promise the old screen's
    /// disappear before the new one's appear: a screen clears `activeChatId` only while it still
    /// holds the latest claim.
    @ObservationIgnored var activeChatClaim = 0
    /// The group whose replies screen a member has on screen (2026-12-01). Only banner and alert
    /// suppression reads it, beside `activeChatId`. It is NOT `activeChatId`: everything else that
    /// reads that one means the whole chat on screen (the voice note bar, forward and quote into
    /// "this chat", a push tap for "this chat", read marks), and the replies screen is not it.
    @ObservationIgnored var repliesChatId: String?
    /// Moves each time a replies screen sets `repliesChatId` (same rule as `activeChatClaim`).
    @ObservationIgnored var repliesChatClaim = 0
    /// A specific message to land on once that chat is open, rather than opening wherever the chat
    /// normally opens. Set beside `pendingChatId`, consumed once by ThreadView.
    ///
    /// Added for the floating voice-note bar: it could say WHICH CHAT the note was in and nothing more,
    /// so tapping it dropped you at the bottom to hunt for the one bubble that was moving. Everything
    /// else was already there — the player knows the message id, and the thread already knows how to
    /// page back to a message and flash it, because that is what a tap on a reply quote does. This is
    /// the wire between them. Nothing else sets it, so every other caller behaves exactly as before.
    var pendingMessageId: String?
    /// A reply alert tapped: open this post's Replies once its channel is on screen.
    /// `at` lets a stale one (its channel never opened) be ignored later (2026-11-06 verify pass).
    /// `quotes`: the sheet opens on its Quotes tab (a "quoted your post" alert or Activity row, audit A14).
    var pendingRepliesPost: (cid: String, mid: String, at: Date, quotes: Bool)?
    /// The comment a reply alert was about (thread `rid`, answer `aid`): once that post's Replies are
    /// open, the sheet scrolls to it with its thread open and flashes it. Spent by `PostThreadSheet`.
    var pendingReplyTarget: (mid: String, rid: String, aid: String?, at: Date)?
    /// A message notification tapped (owner 2026-11-07): the message it announced. That chat's
    /// `ThreadView` opens at the newest and waits for this message to arrive, rather than landing on
    /// an unread row worked out from a cache that does not hold it yet. Not `pendingMessageId`,
    /// which pages back to a message and flashes it. `at` lets a stale one be ignored.
    var pendingOpenMid: (cid: String, mid: String, at: Date)?
}

// Clear a chat's delivered notifications + fix the app badge when you read it.
enum NotificationCleaner {
    /// Banners for messages whose disappearing timer has run out (owner, 2026-10-07: the message
    /// went from the chat but its notification stayed). The push carries the message's `expiresAt`
    /// in milliseconds, so the phone can tell without opening the chat. Run from the chat list's
    /// burn tick and when the app comes to the front.
    static func pruneExpired() {
        let center = UNUserNotificationCenter.current()
        // 2026-11-26 (audit A60): the push's `expiresAt` is server time; a fast phone clock pulled
        // a disappearing message's banner the moment it arrived.
        let now = ServerClock.now.timeIntervalSince1970 * 1000
        center.getDeliveredNotifications { notes in
            let dayAgo = Date().addingTimeInterval(-86_400)
            let ids = notes.filter { note in
                // A story lives a day, and its banner carries its picture (bug hunt J-52).
                if (note.request.content.userInfo["kind"] as? String) == "story" { return note.date < dayAgo }
                guard let raw = note.request.content.userInfo["expiresAt"],
                      let ms = Double("\(raw)") else { return false }
                return ms <= now
            }.map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// The banner of a message deleted for everyone (bug search 2026-11-01): it carried the decrypted
    /// words, and only expiry had a cleanup. The push carries `mid` for this.
    /// `completion` runs once the removal has been handed to iOS (any thread).
    static func remove(messageId: String, completion: (() -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let ids = notes.filter { ($0.request.content.userInfo["mid"] as? String) == messageId }
                .map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            completion?()
        }
    }

    private static var lastDeletedCheck: Date?

    /// Banners left up for messages that have gone since, in chats that are not open. One read per
    /// banner, twenty banners at most, once a minute. An answer from the local copy proves nothing.
    static func pruneDeleted() {
        if let last = lastDeletedCheck, Date().timeIntervalSince(last) < 60 { return }
        lastDeletedCheck = Date()
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let nowMs = ServerClock.now.timeIntervalSince1970 * 1000   // 2026-11-26 (audit A60): server time, as `expiresAt` is (ServerClock)
            let items = notes.prefix(20).compactMap { note -> (id: String, cid: String, mid: String, expired: Bool)? in
                let info = note.request.content.userInfo
                guard let cid = info["cid"] as? String, let mid = info["mid"] as? String else { return nil }
                // The push carries a disappearing message's due time as `expiresAt` (ms, as text).
                let expired = info["expiresAt"].flatMap { Double("\($0)") }.map { $0 <= nowMs } ?? false
                return (note.request.identifier, cid, mid, expired)
            }
            // Story banners too (bug hunt J-52): a story deleted, removed or no longer mine to see takes
            // its picture off the lock screen. The rules refuse a story only when I may not open it.
            let stories = notes.prefix(20).compactMap { note -> (id: String, sid: String)? in
                let info = note.request.content.userInfo
                guard (info["kind"] as? String) == "story", let sid = info["storyId"] as? String,
                      !sid.isEmpty else { return nil }
                return (note.request.identifier, sid)
            }
            guard !items.isEmpty || !stories.isEmpty else { return }
            Task {
                var ids: [String] = []
                for item in items {
                    guard let d = try? await FirestoreHub.db.collection("conversations").document(item.cid)
                        .collection("messages").document(item.mid).getDocument(source: .server) else { continue }
                    // A 1:1 message doc can be gone only because it was delivered (deleteDelivered,
                    // bug hunt K-53): there only a delete mark means deleted, or a disappearing
                    // message whose time has run out (its banner must not outlive it).
                    let oneToOne = item.cid.contains("_")
                    if (!d.exists && (!oneToOne || item.expired)) || d.get("deleted") as? Bool == true {
                        ids.append(item.id)
                    }
                }
                for s in stories {
                    do {
                        let d = try await FirestoreHub.db.collection("stories").document(s.sid).getDocument(source: .server)
                        if !d.exists { ids.append(s.id) }
                    } catch {
                        let ns = error as NSError
                        if ns.domain == FirestoreErrorDomain, ns.code == FirestoreErrorCode.permissionDenied.rawValue {
                            ids.append(s.id)
                        }
                    }
                }
                if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            }
        }
    }

    static func clear(cid: String) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let ids = notes
                .filter { ($0.request.content.userInfo["cid"] as? String) == cid }
                .map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
        // Badge = total unread across the OTHER chats (this one is now read), counted with the SAME
        // filter the in-app badges use (audit): a silently blocked contact's messages still increment
        // unread, but every surface in the app shows 0 for that chat, so the springboard badge landed
        // on a number the user could neither see nor clear — and it leaked that their messages arrive.
        // Hidden legacy groups are excluded for the same reason.
        let total = badgeTotal(excluding: cid)
        lastSetBadge = total
        center.setBadgeCount(total)
    }

    /// The springboard badge as the chat list sees it. One filter for both callers, so the number a
    /// read sets and the number a snapshot sets cannot disagree.
    private static func badgeTotal(excluding cid: String?) -> Int {
        let me = Auth.auth().currentUser?.uid ?? ""
        guard !me.isEmpty else { return 0 }
        // ⛔ THE OFFICIAL CHAT COUNTS HERE TOO (2026-09-28), as it already does on the Chats tab
        // (`ChatsView.unreadChatsBadge`, which says why a muted channel still counts). The springboard
        // summed the repository only, and the official row is not in it, so the two badges disagreed.
        let official = [OfficialChannelStore.shared.listEntry].compactMap { $0 }
        // D5 (owner 2026-11-12): a private chat counts what its row shows (the phone's own unread).
        let repo = ConversationsRepository.shared
        let rows = repo.conversations.map { repo.shown($0, me: me) }
        let total = (rows + official)
            .filter { $0.id != cid && !$0.isCleared(me) && !$0.isArchived(me) && !$0.isBlockedByMe(me)
                      && (Flags.groupsEnabled || !$0.isGroup)
                      && MessageRequests.stance($0, myUid: me) != .incoming }   // as the Chats tab
            .reduce(0) { min($0 + $1.unread(me), SafeNum.countCap) }   // H-6: never overflows
        return max(0, total)
    }

    /// 2026-09-24 fix-all #166: reading a chat on another device lowers `unreadCount` there, and that
    /// lands here through the chat-list listener, but only a read ON THIS device used to reset the
    /// badge, so it overstated until the next push. The list now calls this on every published
    /// snapshot. Skipped while nothing changed, so a typing flag does not touch the badge at all.
    nonisolated(unsafe) private static var lastSetBadge: Int?
    /// Sign-out set the icon to 0 behind this memo, so the next account's first count was skipped
    /// whenever it happened to equal the old one.
    static func forgetBadge() { lastSetBadge = nil }
    @MainActor static func syncBadgeFromList() {
        guard ConversationsRepository.shared.hasLoaded else { return }
        let total = badgeTotal(excluding: nil)
        guard total != lastSetBadge else { return }
        lastSetBadge = total
        UNUserNotificationCenter.current().setBadgeCount(total)
    }
}

enum Push {
    static var latestVoipToken: String?

    /// The one place tokens are WRITTEN now: users/{uid}/push/tokens, which only its
    /// owner can read — a stolen uid no longer surrenders the account's push tokens.
    /// The second write scrubs this device's token off the old world-readable fields
    /// (harmless no-op once stage 4 deletes them). Two separate writes on purpose:
    /// registering in the new home must never be hostage to the old home's cleanup.
    static func saveToken(field: String, token: String, uid: String) {
        let user = FirestoreHub.db.collection("users").document(uid)
        user.collection("push").document("tokens")
            .setData([field: FieldValue.arrayUnion([token])], merge: true)
        // Only OUR token comes off — this account's other, not-yet-updated devices keep
        // their old-field tokens (the server still reads those) until they update too.
        user.updateData([field: FieldValue.arrayRemove([token])])
    }

    /// Persist the VoIP token once we're signed in (PushKit can fire before login).
    static func saveVoipToken() {
        // Show Notifications off (bug hunt K-64): every launch re-saved the ring token, so calls rang anyway.
        guard UserDefaults.standard.object(forKey: "notif.push") as? Bool ?? true else { return }
        guard let token = latestVoipToken, let uid = Auth.auth().currentUser?.uid else { return }
        saveToken(field: "voipTokens", token: token, uid: uid)
        // owner, 2026-10-06: the same token again under `groupRingTokens`. That field tells the
        // server this build understands a group ring; a phone without it keeps getting the plain
        // notification. Written to the private push doc ONLY: it never lived on the user doc, so
        // there is nothing to scrub there (and `saveToken`'s scrub would create the field).
        // Audit M-004, 2026-10-07: and under `voipCancelTokens`, in the same write. That field tells
        // the server this build handles a cancel push (kind "callcancel" / "groupringcancel"); the
        // server sends those only there, so an older build never gets a push it would ring for.
        FirestoreHub.db.collection("users").document(uid).collection("push").document("tokens")
            .setData(["groupRingTokens": FieldValue.arrayUnion([token]),
                      "voipCancelTokens": FieldValue.arrayUnion([token]),
                      // 1:1 audit r3 F6/J8, 2026-10-08: this build names the caller itself (from its
                      // own chats), so the server leaves the name out of its ring push through Apple.
                      "voipNamelessTokens": FieldValue.arrayUnion([token])], merge: true)
        // And on this device's row, so a remote sign-out can pull this device's ring token.
        Task { @MainActor in DeviceRegistry.shared.recordVoipToken(token) }
    }

    /// Ask for permission, then register with APNs (FCM token follows via the delegate).
    /// Safe to call on every launch once signed in — iOS only prompts once.
    /// Respects the user's own Show Notifications switch: boot calls this unconditionally, so
    /// without the check a launch re-registered a device the user had deliberately turned off.
    ///
    /// NEVER A COLD POPUP (first-run rebuild, 2026-09-24). On a phone that has not been asked yet,
    /// this does NOT ask: the first-run explainer screen (`NotificationsExplainerView`) does, after
    /// saying why. `askIfUndecided` is for the two places a person has just asked for notifications
    /// themselves: that screen's Continue, and the Show Notifications switch in Settings. A phone
    /// that already answered is unaffected either way: iOS answers without showing anything.
    static func register(askIfUndecided: Bool = false) {
        finishRetire()   // F-8: a sign-out whose token removal never landed
        // Show Notifications off survives a log out or a new phone: the wipe clears the local switch,
        // so a sign-in with none asks the account (`users.notifPush`).
        if UserDefaults.standard.object(forKey: "notif.push") == nil, let me = Auth.auth().currentUser?.uid {
            Task {
                guard let d = try? await FirestoreHub.db.collection("users").document(me).getDocument().data(),
                      d["notifPush"] as? Bool == false,
                      UserDefaults.standard.object(forKey: "notif.push") == nil else { return }
                UserDefaults.standard.set(false, forKey: "notif.push")
                await unregister()
            }
        }
        guard UserDefaults.standard.object(forKey: "notif.push") as? Bool ?? true else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined && !askIfUndecided { return }
            center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
                guard granted else { return }
                DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
            }
        }
        // SAVE THE TOKEN WE ALREADY HOLD, for whoever is signed in NOW (audit, 2026-09-24). The FCM
        // delegate only fires when the token is minted or rotates, and it drops it when nobody is
        // signed in. Sign out (which strips the token) and sign in again, or into another account,
        // in the same run, and the token is unchanged, so the delegate never fires and the new
        // account got no pushes until the next cold launch. Same write as the delegate's.
        if !retirePending, let token = Messaging.messaging().fcmToken, let uid = Auth.auth().currentUser?.uid {
            saveToken(field: "fcmTokens", token: token, uid: uid)
            Task { @MainActor in DeviceRegistry.shared.recordFCMToken(token) }
        }
        // The official channel's topics read the same switch, and nothing else would put this phone
        // back in them: they are a Firebase-side subscription, not a token, so turning Show
        // Notifications off and on again leaves the announcement side silent forever unless it is
        // re-derived here.
        //
        // Boot calls this before anybody is signed in, hence the explicit check: a phone sitting on
        // the sign-in screen must not be in a topic. Once signed in, the channel's own state
        // listener takes over and syncs on every launch anyway.
        OfficialPushTopics.sync(muted: OfficialChannelStore.shared.state.isMutedNow,
                                signedIn: Auth.auth().currentUser != nil)
    }

    /// Set once the first-run notifications screen has been answered, Continue or Not now, so it
    /// is shown once per install. Deleting the app clears it along with every other default.
    private static let explainerSeenKey = "firstRun.notificationsExplainerSeen"

    /// Should the first-run notifications screen show? Only on a phone iOS has never asked, with
    /// the Show Notifications switch on, and only until the screen has been answered once. A person
    /// who already allowed or refused goes straight past it. A local check, no network.
    static func needsExplainer() async -> Bool {
        guard !DemoMode.active else { return false }
        guard UserDefaults.standard.object(forKey: "notif.push") as? Bool ?? true else { return false }
        guard !UserDefaults.standard.bool(forKey: explainerSeenKey) else { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .notDetermined
    }

    /// The explainer's answer. Continue shows the system popup and waits for it, so the screen
    /// stays put underneath until the person has chosen; Not now asks nothing.
    static func finishExplainer(allow: Bool) async {
        UserDefaults.standard.set(true, forKey: explainerSeenKey)
        guard allow else { return }
        let granted = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .badge, .sound])) ?? false
        guard granted else { return }
        await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
    }

    /// Stop push to this device: drop its FCM token so the Cloud Function skips it,
    /// AND its VoIP token — otherwise a logged-out phone keeps getting CallKit ring
    /// pushes for an account that isn't signed in here anymore (ghost rings).
    // Async so sign-out can AWAIT the removals — fire-and-forget writes raced signOut
    // and lost auth mid-flight, leaving stale tokens (ghost pushes after logout).
    /// true when the tokens are off the account (or there was nothing to remove).
    @discardableResult
    static func unregister(onlyFor expected: String? = nil) async -> Bool {
        // Sign-out passes its own uid: if another account is signed in by now, its topics and
        // tokens are not ours to drop.
        if let expected, Auth.auth().currentUser?.uid != expected { return true }
        // BEFORE the uid guard. Dropping the tokens is an account-scoped job and rightly gives up
        // without one, but a topic subscription belongs to the handset: it would survive the
        // sign-out and keep announcing to whoever picks the phone up next.
        OfficialPushTopics.leaveAll()
        guard let uid = Auth.auth().currentUser?.uid else { return false }
        let db = FirestoreHub.db
        let doc = db.collection("users").document(uid)
        var updates: [String: Any] = [:]
        if let token = Messaging.messaging().fcmToken { updates["fcmTokens"] = FieldValue.arrayRemove([token]) }
        if let voip = latestVoipToken { updates["voipTokens"] = FieldValue.arrayRemove([voip]) }
        guard !updates.isEmpty else { return true }
        // ONE atomic batch, RETRIED. The old code swallowed failures (try?), so a transient blip at sign-out
        // left this phone's tokens under the signed-out account → calls to it kept ringing this phone after
        // switching accounts (ghost calls). Retry so the removal actually lands. (CallService.watchRingingCancel
        // is the belt: it ends any call whose callee isn't the account signed in here.)
        // BOTH homes in the batch: old fields (pre-move builds wrote there) and push/tokens
        // (this build writes there). setData(merge:) on the push doc, not updateData — on an
        // account that never saw this build the doc doesn't exist, and a NOT_FOUND would sink
        // the whole batch, old-field removals included.
        for attempt in 0..<3 {
            if let expected, Auth.auth().currentUser?.uid != expected { return false }
            let batch = db.batch()
            batch.updateData(updates, forDocument: doc)
            // owner, 2026-10-06: the group ring token leaves with the VoIP token. Push doc only:
            // the user doc never had the field, and its rules must not be asked about it.
            var pushUpdates = updates
            if let voip = latestVoipToken {
                pushUpdates["groupRingTokens"] = FieldValue.arrayRemove([voip])
                pushUpdates["voipCancelTokens"] = FieldValue.arrayRemove([voip])   // audit M-004
                pushUpdates["voipNamelessTokens"] = FieldValue.arrayRemove([voip])   // 1:1 audit r3 F6
            }
            batch.setData(pushUpdates, forDocument: doc.collection("push").document("tokens"), merge: true)
            do { try await batch.commit(); return true }
            catch {
                if attempt == 2 { return false }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        return false
    }

    // MARK: F-8, a sign-out whose token removal did not land

    /// Set by a sign-out before it removes the tokens, cleared when the removal lands. Still set
    /// afterwards: the FCM token itself is deleted with FCM, so the old account's pushes stop here
    /// even though its list still names the token (the server drops tokens FCM calls unregistered).
    /// No token is saved for anyone until that delete lands; every launch tries again.
    private static let retireKey = "push.retireFCM.v1"
    static var retirePending: Bool { UserDefaults.standard.bool(forKey: retireKey) }
    static func markRetire() { UserDefaults.standard.set(true, forKey: retireKey) }
    static func clearRetire() { UserDefaults.standard.removeObject(forKey: retireKey) }

    /// Deletes the FCM token when a retire is pending, then asks for a fresh one (the delegate
    /// saves it for whoever is signed in by then, `register` at the next sign-in otherwise).
    static func finishRetire() {
        guard retirePending else { return }
        Messaging.messaging().deleteToken { error in
            guard error == nil else { return }
            clearRetire()
            Messaging.messaging().token { _, _ in }
        }
    }
}
