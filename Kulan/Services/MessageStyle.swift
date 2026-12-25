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
        case .auto: return "Bubbles only with wallpaper."
        case .plain: return "No wallpaper or incoming bubbles."
        case .bubbles: return "All messages use bubbles."
        }
    }
}

/// The measurements of a plain message (`MessageRowLayout.plainMessage`), in points.
enum PlainMetrics {
    /// Plain direct and group messages reserve this column even on continuation rows.
    static let avatarX: CGFloat = 7
    static let avatarSize: CGFloat = 40
    static let textX: CGFloat = avatarX + avatarSize + 10
    /// Both sides of a message with no photo lane (a channel post), and the right side of every one.
    static let margin: CGFloat = 16
    static let nameToMeta: CGFloat = 6
    static var nameToText: CGFloat { 1 + BubbleMetrics.hairline }
    static let nameToBlock: CGFloat = 10
    /// A file's or a voice note's round button crowds the name sooner than a picture's edge does.
    static let nameToFile: CGFloat = 15
    /// Above the first message of a run, between two short texts of a run, and beside a block.
    static let sideButtonsWidth: CGFloat = 45
    static let capsuleHeight: CGFloat = 42
    static let capsuleSpacing: CGFloat = 6
    // Two normal edges (2pt and one pixel each), plus 3pt above and 1pt below.
    static var runGap: CGFloat { 8 + 2 * BubbleMetrics.hairline }
    static var lineGap: CGFloat { 3 - BubbleMetrics.hairline }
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

    // Selecting, and jumping to a message (`MessageRowCell`): a rounded band across the row.
    static let bandInset: CGFloat = 8
    static let bandOverName: CGFloat = 5.5
    static let bandRadius: CGFloat = 24
    static let selectionBandAlpha: CGFloat = 0.10
    static let jumpBandAlpha: CGFloat = 0.12
    static let bandFadeIn: TimeInterval = 0.2
    static let selectionBandFadeOut: TimeInterval = 0.2
    static let jumpBandFadeOut: TimeInterval = 0.4

    /// The page of a plain chat, a touch softer than pure white and black, and the hairline round a
    /// card on it (a poll, a place, a contact, a call): the card is the page's colour, outlined.
    static func page(dark: Bool) -> UInt { dark ? 0x141415 : 0xF9F9FB }
    static let cardStroke = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0x3A / 255, green: 0x3A / 255, blue: 0x3C / 255, alpha: 1)
        : UIColor(red: 0xDC / 255, green: 0xDC / 255, blue: 0xE1 / 255, alpha: 1) }

    // Plain unread marker. Keep the UIKit row and the SwiftUI fallback in sync.
    static let unreadFontSize: CGFloat = 13
    static let unreadTop: CGFloat = 6
    static let unreadHeight: CGFloat = 25
    static let unreadBottom: CGFloat = 5
    static let unreadGap: CGFloat = 14
    static let chevronTrail = CGSize(width: 44, height: 8)
}

/// My bubble in a plain chat: the chat's own colour, softened until dark words read on it (light
/// words on a deep version of it at night).
enum SoftTint {
    static func fill(_ hex: UInt, dark: Bool) -> UInt {
        let (h, s, _) = hsb(hex)
        // Black, white and grey have no hue to keep: a neutral, a step darker than the cards.
        guard s >= 0.06 else { return dark ? 0x3A3A3C : 0xEBEBF0 }
        let out = dark ? UIColor(hue: h, saturation: min(max(s, 0.2), 0.45), brightness: 0.3, alpha: 1)
                       : UIColor(hue: h, saturation: min(max(s, 0.14), 0.28), brightness: 0.98, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0, a: CGFloat = 0
        out.getRed(&r, green: &g, blue: &bl, alpha: &a)
        func byte(_ v: CGFloat) -> UInt { UInt((min(max(v, 0), 1) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(bl)
    }

    private static func hsb(_ hex: UInt) -> (h: CGFloat, s: CGFloat, b: CGFloat) {
        let c = UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                        blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return (h, s, b)
    }

    /// Links on the soft bubble: a deep shade of its own colour by day, a light one at night. A grey
    /// bubble has no colour to take, so its links are the ordinary blue.
    static func link(on fill: UInt, dark: Bool) -> UIColor {
        let c = hsb(fill)
        guard c.s >= 0.06 else { return .systemBlue }
        return dark ? UIColor(hue: c.h, saturation: 0.5, brightness: 0.95, alpha: 1)
                    : UIColor(hue: c.h, saturation: 0.95, brightness: 0.62, alpha: 1)
    }

    static func ink(dark: Bool) -> UInt { dark ? 0xFFFFFF : 0x000000 }
}
