import Foundation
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

    /// Does the eye button belong in Settings for this account right now.
    var shows: Bool {
        let plus = PlusStore.shared
        return plus.visible && plus.state("profileVisitors") != .off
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
            if self.newCount != n { self.newCount = n }
        }
    }

    /// The list was opened: the server has marked everything seen.
    func markSeen() {
        if newCount != 0 { newCount = 0 }
    }
}
