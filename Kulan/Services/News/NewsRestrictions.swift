import Foundation

/// Copy protection for a channel's rows (newsfeed SPEC 8.5, 8.7): no forward/share, no media save,
/// capture protected. Read from `ChatRestrictions` (with the ChannelFollows / conv doc fallback for
/// channels not in the chat list, lane L1).
struct NewsRestrictions: Hashable {
    var noForwarding: Bool
    var noSaving: Bool
    var noScreenshots: Bool

    static let unrestricted = NewsRestrictions(noForwarding: false, noSaving: false, noScreenshots: false)

    /// STEP 0.5 STUB: today's chat-list value only; L1 adds the fallback.
    @MainActor static func lookup(cid: String) -> NewsRestrictions {
        NewsRestrictions(noForwarding: ChatRestrictions.isOn(.noForwarding, cid: cid),
                         noSaving: ChatRestrictions.isOn(.noSaving, cid: cid),
                         noScreenshots: ChatRestrictions.isOn(.noScreenshots, cid: cid))
    }
}
