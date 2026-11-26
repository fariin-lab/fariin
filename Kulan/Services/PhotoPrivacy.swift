import Foundation
import FirebaseAuth
import FirebaseFirestore

/// The owner's side of profile photo privacy — owner, 2026-09-25.
///
///  · The AUDIENCE (Everyone / My Chats / No One) lives in `users/{uid}.privacy.photo`, as before.
///  · HIDE FROM is new: people who never see the photo whatever the audience says, one document each
///    in `users/{uid}/photoHiddenFrom/{viewer}` (owner-only; see firestore.rules).
///
/// Both are ENFORCED by `storage.rules` (`canSeePhoto`), not by the screens. This type only edits the
/// list and, after any change, asks `ProfileStore.republishPhoto()` to give the photo a new name so
/// every viewer's cached copy is bypassed and the rules are asked again.
@MainActor @Observable
final class PhotoPrivacy {
    static let shared = PhotoPrivacy()

    /// Hidden account ids, newest first. Empty until `load()` has run.
    private(set) var hidden: [String] = []
    private(set) var loaded = false
    private var loadedFor: String?

    /// ⛔ THE LAST KNOWN LIST, KEPT — owner, 2026-09-25: Hide From opened on "Add People" and flipped
    /// to the people a second later, because nothing was known until the server answered. The list is
    /// kept per account, so the page draws the right face on its first frame and `load()` refreshes
    /// it behind. Account ids only.
    private static func cacheKey(_ uid: String) -> String { "photoHiddenFrom.\(uid)" }

    private init() { seedFromCache() }

    /// Takes the stored list for whoever is signed in now, if there is one.
    func seedFromCache() {
        guard let uid = Auth.auth().currentUser?.uid, loadedFor != uid,
              let cached = UserDefaults.standard.stringArray(forKey: Self.cacheKey(uid)) else { return }
        hidden = cached
        loaded = true
        loadedFor = uid
    }

    private func storeCache() {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        UserDefaults.standard.set(hidden, forKey: Self.cacheKey(uid))
    }

    private func col(_ uid: String) -> CollectionReference {
        FirestoreHub.db.collection("users").document(uid).collection("photoHiddenFrom")
    }

    func load() async {
        guard let uid = Auth.auth().currentUser?.uid else { hidden = []; loaded = false; return }
        guard let snap = try? await col(uid).order(by: "at", descending: true).getDocuments() else { return }
        hidden = snap.documents.map(\.documentID)
        loaded = true
        loadedFor = uid
        storeCache()
    }

    func add(_ uids: [String]) async throws {
        guard let me = Auth.auth().currentUser?.uid else { return }
        let fresh = uids.filter { $0 != me && !hidden.contains($0) }
        guard !fresh.isEmpty else { return }
        let batch = FirestoreHub.db.batch()
        for u in fresh { batch.setData(["at": FieldValue.serverTimestamp()], forDocument: col(me).document(u)) }
        try await batch.commit()
        hidden.insert(contentsOf: fresh, at: 0)
        storeCache()
        await ProfileStore.shared.republishPhoto()
    }

    func remove(_ uid: String) async throws {
        guard let me = Auth.auth().currentUser?.uid else { return }
        try await col(me).document(uid).delete()
        hidden.removeAll { $0 == uid }
        storeCache()
        await ProfileStore.shared.republishPhoto()
    }

    /// The blurry cover (`photoThumb`) sits in the user record, which any signed-in account can read,
    /// so it may only be published when the photo itself is visible to everybody: audience Everyone
    /// and nobody on the Hide From list.
    func publishesCover() async -> Bool {
        guard PrivacyPrefs.mine("photo") == .everyone else { return false }
        // F-25: nor while I block anybody: a blocked account can read the user record too.
        guard BlockList.shared.isLoaded, BlockList.shared.entries.isEmpty else { return false }
        // ⛔ ASKS THE SERVER ITSELF, EVERY TIME (2026-11-26 audit A39). `loaded` is also set by the
        // display seed (`seedFromCache`), so a list another device had filled since read as empty
        // here and the cover went public to the very people hidden. A failed read, or one answered
        // from the cache, publishes nothing: fail closed. The seed stays for drawing the page only.
        guard let uid = Auth.auth().currentUser?.uid,
              let snap = try? await col(uid).limit(to: 1).getDocuments(source: .server),
              !snap.metadata.isFromCache else { return false }
        return snap.documents.isEmpty
    }

    /// Sign-out: the next account starts with nothing.
    func reset() { hidden = []; loaded = false; loadedFor = nil }
}
