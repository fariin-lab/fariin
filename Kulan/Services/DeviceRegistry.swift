import Foundation
import UIKit
import FirebaseAuth
import FirebaseFirestore
import FirebaseMessaging
import FirebaseFunctions

/// Every phone signed in to this account, as a real list you can act on.
///
/// Replaces the old "Linked Devices" screen, which advertised a desktop app that does not
/// exist. the reference app's Devices screen was the reference: what is signed in, which one you are
/// holding, and a way to throw the others off.
///
/// The record lives at `users/{uid}/devices/{deviceId}`, keyed by `identifierForVendor` —
/// stable for as long as Fariin stays installed, and reset by a delete + reinstall, which is
/// the behaviour we want: a reinstall IS a new session.
///
/// TWO THINGS THIS DELIBERATELY DOES NOT PROMISE (both true of the reference app's screen too):
///  * A device that is switched off is signed out when it next opens, not the instant you tap.
///    Its push tokens go immediately though, so it stops ringing and stops receiving right away.
///  * Messages already on that phone stay on it. They are stored locally and encrypted, and no
///    server command can reach in and delete them.
@MainActor
final class DeviceRegistry: ObservableObject {
    static let shared = DeviceRegistry()
    private init() {
        // 2026-09-28: back in after a refusal (see `SessionRecovery`). A registration write the
        // server refused left `registered` false and nothing watching; a watcher an error ended is
        // nil now. Either way, pick up where it stopped.
        recoveredObserver = NotificationCenter.default.addObserver(
            forName: SessionRecovery.recovered, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let registry = DeviceRegistry.shared
                    if !registry.registered { registry.start() } else { registry.watchThisDevice() }
                }
            }
        // 2026-10-20 (owner): after `FirestoreHub.swap` the watcher belongs to the stuck client, and
        // a heartbeat or registration write may be waiting on it for ever. Let go of the watcher
        // off-main, start a new heartbeat (the old task ends at its next turn, it is cancelled), and
        // watch or register again on the fresh client.
        swapObserver = NotificationCenter.default.addObserver(
            forName: FirestoreHub.swapped, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let registry = DeviceRegistry.shared
                    guard registry.uid != nil else { return }
                    FirestoreHub.drop([registry.watcher])
                    registry.watcher = nil
                    if registry.registered {
                        let beating = registry.heartbeat != nil
                        registry.stopHeartbeat()
                        if beating { registry.startHeartbeat() }
                        registry.watchThisDevice()
                    } else {
                        registry.start()
                    }
                }
            }
    }
    private var recoveredObserver: NSObjectProtocol?
    private var swapObserver: NSObjectProtocol?

    /// Set when the server says this device's record is gone: someone signed us out from
    /// another phone. RootView watches this and performs the sign-out.
    @Published private(set) var revoked = false

    private var watcher: ListenerRegistration?
    private var registered = false

    private var db: Firestore { FirestoreHub.db }
    private var uid: String? { Auth.auth().currentUser?.uid }

    /// This install's id. Empty only if iOS refuses to give one, in which case we skip the
    /// whole feature rather than invent an id that would multiply on every launch.
    /// `nonisolated` because `DeviceSession` (a plain struct, built off the Firestore callback)
    /// compares against it.
    ///
    /// ⛔ ONE PHONE, ONE RECORD, ACROSS REINSTALLS — 2026-10-14, for the five-device limit.
    /// `identifierForVendor` is a new value after the app is deleted and installed again, so the
    /// same phone came back as a second device and the stale record counted against the limit. The
    /// first id this install ever used is kept in the Keychain (`ThisDeviceOnly`: never synced to
    /// another phone, never restored onto one) and reused. An existing install adopts its current
    /// `identifierForVendor`, so no record anywhere changes id.
    nonisolated static let thisDeviceId: String = {
        let key = "device.installId"
        let read = Keychain.lookup(key)
        if let saved = read.value, !saved.isEmpty { return saved }
        let vendor = UIDevice.current.identifierForVendor?.uuidString ?? ""
        // Saved only when the Keychain answered "not there". Locked (a launch before the first
        // unlock) is a different answer: writing then could replace an id it simply cannot read.
        if read.notFound, !vendor.isEmpty { Keychain.set(key, vendor) }
        return vendor
    }()

    /// ⛔ A NEW SIGN-IN CANNOT SIGN OUT OLDER DEVICES FOR 24 HOURS — owner, 2026-10-14. The reference
    /// messenger's rule, from its API docs (`FRESH_RESET_AUTHORISATION_FORBIDDEN`: "You can't logout
    /// other sessions if less than 24 hours have passed since you logged on the current session").
    /// The clock is this sign-in's `auth_time`, which the server signs into the token, so nothing on
    /// the phone can move it. The SERVER enforces it (firestore.rules, devices; revokeDeviceSessions);
    /// this copy only lets the page say so before asking.
    nonisolated static let freshSessionWindow: TimeInterval = 24 * 60 * 60

    /// Seconds until this sign-in may sign out other devices; 0 once it can. nil when it could not be
    /// read, which callers treat as "unknown" and leave to the server.
    func freshSessionRemaining() async -> TimeInterval? {
        guard let result = try? await Auth.auth().currentUser?.getIDTokenResult() else { return nil }
        let left = result.authDate.addingTimeInterval(Self.freshSessionWindow).timeIntervalSinceNow
        return max(0, left)
    }

    /// Set together with `revoked` when the server refused this phone because the account is
    /// already on `maxDevices` devices, so the notice can say that instead of "signed out".
    @Published private(set) var refusedForLimit = false
    nonisolated static let maxDevices = 5

    /// Set together with `revoked` when a newer sign-in on another phone signed this one out (one
    /// phone per account, owner 2026-10-30), so the notice says that.
    @Published private(set) var replacedByNewPhone = false

    /// The server's note that a newer sign-in replaced this phone (`enforceDeviceLimit`).
    /// L-30: nil = could not ask, which is not "no".
    private func wasReplaced(_ uid: String) async -> Bool? {
        await Self.noteExists(db.collection("users").document(uid).collection("deviceReplaced").document(Self.thisDeviceId))
    }

    /// The server's note that it removed this phone's new record for the device limit. nil = could not ask.
    private func wasRefusedForLimit(_ uid: String) async -> Bool? {
        await Self.noteExists(db.collection("users").document(uid).collection("deviceRefusals").document(Self.thisDeviceId))
    }

    /// L-30: one sign-out note read. nil ONLY when the network or the server could not be reached
    /// (offline, unavailable, timed out): that says nothing about why. A refusal (permission denied,
    /// unauthenticated) or any other answer means the account is gone, so it is no note (false).
    private static func noteExists(_ ref: DocumentReference) async -> Bool? {
        do {
            return try await ref.getDocument(source: .server).exists
        } catch {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain { return nil }
            if ns.domain == FirestoreErrorDomain,
               ns.code == FirestoreErrorCode.unavailable.rawValue
                || ns.code == FirestoreErrorCode.deadlineExceeded.rawValue {
                return nil
            }
            return false
        }
    }

    /// L-30: why this phone's record went could not be read, so its history and key are not wiped
    /// on the way out (a flaky read must never cost every earlier message).
    private var reasonUnknown = false
    /// L-30: the account this phone last registered or watched for. Firebase may have signed itself
    /// out already when the session ends (`sessionEnded`), so the wipe of an account that is gone
    /// for good still knows whose history it is.
    private var lastUid: String?
    /// L-30: my record's `createdAt` as last seen, so a newer record in a snapshot that no longer
    /// holds mine still reads as "replaced by a new phone".
    private var myCreatedAt: Date?

    /// Reads both notes and sets the reason flags from them.
    private func readSignOutReason(_ uid: String) async {
        let limit = await wasRefusedForLimit(uid)
        let replaced = await wasReplaced(uid)
        refusedForLimit = limit == true
        replacedByNewPhone = replacedByNewPhone || replaced == true
        reasonUnknown = limit == nil || replaced == nil
    }

    private func devices(_ uid: String) -> CollectionReference {
        db.collection("users").document(uid).collection("devices")
    }

    /// "This install has been registered for this account before." Per account, so signing in as
    /// somebody else on the same phone starts clean. UserDefaults on purpose: a delete-and-reinstall
    /// clears it, and a reinstall IS a new session (`identifierForVendor` resets with it too).
    nonisolated private static func registeredKey(_ uid: String) -> String { "device.registered.\(uid)" }

    /// L-34: the marker holds this install's own id, so one carried to a new phone by Quick Start or
    /// an iCloud backup (whose install id is new: it lives in a ThisDeviceOnly Keychain item) is not
    /// this install's and reads as "never registered", not as "signed out from another device".
    /// A marker from an older build is `true`, counted as before, and rewritten on the next register.
    nonisolated static func hasRegistered(_ uid: String) -> Bool {
        let value = UserDefaults.standard.object(forKey: registeredKey(uid))
        if let id = value as? String { return !id.isEmpty && id == thisDeviceId }
        return (value as? Bool) == true
    }

    // MARK: - This device

    /// Record this device and start watching for a remote sign-out. Safe to call on every
    /// launch and after every sign-in.
    func start() {
        Task { await registerThisDevice() }
    }

    private func registerThisDevice() async {
        guard let uid, !Self.thisDeviceId.isEmpty else { return }
        lastUid = uid
        let ref = devices(uid).document(Self.thisDeviceId)

        var data: [String: Any] = [
            "model": UIDevice.current.model,                       // "iPhone"
            "hardware": Self.hardwareIdentifier,                   // "iPhone16,1" — for support, not shown
            "os": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "appVersion": Self.appVersion,
            "lastSeenAt": FieldValue.serverTimestamp(),
        ]
        // ⚠️ SIGNED OUT WHILE WE WERE CLOSED. Until now this method wrote the record back
        // unconditionally, so signing a device out from another phone only ever worked against a
        // phone that happened to be RUNNING and listening. A closed one simply re-created its own
        // record on next launch and carried on — while the screen's own footer promised it would be
        // signed out the next time it was opened. The automatic sweep on the server has the same
        // dependency, so this had to be true before that could mean anything.
        //
        // The local marker is what makes the question answerable: an account with NO record and no
        // marker is a first launch, and an account with no record but a marker had one taken away.
        // `source: .server` because Firestore answers from its cache when offline and reports a
        // document it has never seen as missing — which would sign people out for being on a plane.
        // A throw means we could not ask, so we say nothing and register as before.
        let marker = Self.registeredKey(uid)
        let hadRegistered = Self.hasRegistered(uid)
        var existing: DocumentSnapshot?
        do {
            let fromServer = try await ref.getDocument(source: .server)
            existing = fromServer
            if !fromServer.exists && hadRegistered {
                await readSignOutReason(uid)
                revoked = true
                return
            }
        } catch {
            existing = try? await ref.getDocument()   // offline: fall through and write as before
        }
        // A key made by a build before 2026-11-10 carries no date, and the chat needs one to tell
        // history from before this phone apart (Crypto `keysHeldSince`). This phone's first sign-in
        // for the account is that date in practice; Crypto ignores it once a date is stored.
        if let first = (existing?.data()?["createdAt"] as? Timestamp)?.dateValue() {
            Crypto.shared.noteDeviceSignedIn(first, uid: uid)
        }

        // First sign-in on this device sets the date it started. Written only when the record
        // is new, so "signed in on" keeps meaning the first time, not the last launch.
        if existing?.exists != true {
            data["createdAt"] = FieldValue.serverTimestamp()
            // When this sign-in happened, as the server signed it into the token. The rules check it
            // equals the token's own `auth_time`, so it cannot be backdated; it is what lets this
            // phone remove its OWN record inside its first 24 hours (signing out) while still
            // refusing it everybody else's. Left out if the token cannot be read; the rules allow that.
            if let at = try? await Auth.auth().currentUser?.getIDTokenResult().authDate {
                data["authTime"] = Int(at.timeIntervalSince1970)
            }
        }

        // Tokens that came in before the record existed ride on this write.
        data.merge(pendingTokens) { $1 }
        pendingTokens = [:]
        do {
            try await ref.setData(data, merge: true)
            UserDefaults.standard.set(Self.thisDeviceId, forKey: marker)   // L-34: this install's id
            registered = true
            // …and any that arrived while it was in flight.
            if !pendingTokens.isEmpty {
                let late = pendingTokens
                pendingTokens = [:]
                writeTokenFields(late)
            }
            watchThisDevice()
            startHeartbeat()   // the registration write IS the first beat; this keeps it honest after
            // "Location: Kampala, Uganda" on the device sheet (owner, 2026-09-30). The SERVER works
            // it out from the address this request arrives from and writes it on the record; the
            // phone sends no position and asks for no location permission. Approximate, city
            // level, and refreshed on each launch. A failure just leaves the row out.
            let deviceId = Self.thisDeviceId
            Task {
                _ = try? await Functions.functions(region: "me-central1")
                    .httpsCallable("recordDeviceLocation").call(["deviceId": deviceId])
            }
        } catch {
            // A failed write must NOT arm the watcher: it would see no record and sign the
            // user out of a device that simply never managed to register.
            registered = false
            // Keep the tokens for the next attempt (SessionRecovery calls `start` again).
            for (k, v) in data where k == "fcmToken" || k == "voipToken" {
                if pendingTokens[k] == nil { pendingTokens[k] = v }
            }
        }
    }

    // MARK: - Heartbeat

    /// ⚠️ `lastSeenAt` USED TO MEAN "last launched". It was written when the device registered
    /// (a cold launch) and when a push token changed, and nowhere else — so a phone you had used all
    /// week still read "Last active 3 days ago", and the inactivity sweep on the server reads this
    /// exact field to decide what to sign out. Both of those need it to mean what it says.
    ///
    /// A timer rather than one write per foreground: an app left open for an hour is in use for that
    /// hour, and nothing else was going to say so. Five minutes is the interval the list's "Active
    /// now" is drawn against, so the two agree by construction.
    private var heartbeat: Task<Void, Never>?
    private var lastTouch: Date?
    private static let heartbeatInterval: TimeInterval = 300

    /// Start marking this device active. Call when the app comes to the front; safe to call twice.
    func startHeartbeat() {
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                await self?.touch()
                try? await Task.sleep(nanoseconds: UInt64(Self.heartbeatInterval * 1_000_000_000))
            }
        }
    }

    /// Stop when the app goes to the back. What is already written stands: the device was last
    /// active when it was last in front, which is exactly what the list should say.
    func stopHeartbeat() {
        heartbeat?.cancel()
        heartbeat = nil
    }

    private func touch() async {
        guard let uid, !Self.thisDeviceId.isEmpty, registered else { return }
        // A foreground and a timer tick can land together; one write is enough.
        if let lastTouch, Date().timeIntervalSince(lastTouch) < 60 { return }
        lastTouch = Date()
        try? await devices(uid).document(Self.thisDeviceId)
            .setData(["lastSeenAt": FieldValue.serverTimestamp()], merge: true)
    }

    // MARK: - Automatic sign-out of devices nobody uses

    /// How long a device may sit unopened before the server signs it out, in days. 0 = never.
    /// Stored on the account, not on the phone, because the sweep that acts on it runs on the
    /// server and because the answer should follow you to a new phone.
    /// `nonisolated` like `thisDeviceId` above and for the same reason: the Devices screen reads
    /// them where a main-actor hop would be noise, and they are constants.
    nonisolated static let autoSignOutOptions = [0, 30, 90, 180, 365]
    nonisolated static let autoSignOutDefaultDays = 180

    func autoSignOutDays() async -> Int {
        guard let uid else { return Self.autoSignOutDefaultDays }
        let snap = try? await db.collection("users").document(uid).getDocument()
        return snap?.get("deviceAutoSignOutDays") as? Int ?? Self.autoSignOutDefaultDays
    }

    func setAutoSignOutDays(_ days: Int) async throws {
        guard let uid else { throw AuthFlowError.notSignedIn }
        try await db.collection("users").document(uid)
            .setData(["deviceAutoSignOutDays": days], merge: true)
    }

    /// Keep the push tokens on the record, so signing this device out from another phone can
    /// strip exactly this device's tokens and nothing else.
    func recordFCMToken(_ token: String) { writeTokenFields(["fcmToken": token]) }

    func recordVoipToken(_ token: String) { writeTokenFields(["voipToken": token]) }

    /// Push tokens that arrived before this phone's record existed (2026-10-14). A record may only be
    /// CREATED with the server's `createdAt` (firestore.rules, devices), and a token write landing
    /// first used to create it bare. They wait here and ride on the registration write, or are
    /// written straight after it.
    private var pendingTokens: [String: Any] = [:]

    private func writeTokenFields(_ fields: [String: Any]) {
        guard let uid, !Self.thisDeviceId.isEmpty else { return }
        guard registered else { pendingTokens.merge(fields) { $1 }; return }
        var data = fields
        data["lastSeenAt"] = FieldValue.serverTimestamp()
        devices(uid).document(Self.thisDeviceId).setData(data, merge: true)
    }

    /// Watch the account's device list. Our record gone = another device signed us out. A NEWER
    /// record appearing = a new sign-in, and the server (`enforceDeviceLimit`) is about to remove
    /// us; we go now instead of waiting for its trigger to start (owner 2026-11-19: the old phone
    /// lagged seconds behind). "Newer" is the server's own order: later `createdAt`, ties by id.
    private func watchThisDevice() {
        guard let uid, watcher == nil, !Self.thisDeviceId.isEmpty else { return }
        lastUid = uid
        let me = Self.thisDeviceId
        watcher = devices(uid).addSnapshotListener { [weak self] snap, error in
            guard let self, self.registered else { return }
            // 2026-09-28: an error ends the watcher for good, and `watcher == nil` above kept the dead
            // one, so a sign-out from another phone went unnoticed until a restart. Let it go; the
            // `recovered` observer in `init` watches again.
            if snap == nil, error != nil {
                Task { @MainActor in
                    self.watcher?.remove()
                    self.watcher = nil
                    SessionRecovery.noteRefusal(error, "this device")
                }
                return
            }
            // `isFromCache` matters: offline, Firestore reports a document it has never seen as
            // missing. Only the SERVER's word that it is gone counts as a sign-out.
            guard let snap, !snap.metadata.isFromCache else { return }
            let mine = snap.documents.first { $0.documentID == me }
            if let mine {
                // Our own createdAt still pending (just registered) = nothing to compare yet.
                guard let myAt = (mine.data()["createdAt"] as? Timestamp)?.dateValue() else { return }
                Task { @MainActor in self.myCreatedAt = myAt }
                let newer = snap.documents.contains { d in
                    guard d.documentID != me,
                          let at = (d.data()["createdAt"] as? Timestamp)?.dateValue() else { return false }
                    return at > myAt || (at == myAt && d.documentID > me)
                }
                guard newer else { return }
                Task { @MainActor in
                    guard !self.revoked else { return }
                    self.replacedByNewPhone = true
                    self.revoked = true
                }
                return
            }
            // L-30: a newer record in this same snapshot is a new phone taking over, whatever the
            // note read says.
            let docs = snap.documents
            Task { @MainActor in
                guard !self.revoked else { return }
                if let myAt = self.myCreatedAt, docs.contains(where: { d in
                    ((d.data()["createdAt"] as? Timestamp)?.dateValue()).map { $0 > myAt } ?? false
                }) {
                    self.replacedByNewPhone = true
                }
                if let uid = self.uid { await self.readSignOutReason(uid) }
                self.revoked = true
            }
        }
    }

    /// Sign this device out because another device said so. Same teardown as tapping Sign Out.
    /// `wipeHistory`: logged out by the owner elsewhere, suspended, or the account is gone. The
    /// decrypted history and this account's key leave the phone too (bug hunt J-21). A new phone
    /// taking over and the device limit keep them, as a plain Log Out does.
    /// `forGood`: the account no longer exists (`SessionRecovery.endedForGood`): its history goes even
    /// when the reason could not be read, under the last known uid.
    func performRevokedSignOut(wipeHistory: Bool = false, forGood: Bool = false) async {
        // L-30: taken before anything is torn down; Firebase may already have signed itself out.
        let leaving = uid ?? lastUid
        stopWatching()
        if let leaving { UserDefaults.standard.removeObject(forKey: Self.registeredKey(leaving)) }
        Push.markRetire()                // F-8: kept if the removal fails, then the token is deleted
        if await Push.unregister() { Push.clearRetire() }   // needs auth, so before signOut
        Push.finishRetire()
        await SessionWipe.endCallsBeforeSignOut()   // audit M-015, 2026-10-07: same reason
        try? Auth.auth().signOut()
        SessionWipe.wipeAccountData()
        // L-30: never on "could not ask why", unless the account is gone for good.
        if wipeHistory, forGood || !reasonUnknown, let leaving { Crypto.shared.destroyIdentity(uid: leaving) }
        revoked = false
        refusedForLimit = false
        replacedByNewPhone = false
        reasonUnknown = false
        myCreatedAt = nil
        lastUid = nil
    }

    /// Normal sign-out on this phone: drop our own record so it does not linger as a ghost
    /// session in the list. Called BEFORE `Auth.signOut()`, while we still have permission.
    /// `onlyFor`: the sign-out's own uid. If another account is signed in by the time this runs (a
    /// sign-out cleanup that ran past its cap), it does nothing: never the new account's device row.
    func removeThisDevice(onlyFor expected: String? = nil) async {
        if let expected, uid != expected { return }
        stopWatching()
        lastUid = nil
        guard let uid, !Self.thisDeviceId.isEmpty else { return }
        // The marker goes with the record. Leaving it behind would make the next sign-in on this
        // phone look like a device that had been thrown off.
        UserDefaults.standard.removeObject(forKey: Self.registeredKey(uid))
        try? await devices(uid).document(Self.thisDeviceId).delete()
    }

    func stopWatching() {
        watcher?.remove()
        watcher = nil
        registered = false
        stopHeartbeat()
    }

    // MARK: - The list

    /// Live list, most recently active first.
    ///
    /// 2026-09-24 audit: A FAILED LISTENER IS NOT AN EMPTY LIST. The error was dropped and a nil
    /// snapshot became `[]`, so a refused read drew "No other devices. Only this device is signed
    /// in" — a reassurance that could be false. Now the error goes to `onError` and the list is left
    /// as it was.
    func listen(_ onChange: @escaping ([DeviceSession]) -> Void,
                onError: ((String) -> Void)? = nil) -> ListenerRegistration? {
        guard let uid else { return nil }
        return devices(uid).addSnapshotListener { snap, error in
            guard let snap else {
                onError?("Your devices could not be loaded. \(error?.localizedDescription ?? "")")
                return
            }
            let all = snap.documents.compactMap(DeviceSession.init)
            // This device pinned to the top, the rest by when they were last active.
            onChange(all.sorted {
                if $0.isThisDevice != $1.isThisDevice { return $0.isThisDevice }
                return $0.lastSeenAt > $1.lastSeenAt
            })
        }
    }

    /// One read from the server, for when the live listener has not answered (see DevicesView).
    func fetchOnce() async throws -> [DeviceSession] {
        guard let uid else { return [] }
        let snap = try await devices(uid).getDocuments(source: .server)
        return snap.documents.compactMap(DeviceSession.init).sorted {
            if $0.isThisDevice != $1.isThisDevice { return $0.isThisDevice }
            return $0.lastSeenAt > $1.lastSeenAt
        }
    }

    /// Sign another device out: its record goes, and its push tokens come off the account in
    /// the same batch, so it stops ringing and receiving even before it notices.
    func signOut(deviceId: String) async throws {
        guard let uid else { throw AuthFlowError.notSignedIn }
        guard deviceId != Self.thisDeviceId else { return }   // use Sign Out for this phone
        // The 24-hour rule, said before asking. The server refuses it anyway; this is the sentence.
        if let left = await freshSessionRemaining(), left > 0 { throw DeviceSignOutError.tooNew(left) }

        let ref = devices(uid).document(deviceId)
        let snap = try await ref.getDocument()
        let data = snap.data() ?? [:]

        let batch = db.batch()
        var tokenRemovals: [String: Any] = [:]
        if let fcm = data["fcmToken"] as? String {
            tokenRemovals["fcmTokens"] = FieldValue.arrayRemove([fcm])
        }
        if let voip = data["voipToken"] as? String {
            tokenRemovals["voipTokens"] = FieldValue.arrayRemove([voip])
        }
        if !tokenRemovals.isEmpty {
            let user = db.collection("users").document(uid)
            // Both token homes: the old user-doc fields (the signed-out device may be on a
            // pre-move build) and users/{uid}/push/tokens (a post-move build). setData(merge:)
            // on the push doc so a missing doc can't NOT_FOUND the whole batch.
            batch.updateData(tokenRemovals, forDocument: user)
            // 2026-10-06 group rings: the same VoIP token is also listed under `groupRingTokens`,
            // on the push doc only (it never lived on the user doc).
            var pushRemovals = tokenRemovals
            if let voip = data["voipToken"] as? String {
                pushRemovals["groupRingTokens"] = FieldValue.arrayRemove([voip])
                // audit M-004, 2026-10-07: and from `voipCancelTokens`, the list the server's ring
                // cancel push goes to (the app adds the same token there on registration). Left
                // behind, a signed-out phone kept getting cancel pushes for this account.
                pushRemovals["voipCancelTokens"] = FieldValue.arrayRemove([voip])
                pushRemovals["voipNamelessTokens"] = FieldValue.arrayRemove([voip])
            }
            // F-6: an Android phone lists its token again under `androidFcmTokens`, the list call
            // rings go to. Left there, a removed Android phone kept ringing. Push doc only.
            if let fcm = data["fcmToken"] as? String {
                pushRemovals["androidFcmTokens"] = FieldValue.arrayRemove([fcm])
            }
            batch.setData(pushRemovals, forDocument: user.collection("push").document("tokens"), merge: true)
        }
        batch.deleteDocument(ref)
        // 2026-09-25: and its saved-account one-tap key (DeviceSessionKeys), so that phone asks for
        // the password next time instead of signing straight back in. FIRST, and retried (audit M10
        // check): sent once after the commit, a failed call left the removed phone able to sign
        // itself back in. If it cannot be revoked nothing is removed, and the person tries again.
        var revoked = false
        for attempt in 0..<3 where !revoked {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) }
            revoked = await DeviceSessionKeys.revoke(deviceIds: [deviceId])
        }
        guard revoked else { throw DeviceSignOutError.keyNotRevoked }
        do {
            try await batch.commit()
        } catch let e as NSError where e.domain == FirestoreErrorDomain
                                    && e.code == FirestoreErrorCode.permissionDenied.rawValue {
            // The server's 24-hour rule (our clock may have said otherwise).
            throw DeviceSignOutError.tooNew(nil)
        }
        SecurityCheckup.settingChanged()
    }

    func signOutAllOthers(_ sessions: [DeviceSession]) async throws {
        if let left = await freshSessionRemaining(), left > 0 { throw DeviceSignOutError.tooNew(left) }
        for s in sessions where !s.isThisDevice {
            try await signOut(deviceId: s.id)
        }
        // Keys for phones no longer listed here too.
        await DeviceSessionKeys.revokeAllOthers()
    }

    // MARK: - Bits about this hardware

    nonisolated static var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    /// "iPhone16,1". Stored for support questions, never shown: it means nothing to a user.
    nonisolated static var hardwareIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(validatingUTF8: $0) ?? "" }
        }
    }
}

/// One signed-in device, as shown in the list.
struct DeviceSession: Identifiable, Hashable {
    let id: String
    let model: String
    let os: String
    let appVersion: String
    let createdAt: Date?
    let lastSeenAt: Date
    /// "iPhone17,1", written by every build that registers (see `registerThisDevice`).
    let hardware: String
    /// "Kampala, Uganda", written by the server from the device's network address. Empty until
    /// the device has launched a build that asks for it.
    let location: String

    var isThisDevice: Bool { id == DeviceRegistry.thisDeviceId }
    /// "iPhone 16 Pro" — owner, 2026-09-25: every row read "iPhone". Falls back to the plain model
    /// for a code this table does not know yet (a phone newer than this build), never a guess.
    var displayName: String { DeviceNames.name(for: hardware) ?? model }
    var isPad: Bool { hardware.hasPrefix("iPad") || model == "iPad" }

    init?(_ doc: QueryDocumentSnapshot) {
        let d = doc.data()
        self.id = doc.documentID
        self.hardware = d["hardware"] as? String ?? ""
        self.model = d["model"] as? String ?? "Phone"
        self.os = d["os"] as? String ?? ""
        self.appVersion = d["appVersion"] as? String ?? ""
        self.location = d["location"] as? String ?? ""
        self.createdAt = (d["createdAt"] as? Timestamp)?.dateValue()
        // A record whose server timestamp has not landed yet reads as now, which is true
        // enough: it is being written by a device that is active this second.
        self.lastSeenAt = (d["lastSeenAt"] as? Timestamp)?.dateValue() ?? Date()
    }
}

/// Apple's hardware codes to the names people know. Only codes that are certain are listed; an
/// unknown one returns nil and the row shows the plain "iPhone" / "iPad" it always did.
enum DeviceNames {
    static func name(for hardware: String) -> String? {
        if hardware == "x86_64" || hardware == "arm64" { return "Simulator" }
        if let n = iPhones[hardware] { return n }
        if hardware.hasPrefix("iPad") { return "iPad" }
        return nil
    }

    private static let iPhones: [String: String] = [
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8",
        "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,6": "iPhone SE",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
    ]
}

/// Why signing another device out was refused.
enum DeviceSignOutError: LocalizedError {
    /// This sign-in is under 24 hours old (`DeviceRegistry.freshSessionWindow`). The time left
    /// when known; nil when only the server said so.
    case tooNew(TimeInterval?)
    /// The other phone's one-tap key could not be ended (offline, say), so nothing was removed.
    case keyNotRevoked

    var errorDescription: String? {
        switch self {
        case .keyNotRevoked:
            return "That device could not be logged out right now. Check your connection and try again."
        case .tooNew(let left):
            let base = "For your security, a device logged in less than 24 hours ago can't log out other devices. Use a device you have been logged in on longer"
            guard let left, left > 0 else { return base + ", or try again later." }
            let hours = Int((left / 3600).rounded(.up))
            return base + ", or try again in \(hours == 1 ? "1 hour" : "\(hours) hours")."
        }
    }
}
