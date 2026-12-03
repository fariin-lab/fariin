import Foundation
import FirebaseAuth

/// THE NEWS FEED GATE (owner 2026-12-02, newsfeed SPEC 2). News lives inside the Stories page and is
/// on only for the accounts in `config/features.newsFeedUsers` (uids, launch value: the owner's).
/// `config/features.newsFeedOff: true` turns it off for everyone. Missing list = nobody. Every News
/// entry point asks `isOn`; everyone else sees today's Stories page unchanged. Since 2026-12-03 the
/// panel's rollout (`config/features.rollout.news`) can open it wider; see `rolledOut`.
enum NewsFeature {
    /// Pure, unit-tested.
    static func isOn(uid: String?, users: Set<String>, off: Bool) -> Bool {
        guard !off, let uid else { return false }
        return users.contains(uid)
    }

    /// The whole gate for this uid: the panel's rollout rule (owner 2026-12-03, `rollout.news`, see
    /// FeatureRollout) OR the older tester list above (`newsFeedOff` still closes only that list).
    /// Reads LiveFeatures, not the main actor, so ChannelFollows can ask it from any thread.
    static func rolledOut(uid: String?) -> Bool {
        FeatureRollout.isOn(.news, uid: uid)
            || isOn(uid: uid, users: LiveFeatures.shared.newsFeedUsers, off: LiveFeatures.shared.newsFeedOff)
    }

    /// Live: a SwiftUI view reading it redraws when LiveFeatures changes. UID based, never handle based.
    @MainActor static var isOn: Bool {
        rolledOut(uid: Auth.auth().currentUser?.uid)
    }
}
