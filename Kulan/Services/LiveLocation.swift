import Foundation
import CoreLocation
import FirebaseAuth
import FirebaseFirestore

/// Live location (owner 2026-11-13; one contract with Android, plan 2026-11-13-live-location-plan.md).
///
/// Where a sharer is NOW lives in `conversations/{cid}/live/{uid}`, one doc per sharer per chat:
/// `{msgId, until, ended, updatedAt, pos}`, overwritten on each update, no history. In a 1:1 `pos`
/// is the JSON `{lat, lon, acc}` sealed with the chat's message crypto (the server cannot read it);
/// in a group it is a plain map. The rules allow only the sharer to write, at most 8 h, and after
/// `until` only `ended: true` with no `pos`; the server's liveSweep ends anything a phone left behind.
struct LiveSpot: Identifiable, Equatable {
    let uid: String
    let lat: Double
    let lon: Double
    let updatedAt: Date
    let until: Date
    var id: String { uid }
}

/// What a chat's card needs from a live doc. One rule with Android (2026-11-13): a card runs while its
/// own end is ahead AND (no doc; or the doc is not ended and is this share, ends within 2 s of the
/// card; or the doc belongs to an older share).
struct LiveDocState: Equatable {
    let until: Date
    let ended: Bool
    /// The doc's updatedAt: for an ended share, when it was stopped.
    var at: Date? = nil

    static func running(card until: Date, doc: LiveDocState?, now: Date = Date()) -> Bool {
        guard until > now else { return false }
        guard let doc else { return true }
        if doc.ended { return false }
        if abs(doc.until.timeIntervalSince(until)) < 2 { return true }
        return doc.until < until
    }
}

extension LiveDocState {
    /// "52 min left", "1 h 20 min left", "under a minute left".
    static func left(until: Date, now: Date) -> String {
        let m = Int(until.timeIntervalSince(now) / 60)
        if m < 1 { return "under a minute left" }
        if m < 60 { return "\(m) min left" }
        let h = m / 60, r = m % 60
        return r == 0 ? "\(h) h left" : "\(h) h \(r) min left"
    }
}

enum LiveDocs {
    static func ref(cid: String, uid: String) -> DocumentReference {
        // Through the one door, read at the moment of use (2026-11-26 audit A37): the default
        // client this used to name is the stuck one after `FirestoreHub.swap`, so every position,
        // heartbeat and "ended" write stayed on the phone and the share froze on the other side.
        FirestoreHub.db.collection("conversations").document(cid).collection("live").document(uid)
    }

    /// One live doc read into a spot, or nil when it is over or cannot be opened.
    static func spot(_ d: DocumentSnapshot, cid: String) -> LiveSpot? {
        guard let data = d.data(), (data["ended"] as? Bool) != true,
              let until = (data["until"] as? Timestamp)?.dateValue(), until > Date() else { return nil }
        var lat: Double?, lon: Double?
        if let m = data["pos"] as? [String: Any] {
            lat = (m["lat"] as? NSNumber)?.doubleValue
            lon = (m["lon"] as? NSNumber)?.doubleValue
        } else if let sealed = data["pos"] as? String {
            // A group that is still end-to-end encrypted seals it for its members (F-47).
            let plain = cid.contains("_") ? Crypto.shared.decrypt(sealed, cid: cid)
                : Crypto.shared.decryptGroup(sealed, authorId: d.documentID, cid: cid)
            if let obj = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any] {
                lat = (obj["lat"] as? NSNumber)?.doubleValue
                lon = (obj["lon"] as? NSNumber)?.doubleValue
            }
        }
        // Written by the sharer's phone (H-5): only a real spot on Earth reaches the map.
        guard let lat, let lon, lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        let at = (data["updatedAt"] as? Timestamp)?.dateValue() ?? Date()
        return LiveSpot(uid: d.documentID, lat: lat, lon: lon, updatedAt: at, until: until)
    }
}

/// This phone's live shares: one CLLocationManager for all of them, background updates while any is
/// running (When-In-Use only: iOS shows the blue location pill), and each share stops at its end.
@MainActor
final class LiveLocationSharer: NSObject, CLLocationManagerDelegate {
    static let shared = LiveLocationSharer()

    struct Share { let cid: String; let msgId: String; let until: Date }
    private(set) var shares: [String: Share] = [:]   // by cid
    private let manager = CLLocationManager()
    private var last: CLLocation?
    private var lastSent: [String: Date] = [:]
    private var stopTimer: Timer?
    private var beat: Timer?
    /// Shares stopped lately, by cid (2026-11-26 audit A37): their "ended" write may still be queued
    /// on a client that `FirestoreHub.swap` then abandons, so a swap writes it again on the fresh one.
    private var recentStops: [String: (uid: String, msgId: String, until: Date, at: Date)] = [:]
    /// When the rules first refused this share's position writes in the current streak, by cid
    /// (2026-11-26 audit A52). Cleared by any write that lands.
    private var refusedSince: [String: Date] = [:]
    private var swapObserver: NSObjectProtocol?

    private override init() {
        super.init()
        // 2026-11-26 audit A37: after a client swap the live doc is written again on the fresh
        // client, because whatever the stuck one still held queued never leaves the phone.
        swapObserver = NotificationCenter.default.addObserver(
            forName: FirestoreHub.swapped, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.rewriteAfterSwap() }
        }
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters   // balanced, not GPS-max
        manager.distanceFilter = 20
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .other
    }

    func isSharing(cid: String) -> Bool {
        guard let s = shares[cid] else { return false }
        return s.until > Date()
    }

    /// Starts sharing in `cid` until `until`. The card message is sent by the caller (ThreadView).
    func start(cid: String, msgId: String, until: Date, first: CLLocation?) {
        shares[cid] = Share(cid: cid, msgId: msgId, until: until)
        recentStops[cid] = nil
        refusedSince[cid] = nil
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        // No background updates (owner 2026-12-15, App Review 2.5.4): `location` is gone from
        // UIBackgroundModes, and setting allowsBackgroundLocationUpdates = true without it crashes.
        manager.startUpdatingLocation()
        if let first { last = first }
        if let loc = first ?? last { Task { await write(cid: cid, loc: loc, force: true) } }
        scheduleStop()
        if beat == nil {
            beat = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.heartbeat() }
            }
        }
    }

    /// Stop (in one chat, or everywhere with nil): the doc says ended and loses its position.
    func stop(cid: String?) {
        let gone = cid.map { [$0] } ?? Array(shares.keys)
        // Signed out already (remote sign-out, suspension, deletion): nothing can be written, but
        // the GPS and the timers still stop (bug hunt J-37).
        let uid = Auth.auth().currentUser?.uid
        for c in gone {
            let msgId = shares[c]?.msgId ?? ""
            let end = shares[c]?.until ?? Date()   // the share's own end, as Android writes it
            shares[c] = nil
            lastSent[c] = nil
            refusedSince[c] = nil
            guard let uid else { continue }
            recentStops[c] = (uid, msgId, end, Date())
            LiveDocs.ref(cid: c, uid: uid).setData([
                "msgId": msgId, "until": Timestamp(date: end), "ended": true,
                "updatedAt": FieldValue.serverTimestamp(),
            ])
        }
        if shares.isEmpty { quiet() }
    }

    /// Leaving a group (bug hunt H-83): my share there ends first. Once I am off the member list
    /// the rules refuse the "ended" write, so my last spot stayed on the others' map for hours and
    /// the GPS kept running. `stop` queues the write before the leave's transaction is even read,
    /// so it reaches the server first.
    func endBeforeLeaving(cid: String) {
        guard shares[cid] != nil else { return }
        stop(cid: cid)
    }

    /// After `FirestoreHub.swap` (2026-11-26 audit A37): a running share sends its spot at once on
    /// the fresh client, and a share stopped in the last 15 minutes writes its "ended" again (the
    /// same doc, so a second copy that does land changes nothing).
    private func rewriteAfterSwap() async {
        recentStops = recentStops.filter { Date().timeIntervalSince($0.value.at) < 15 * 60 }
        guard let uid = Auth.auth().currentUser?.uid else { return }
        // The fresh client's sign-in first, or the rules see nobody and refuse these writes.
        _ = await FirestoreHub.waitForMirroredAuth(uid)
        guard Auth.auth().currentUser?.uid == uid else { return }
        for (c, e) in recentStops where shares[c] == nil && e.uid == uid {
            LiveDocs.ref(cid: c, uid: uid).setData([
                "msgId": e.msgId, "until": Timestamp(date: e.until), "ended": true,
                "updatedAt": FieldValue.serverTimestamp(),
            ], completion: nil)   // fire-and-forget; the explicit completion keeps the non-async overload
        }
        heartbeat()
    }

    /// The rules refused this share's writes (2026-11-26 audit A52): removed from the group, or the
    /// chat is gone. The share ends HERE only, GPS and timers included; no "ended" write, because
    /// the rules refuse that too and the server's member trigger and liveSweep clean the doc. The
    /// note stays neutral.
    private func endRefused(cid: String) {
        guard shares[cid] != nil else { return }
        shares[cid] = nil
        lastSent[cid] = nil
        refusedSince[cid] = nil
        if shares.isEmpty { quiet() } else { scheduleStop() }
        ToastNotice.show("Live location stopped")
    }

    private func quiet() {
        manager.stopUpdatingLocation()
        stopTimer?.invalidate(); stopTimer = nil
        beat?.invalidate(); beat = nil
    }

    private func scheduleStop() {
        stopTimer?.invalidate()
        guard let next = shares.values.map(\.until).min() else { return }
        stopTimer = Timer.scheduledTimer(withTimeInterval: max(1, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.endExpired() }
        }
    }

    private func endExpired() {
        let over = shares.values.filter { $0.until <= Date() }.map(\.cid)
        for c in over { stop(cid: c) }
        scheduleStop()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            self.last = loc
            for c in self.shares.keys { await self.write(cid: c, loc: loc, force: false) }
            self.endExpired()
        }
    }

    /// One update: at most every 15 s while moving, at least every 2 min while still.
    private func write(cid: String, loc: CLLocation, force: Bool) async {
        guard let s = shares[cid], s.until > Date(), let uid = Auth.auth().currentUser?.uid else { return }
        if !force, let t = lastSent[cid], Date().timeIntervalSince(t) < 15 { return }
        lastSent[cid] = Date()
        let posMap: [String: Any] = ["lat": loc.coordinate.latitude, "lon": loc.coordinate.longitude,
                                     "acc": loc.horizontalAccuracy]
        let pos: Any
        if cid.contains("_") {
            guard let json = try? JSONSerialization.data(withJSONObject: posMap),
                  let sealed = try? await Crypto.shared.encryptForConversation(cid, String(decoding: json, as: UTF8.self))
            else { return }
            pos = sealed
        } else if !ConfigClient.bool(ConfigClient.K.sealLiveLocation) {
            // F-47 is behind the remote flag `sealLiveLocation` until Android reads `encg1` spots:
            // until then every group gets the plain map, as before.
            pos = posMap
        } else {
            // F-47: a group still end-to-end encrypted gets its spot sealed for its members, like
            // its messages. The member read comes first: it is what fills the plain-group set.
            // No members, no seal, a plain group, or a seal over the rules' 2,048 characters (a
            // big group): the plain map as before, so the update is never skipped.
            let members = await ChatService.freshGroupMembers(cid, nil)
            let isPlain = await ChatService.groupIsPlain(cid)
            let keepPlain = !GroupCrypto.sealNewMessages && isPlain
            var sealedPos: String?
            if let members, !keepPlain,
               let json = try? JSONSerialization.data(withJSONObject: posMap),
               let sealed = try? await Crypto.shared.sealForGroup(String(decoding: json, as: UTF8.self),
                                                                  members: members, cid: cid),
               sealed.hasPrefix("encg1:"), sealed.utf8.count <= 2048 {
                sealedPos = sealed
            }
            if let sealedPos { pos = sealedPos } else { pos = posMap }
        }
        // ⛔ NOT `try?` (2026-11-26 audit A52): a member removed from a group had every update
        // refused and swallowed, so the GPS, the blue pill and the "sharing" card ran for up to 8 h
        // while nothing went out. Refusals (permission denied 7, chat not found 5) with nothing
        // landing for 10 s end the share on this phone; not the first one, so a refusal while a
        // swapped client's sign-in is still settling does not end a good share. Any other error
        // (offline) is left to the next update.
        do {
            try await LiveDocs.ref(cid: cid, uid: uid).setData([
                "msgId": s.msgId, "until": Timestamp(date: s.until), "ended": false,
                "updatedAt": FieldValue.serverTimestamp(), "pos": pos,
            ])
            refusedSince[cid] = nil
        } catch {
            let ns = error as NSError
            guard ns.domain == FirestoreErrorDomain, ns.code == 7 || ns.code == 5,
                  shares[cid]?.msgId == s.msgId else { return }
            guard let since = refusedSince[cid] else { refusedSince[cid] = Date(); return }
            if Date().timeIntervalSince(since) >= 10 { endRefused(cid: cid) }
        }
    }

    /// A still phone sends nothing new by itself; this keeps "Updated" fresh (every 2 min).
    func heartbeat() {
        guard let loc = last else { return }
        for c in shares.keys { Task { await write(cid: c, loc: loc, force: true) } }
    }
}
