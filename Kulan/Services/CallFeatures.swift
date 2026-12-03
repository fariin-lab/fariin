import Foundation

/// Call features that are built but not ready to show — owner, 2026-10-08: "hide and feature-flag
/// the Create Call Link and Group Call features for now. We will complete them in the future."
/// Only person-to-person calls and screen sharing stay visible. Nothing is deleted: flip a switch
/// to `true` and every entry point it guards comes back.
///
/// Receiving stays on where switching it off would break a call another phone already started:
/// a 1:1 moved onto a multi-person call from the other side still shows its call screen.
enum CallFeatures {
    /// Group calls: the call buttons on a group, its "Join call" bar, "Add people" in a call, and
    /// the full-screen invitation when someone adds me.
    /// ON for testing (owner 2026-10-19: "just turn it on, we can test it"). The admin panel can
    /// still switch it OFF live (RemoteFeatures.offOnly), no app release needed.
    static var groupCalls: Bool { RemoteFeatures.offOnly("groupCalls", default: true) }
    /// Call links: the "Create a Call Link" row and saved links on the Calls tab, and opening a
    /// link's pre-join screen from a chat, a web link or the list. ON (owner 2026-10-20: "turn on
    /// Create link"); the admin panel can still switch it OFF live.
    static var callLinks: Bool { RemoteFeatures.offOnly("callLinks", default: true) }
}

/// App features that are built but hidden — owner, 2026-10-10: "completely disable and hide the
/// Glow feature ... also completely hide the Insights feature. Do not delete any code or data; keep
/// them in the codebase for future use." Every entry point checks its switch; nothing is deleted
/// and no data is touched. Flip a switch to `true` and that feature comes back as it was.
enum AppFeatures {
    /// Glow: the Glowing grid and "Glowing" search results on the Stories tab, the Glow button and
    /// "Glow Story" menu item on a profile, the Glowers · Glowing card on My Profile, the Glowers
    /// tab and glow rows on the Notifications page, and Glow in the feature tour.
    /// Finished: the admin panel may switch it on or off (RemoteFeatures, applies on next open).
    static var glow: Bool { RemoteFeatures.value("glow", default: false) }
    /// Insights: the Insights card on My Profile, the only way into the Insights page.
    static var insights: Bool { RemoteFeatures.value("insights", default: false) }
    /// Stories tab layout (owner 2026-10-11): true = one person per row (`StoryListRow`), false =
    /// the original two-column card grid, kept whole.
    static var storyList: Bool { RemoteFeatures.value("storyList", default: true) }
    /// The sticker panel's Edit button (owner 2026-10-18: switch it off from the panel).
    static var stickerEdit: Bool { RemoteFeatures.value("stickerEdit", default: true) }
    /// Sticker sets (owner 2026-12-01: "when long press sticker show new feature add to set; when
    /// create, that sticker set becomes a tab"): Add to Set, the set tabs and Manage Sets. Off until
    /// both apps ship (vsticker SETS-SPEC S6); off keeps the sets on the phone untouched.
    static var stickerSets: Bool { RemoteFeatures.value("stickerSets", default: false) }
    /// The sticker panel's GIFs | Stickers switch and its GIF grid (owner 2026-10-19: "remove the GIF
    /// and Sticker tabs, keep only one sticker panel"; GIFs stay in the attach sheet, a GIF feature of
    /// his own comes later). Off = the panel is stickers only. The GIF grid code is kept.
    /// Back on 2026-10-31 (owner): GIFs browse in the panel; Search opens the GIF sheet.
    static let stickerPanelGifs = true
    /// Drag to grow / shrink the sticker panel (owner 2026-10-19, third report of "the same thing
    /// overlapping" the panel). Growing lifts the panel's card out of the keyboard into a window, and
    /// the keyboard's own backdrop stays drawn over it, so a lift left the panel looking doubled. Off
    /// until the panel is our own view in the chat (no keyboard window above it); code kept.
    static let stickerPanelGrow = false
    /// Slow mode for groups (owner 2026-10-21: "hide completely now", he will use it later). Off =
    /// no Slow mode section on the Permissions page and no hold on sending. Code kept.
    /// On again (audit 2026-10-26 item 12): the composer holds a member back with the Slow mode
    /// alert and the server's per-message trigger counts too. Owner and admins are never slowed.
    static let slowMode = true
    /// The My Profile card under the header in Settings (owner 2026-10-11: hidden). The page it
    /// opens is kept; this is only its door in Settings.
    static var myProfileCard: Bool { RemoteFeatures.value("myProfileCard", default: false) }
    /// The poll bubble's look (owner 2026-10-21, chosen from two mockups). false = "Thick bars"
    /// (each option a row with a thick bar under it, the default); true = "Filled rows" (each option
    /// a rounded row that fills from the left). Read once per layout pass, so one launch is one look.
    static var pollRows: Bool { RemoteFeatures.value("pollRows", default: false) }
    /// The poll card look (owner 2026-11-14, approved canvas): full 46pt capsules that fill from the
    /// left, voter faces and the percent on the right, a public/anonymous + time-left footer. On by
    /// default; the server can only switch it off, which brings back the `pollRows` choice above.
    static var pollCard: Bool { RemoteFeatures.offOnly("pollCard", default: true) }
    /// Channel ARTICLES, the writer's doors (owner 2026-12-01; SPEC.md 0.1-12): the attach sheet's
    /// Article tile, "Drafts" in channel info, "Edit article". Reading published articles is NEVER
    /// switched off, so a kill switch never strands what is already out.
    /// `config/features.articles` ships false on the server, so until the owner turns it on only the
    /// channels in `config/features.articlesChannels` get the doors (`ArticleFeature.canWrite`).
    /// Read live (LiveFeatures): a door closes or opens without a relaunch.
    /// A MISSING key reads as OFF (not the usual offOnly "on"): a build that reaches people before
    /// the server is seeded must not offer a writer the callables would refuse.
    @MainActor static var articles: Bool { LiveFeatures.shared.bool("articles") ?? false }
}

/// Who may see the article WRITER doors in a channel (SPEC.md 0.1-12, R7). Every door asks here.
enum ArticleFeature {
    /// `articles` on for everyone, or this channel on the owner's test list, or the panel's rollout
    /// (owner 2026-12-03, `config/features.rollout.articles`) lets this account write. Live.
    @MainActor static func writerOn(cid: String) -> Bool {
        AppFeatures.articles || LiveFeatures.shared.articlesChannels.contains(cid)
            || FeatureRollout.isOnForMe(.articles)
    }

    /// The writer doors for me in this conversation: a channel, I am one of its admins (channel
    /// `users` = owner + admins), and the switch is on for it. Free for every channel (never Plus).
    @MainActor static func canWrite(_ conv: Conversation, me: String?) -> Bool {
        guard conv.isChannel, let me, conv.users.contains(me) else { return false }
        return writerOn(cid: conv.id)
    }

    /// Edits after publish (`config/features.articleEdits`, default on): a remote stop for an Update
    /// bug (R50). Hides "Edit article" / "Continue editing".
    @MainActor static var editsOn: Bool { LiveFeatures.shared.bool("articleEdits") ?? true }
}
