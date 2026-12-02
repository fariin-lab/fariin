import Foundation
import FirebaseAuth

/// THE NEWS FEED GATE (owner 2026-12-02, newsfeed SPEC 2). News lives inside the Stories page and is
/// on only for the accounts in `config/features.newsFeedUsers` (uids, launch value: the owner's).
/// `config/features.newsFeedOff: true` turns it off for everyone. Missing list = nobody. Every News
/// entry point asks `isOn`; everyone else sees today's Stories page unchanged.
enum NewsFeature {
    /// Pure, unit-tested.
    static func isOn(uid: String?, users: Set<String>, off: Bool) -> Bool {
        guard !off, let uid else { return false }
        return users.contains(uid)
    }

    /// Live: a SwiftUI view reading it redraws when LiveFeatures changes. UID based, never handle based.
    @MainActor static var isOn: Bool {
        isOn(uid: Auth.auth().currentUser?.uid, users: LiveFeatures.shared.newsFeedUsers,
             off: LiveFeatures.shared.newsFeedOff)
    }
}
