import SwiftUI
import UIKit

// THE PLUS GIFT CARD IN THE OFFICIAL CHAT (owner 2026-12-03).
//
// When the team gives someone Plus, a friend gifts it, or they buy it, the official chat used to
// show a plain post ("Fariin Plus: You now have Fariin Plus until ..."). It is now a centred card of
// our own: the wrapped present from the Scratch Card gift (`GiftWrapView`, the owner's "Satin
// Glint + Spring Jiggle" idle, played once) with the Plus star seal pinned to it, on a soft Plus-blue
// tile with a glow; a bold length ("12 Months of Plus"), one line saying who it is from, the end
// date, and a "View" capsule that opens the Plus page.
//
// The server adds the fields (functions-admin lib/plus.js `plusCard`) beside the unchanged title and
// body, so an old app still shows the words, and a message without them (or with a value this build
// does not know) still draws as the normal post. The chat list line, search and forward keep using
// the title and body.
//
// Drawn as its own small view handed to `AnnouncementRow`, so nothing is added to the chat's long
// modifier chains.

/// The card's fields, as the server writes them.
struct PlusGiftCardInfo: Equatable {
    enum Source: String { case team, friend, purchase }

    let source: Source
    /// Whole months given; 0 when the server sent days instead, or nothing (a purchase).
    let months: Int
    /// Days given, only when they are not a whole number of months (a 7-day grant).
    let days: Int
    /// When the person's whole Plus ends.
    let until: Date?
    /// The gifter's name (a friend's gift only), already cut down by the server.
    let from: String

    init?(data: [String: Any]) {
        guard (data["card"] as? String) == "plusGift",
              let source = Source(rawValue: data["plusSource"] as? String ?? "") else { return nil }
        self.source = source
        self.months = max(0, (data["plusMonths"] as? NSNumber)?.intValue ?? 0)
        self.days = max(0, (data["plusDays"] as? NSNumber)?.intValue ?? 0)
        let ms = (data["plusUntil"] as? NSNumber)?.doubleValue ?? 0
        self.until = ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : nil
        let name = (data["plusFrom"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.from = String(name.prefix(40))
    }

    /// "12 Months of Plus", "1 Month of Plus", "7 Days of Plus"; a purchase says welcome.
    var title: String {
        if source == .purchase { return "Welcome to Fariin Plus" }
        if months > 0 { return months == 1 ? "1 Month of Plus" : "\(months) Months of Plus" }
        if days > 0 { return days == 1 ? "1 Day of Plus" : "\(days) Days of Plus" }
        return "Fariin Plus"
    }

    var subtitle: String {
        switch source {
        case .team:     return "A gift from the Fariin team"
        case .friend:   return from.isEmpty ? "A gift from a friend" : "A gift from \(from)"
        case .purchase: return "Thanks for joining Plus"
        }
    }

    /// "Active until 2 December 2027", in the same words and time zone as the message's text
    /// (the server writes its date in Somali time), so the card and the old text never disagree.
    var untilLine: String? {
        guard let until else { return nil }
        return "Active until " + Self.dateFormatter.string(from: until)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.timeZone = TimeZone(identifier: "Africa/Mogadishu") ?? .current
        f.dateFormat = "d MMMM yyyy"
        return f
    }()
}

/// The card itself. `AnnouncementRow` centres it and adds the long-press outline.
struct PlusGiftCard: View {
    let info: PlusGiftCardInfo
    let sentAt: Date
    let dark: Bool
    var wallpaperBlur: WallpaperBlurState? = nil
    /// Nil in the previews (chat list peek, admin screens): the present stays still there.
    var playKey: String? = nil
    var reaction: String? = nil
    var onReactionTap: (() -> Void)? = nil

    static let radius: CGFloat = 24
    static var width: CGFloat { min(AnnouncementRow.postWidth, 290) }

    private var onWallpaper: Bool { WallpaperStore.shared.hasWallpaper(for: OfficialChannel.cid) }

    var body: some View {
        VStack(spacing: 0) {
            PlusGiftHero(dark: dark, playKey: playKey)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .accessibilityHidden(true)
            words
            viewButton
            footer
        }
        .frame(width: Self.width)
        .background { ReceivedBubbleSurface(dark: dark, onWallpaper: onWallpaper, blur: wallpaperBlur) }
        .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .overlay { rim }
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        VStack(spacing: 4) {
            Text(info.title)
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(info.subtitle)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let line = info.untilLine {
                Text(line)
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    private var viewButton: some View {
        Button { PlusStore.presentUpsell() } label: {
            Text("View")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 132, minHeight: 40)
                .padding(.horizontal, 20)
                .background(Capsule().fill(PlusGiftArt.buttonFill))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View Fariin Plus")
        .padding(.top, 14)
    }

    /// My reaction (the chat's chip colour) on the left, the time on the right, as on a post.
    private var footer: some View {
        HStack(spacing: 4) {
            if let reaction {
                Text(reaction)
                    .font(.system(size: BubbleMetrics.reactionEmojiFont))
                    .padding(.horizontal, 8)
                    .frame(height: BubbleMetrics.reactionChipHeight)
                    .background(Capsule().fill(Color(BubblePalette.accent).opacity(0.18)))
                    .contentShape(Capsule())
                    .onTapGesture { onReactionTap?() }
            }
            Spacer(minLength: 0)
            Text(sentAt.formatted(date: .omitted, time: .shortened))
                .font(Font(BubbleMetrics.metaFont))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var rim: some View {
        if onWallpaper {
            RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                .strokeBorder(Theme.bubbleRim(dark), lineWidth: Theme.bubbleRimWidth)
                .allowsHitTesting(false)
        }
    }
}

/// The card's colours, in one place.
private enum PlusGiftArt {
    static func tileTop(_ dark: Bool) -> Color { dark ? Color(hex: 0x0F3B69) : Color(hex: 0xEDF6FF) }
    static func tileBottom(_ dark: Bool) -> Color { dark ? Color(hex: 0x071C35) : Color(hex: 0xC8E3FF) }
    static func glow(_ dark: Bool) -> Color { PlusBadgeStyle.color.opacity(dark ? 0.6 : 0.38) }
    static func star(_ dark: Bool) -> Color { dark ? Color.white : PlusBadgeStyle.color }
    static func seal(_ dark: Bool) -> Color { dark ? Color(hex: 0x1C1C1E) : Color.white }
    static let buttonFill = LinearGradient(colors: [Color(hex: 0x2FA6FF), Color(hex: 0x0479DE)],
                                           startPoint: .top, endPoint: .bottom)
}

/// The top of the card: the Plus-blue tile, its glow, a few still stars, the present and its seal.
private struct PlusGiftHero: View {
    let dark: Bool
    let playKey: String?

    var body: some View {
        ZStack {
            LinearGradient(colors: [PlusGiftArt.tileTop(dark), PlusGiftArt.tileBottom(dark)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [PlusGiftArt.glow(dark), PlusGiftArt.glow(dark).opacity(0)],
                           center: .center, startRadius: 6, endRadius: 86)
            stars
            present
        }
        .frame(height: 136)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// Four Plus stars around the present, small and faint, never moving.
    private var stars: some View {
        ZStack {
            star(size: 13, opacity: 0.55).offset(x: -84, y: -36)
            star(size: 9, opacity: 0.4).offset(x: -64, y: 40)
            star(size: 11, opacity: 0.5).offset(x: 80, y: -30)
            star(size: 8, opacity: 0.35).offset(x: 92, y: 30)
        }
    }

    private func star(size: CGFloat, opacity: Double) -> some View {
        Image("ic_plus_badge")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(PlusGiftArt.star(dark))
            .frame(width: size, height: size)
            .opacity(opacity)
    }

    /// The wrapped present with the Plus seal on its corner. The shadow is drawn by a plain shape
    /// under it: a shadow on the UIKit view itself would be clipped with its rounded corners.
    private var present: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(hex: 0x9E0F33))
                .frame(width: 74, height: 64)
                .shadow(color: .black.opacity(dark ? 0.45 : 0.2), radius: 9, x: 0, y: 5)
            GiftPresentView(playKey: playKey)
                .frame(width: 74, height: 64)
            seal
                .offset(x: 11, y: 9)
        }
    }

    private var seal: some View {
        Image("ic_plus_badge")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(PlusBadgeStyle.color)
            .frame(width: 19, height: 19)
            .frame(width: 30, height: 30)
            .background(Circle().fill(PlusGiftArt.seal(dark)))
            .shadow(color: .black.opacity(dark ? 0.4 : 0.16), radius: 3, x: 0, y: 1)
    }
}

/// The Scratch Card's wrapped present at card size. Its idle (glint, then jiggle) plays ONE cycle,
/// once per message per launch, only in the real chat (`playKey`); after that, and in the previews,
/// it is the still art. `GiftWrapView` itself skips the idle with Reduce Motion or Low Power Mode.
private struct GiftPresentView: UIViewRepresentable {
    let playKey: String?

    /// Messages whose present has already played this launch.
    @MainActor private static var played = Set<String>()

    func makeUIView(context: Context) -> GiftWrapView {
        let v = GiftWrapView(style: .bubble)
        v.idleCycles = 1
        v.layer.cornerRadius = 12
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        if let key = playKey, !Self.played.contains(key) {
            Self.played.insert(key)
            // One play, then still for good: a re-layout or coming back on screen would start it again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak v] in
                v?.idleEnabled = false
            }
        } else {
            v.idleEnabled = false
        }
        return v
    }

    func updateUIView(_ uiView: GiftWrapView, context: Context) {}
}
