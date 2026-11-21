import Foundation
import SwiftUI
import FirebaseFunctions

/// FARIIN PLUS: PROFILE VISITORS (feature `profileVisitors`, owner 2026-11-19).
///
/// Two halves:
///  · `record(uid)`: opening a person's profile tells the server (`plusVisit`). Every account does
///    this, and it must change nothing anyone can see: no answer is read, every failure is silent.
///    The server keeps the visit ONLY when the person looked at may see Plus, so nothing is stored
///    about visits to regular accounts. The app cannot know who that is (the list is server-only, and
///    telling the app would tell everyone who is in it), so the call goes out for every profile, at
///    most once an hour per person per run of the app (the server has the same hour limit).
///  · `newCount`: the blue number on the Settings eye button, from `plusVisitorsList({countOnly})`.
///    Asked only while Plus is visible to this account and the feature is not off.
@MainActor @Observable
final class PlusVisitors {
    static let shared = PlusVisitors()

    /// New visitors since the list was last opened. 0 hides the number.
    private(set) var newCount = 0

    @ObservationIgnored private var countFor: String?
    @ObservationIgnored private var countAskedAt = Date.distantPast
    /// "<me>|<them>" -> when this run of the app last told the server.
    private static var told: [String: Date] = [:]

    private init() {}

    /// Opening `uid`'s profile. Not for yourself, never anything on screen.
    static func record(_ uid: String) {
        let me = AuthService.shared.uid ?? ""
        guard !uid.isEmpty, !me.isEmpty, uid != me, !uid.contains("/"), !uid.contains("_") else { return }
        let key = me + "|" + uid
        if let at = told[key], Date().timeIntervalSince(at) < 3600 { return }
        told[key] = Date()
        Task {
            _ = try? await Functions.functions(region: "me-central1")
                .httpsCallable("plusVisit").call(["uid": uid])
        }
    }

    /// Does the eye button belong in Settings for this account right now. ⛔ ONLY WITH PLUS ON
    /// (owner 2026-11-20, the one exception to "locked stays visible"): a locked account finds
    /// Profile Visitors in the Plus page's list, never as a Settings button.
    var shows: Bool {
        let plus = PlusStore.shared
        return plus.visible && plus.state("profileVisitors") == .on
    }

    /// Asks for the number again, at most once a minute unless `force`.
    func refreshCount(force: Bool = false) {
        guard shows, let me = AuthService.shared.uid, !me.isEmpty else {
            countFor = nil
            if newCount != 0 { newCount = 0 }
            return
        }
        if countFor != me {
            countFor = me
            countAskedAt = .distantPast
            if newCount != 0 { newCount = 0 }
        }
        guard force || Date().timeIntervalSince(countAskedAt) > 60 else { return }
        countAskedAt = Date()
        Task { @MainActor [weak self] in
            let r = try? await Functions.functions(region: "me-central1")
                .httpsCallable("plusVisitorsList").call(["countOnly": true])
            guard let self, self.countFor == me, AuthService.shared.uid == me,
                  let d = r?.data as? [String: Any] else { return }
            let n = (d["newCount"] as? NSNumber)?.intValue ?? 0
            // Arrives a moment after Settings shows: the blue number grows in instead of popping.
            if self.newCount != n { withAnimation(.smooth(duration: 0.25)) { self.newCount = n } }
        }
    }

    /// The list was opened: the server has marked everything seen.
    func markSeen() {
        if newCount != 0 { newCount = 0 }
    }

    // MARK: - The faces on the Settings button (owner 2026-11-20)

    /// One of the latest visitors, as the Settings button draws it.
    struct Face: Identifiable, Equatable {
        let id: String          // their uid
        let name: String
        let photoUrl: String?
    }

    /// Up to 3 latest visitors, newest first. Empty = the button shows the eye icon.
    private(set) var faces: [Face] = []

    @ObservationIgnored private var facesFor: String?
    @ObservationIgnored private var facesAskedAt = Date.distantPast

    /// Asks with `peek: true` (server 2026-11-20, plus-srv-1120 1ca8bef4): the newest 3 visitors and
    /// nothing marked seen, so the blue number stays until the list itself is opened. Rows only come
    /// back with Plus ('on'); 'locked' / 'off' leave the eye icon.

    /// The latest faces, at most once every 5 minutes unless `force`. Settings calls this when it
    /// shows; the visitors page hands over its own first page through `noteLatest`.
    func refreshFaces(force: Bool = false) {
        guard shows, let me = AuthService.shared.uid, !me.isEmpty else {
            facesFor = nil
            if !faces.isEmpty { faces = [] }
            return
        }
        if facesFor != me {
            facesFor = me
            facesAskedAt = .distantPast
            if !faces.isEmpty { faces = [] }
        }
        guard force || Date().timeIntervalSince(facesAskedAt) > 300 else { return }
        facesAskedAt = Date()
        Task { @MainActor [weak self] in
            let r = try? await Functions.functions(region: "me-central1")
                .httpsCallable("plusVisitorsList").call(["peek": true])
            guard let self, self.facesFor == me, AuthService.shared.uid == me,
                  let d = r?.data as? [String: Any] else { return }
            var uids: [String] = []
            if (d["state"] as? String) == "on" {
                for case let x as [String: Any] in (d["rows"] as? [Any] ?? []) {
                    guard let u = x["uid"] as? String, !u.isEmpty, !uids.contains(u) else { continue }
                    uids.append(u)
                    if uids.count == 3 { break }
                }
            }
            await self.setFaces(uids, me: me)
        }
    }

    /// The visitors page loaded its first page (newest first; empty when locked or off).
    func noteLatest(_ uids: [String]) {
        guard let me = AuthService.shared.uid, !me.isEmpty else { return }
        facesFor = me
        facesAskedAt = Date()
        var list: [String] = []
        for u in uids where !u.isEmpty && !list.contains(u) {
            list.append(u)
            if list.count == 3 { break }
        }
        Task { @MainActor [weak self] in await self?.setFaces(list, me: me) }
    }

    /// Names and photos from memory first, then one read per missing person, all at once. A person
    /// whose read fails still gets a face (the avatar's own placeholder).
    private func setFaces(_ uids: [String], me: String) async {
        var found: [String: UserProfile] = [:]
        var want: [String] = []
        for u in uids {
            if let p = ProfileStore.shared.known(u) { found[u] = p } else { want.append(u) }
        }
        if !want.isEmpty {
            await withTaskGroup(of: (String, UserProfile?).self) { g in
                for u in want { g.addTask { (u, await ProfileStore.shared.fetch(u)) } }
                for await (u, p) in g { if let p { found[u] = p } }
            }
        }
        guard facesFor == me, AuthService.shared.uid == me else { return }
        let out = uids.map { u -> Face in
            let p = found[u]
            let n = p.map { $0.name.isEmpty ? ($0.handle.isEmpty ? "" : "@" + $0.handle) : $0.name } ?? ""
            return Face(id: u, name: n, photoUrl: p?.photoUrl)
        }
        // Network-late: the eye cross-fades to the faces and the glass capsule widens smoothly.
        // With Reduce Motion the faces just land, no widening glide.
        if faces != out {
            withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .smooth(duration: 0.25)) { faces = out }
        }
    }
}
