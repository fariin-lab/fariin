import UIKit

/// How messages are drawn in every chat (owner 2026-12-25, Settings > Appearance > Message Style).
///
/// - `bubbles`: the classic look, and the default, so an update changes nobody's chats.
/// - `plain`: what others write sits on the page with no bubble, under their photo, name and time.
///   My own messages stay on the right in a soft tint of the chat colour.
/// - `auto`: a chat with a wallpaper keeps its bubbles (words need a surface over a picture); a chat
///   without one is plain. The one rule is `WallpaperStore.isPlain`.
enum MessageStyle: String, CaseIterable, Identifiable {
    case auto, plain, bubbles

    static let key = "chat.messageStyle.v1"
    var id: String { rawValue }

    static var stored: MessageStyle {
        UserDefaults.standard.string(forKey: key).flatMap(MessageStyle.init(rawValue:)) ?? .bubbles
    }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .plain: return "Plain"
        case .bubbles: return "Bubbles"
        }
    }

    /// The line under the picker.
    var note: String {
        switch self {
        case .auto: return "Chats with a wallpaper use bubbles. Chats without one are plain."
        case .plain: return "Messages from others have no bubble. Wallpapers are hidden while Plain is on."
        case .bubbles: return "Every message sits in its own bubble."
        }
    }
}

/// The measurements of a plain message (`MessageRowLayout.plainMessage`), in points.
enum PlainMetrics {
    /// The sender's photo from the screen's edge. It is `BubbleMetrics.avatarSize` wide, then a gap
    /// of 10, then the words.
    static let avatarX: CGFloat = 7
    static let textX: CGFloat = 7 + BubbleMetrics.avatarSize + 10
    /// Both sides of a message with no photo lane (a channel post), and the right side of every one.
    static let margin: CGFloat = 16
    static let nameToMeta: CGFloat = 6
    static let nameToText: CGFloat = 1
    static let nameToBlock: CGFloat = 8
    /// Above the first message of a run, between two short texts of a run, and beside a block.
    static let runGap: CGFloat = 16
    static let lineGap: CGFloat = 3
    static let blockGap: CGFloat = 8
    /// Messages of one person further apart than this start a new run, with a new name and time.
    static let runInterval: TimeInterval = 600

    // The reply line above the name.
    static let replyFace: CGFloat = 16
    static let replyFaceGap: CGFloat = 4
    static let replyThumb: CGFloat = 16
    static let replyToName: CGFloat = 5
    static let connectorWidth: CGFloat = 1.7
    static let connectorRadius: CGFloat = 11
    static let connectorGap: CGFloat = 4

    /// The four fading chevrons at each end of the unread line (`ChevronTrailView`).
    static let chevronTrail = CGSize(width: 43, height: 5)
}

/// My bubble in a plain chat: the chat's own colour, softened until dark words read on it (light
/// words on a deep version of it at night).
enum SoftTint {
    static func fill(_ hex: UInt, dark: Bool) -> UInt {
        let c = UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                        blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // Black, white and grey have no hue to keep: a neutral, a step darker than the cards.
        guard s >= 0.06 else { return dark ? 0x3A3A3C : 0xE6E6EB }
        let out = dark ? UIColor(hue: h, saturation: min(max(s, 0.2), 0.45), brightness: 0.3, alpha: 1)
                       : UIColor(hue: h, saturation: min(max(s, 0.14), 0.28), brightness: 0.98, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0
        out.getRed(&r, green: &g, blue: &bl, alpha: &a)
        func byte(_ v: CGFloat) -> UInt { UInt((min(max(v, 0), 1) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(bl)
    }

    static func ink(dark: Bool) -> UInt { dark ? 0xFFFFFF : 0x000000 }
}
