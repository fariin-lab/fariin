import Foundation

/// Copy protection for a channel's rows (newsfeed SPEC 6.6, 6.9, 8.5, 8.7 [M34][M35]): no forward,
/// share or copy link (`noForwarding`), no media save and no disk cache (`noSaving`), capture
/// protected rows (`noScreenshots`). One switch on the channel ("Protect Content") sets all three.
struct NewsRestrictions: Hashable {
    var noForwarding: Bool
    var noSaving: Bool
    var noScreenshots: Bool

    static let unrestricted = NewsRestrictions(noForwarding: false, noSaving: false, noScreenshots: false)

    /// Share, Copy Link and forward are offered.
    var canShare: Bool { !noForwarding }
    /// Copying the post's text or link is offered (the chat's rule: Protect Content stops copying).
    var canCopy: Bool { !noForwarding }
    /// Save to Photos / share of a photo or video, and the media disk cache.
    var canSaveMedia: Bool { !noSaving }
    /// Rows are wrapped in the app's `CaptureProtected` view.
    var captureProtected: Bool { noScreenshots }
    var isRestricted: Bool { noForwarding || noSaving || noScreenshots }

    /// From a channel document (or its `channelPublic` header): the per-person switches
    /// (`restrictedBy`, any one on) or the older shared fields, read the way `Conversation` reads
    /// them so the chat and the feed always agree.
    static func parse(doc data: [String: Any]) -> NewsRestrictions {
        let anyone = ((data["restrictedBy"] as? [String: Any]) ?? [:]).values.contains { NewsPostFilter.flag($0) }
        return NewsRestrictions(noForwarding: anyone || NewsPostFilter.flag(data["noForwarding"]),
                                noSaving: anyone || NewsPostFilter.flag(data["noSaving"]),
                                noScreenshots: anyone || NewsPostFilter.flag(data["noScreenshots"]))
    }

    /// The channel's protection right now. The chat list's copy first (the value every chat screen
    /// uses); a channel that is not in it (a follow past the list, later a News-only follow) falls
    /// back to its live follow document, then to the head ADDED read for it [M35]. Unknown = open.
    @MainActor static func lookup(cid: String) -> NewsRestrictions {
        if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }) {
            return NewsRestrictions(noForwarding: c.isOn(.noForwarding), noSaving: c.isOn(.noSaving),
                                    noScreenshots: c.isOn(.noScreenshots))
        }
        if let raw = ChannelFollows.shared.newsRawDoc(cid) { return parse(doc: raw) }
        return NewsAddedStore.shared.knownRestrictions(cid: cid) ?? .unrestricted
    }
}
