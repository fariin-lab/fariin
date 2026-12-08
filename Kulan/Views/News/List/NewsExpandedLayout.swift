import UIKit

// THE NEWS LIST'S STAGE 2 GEOMETRY (newsfeed SPEC 8.2 views line, 8.3 expanded rows, 8.5 pinch and
// mode change, 6.2 read mark, 6.3 pill). Pure maths, unit-tested in `NewsLayoutTests`; the cells and
// the controller only place what these return, so every height is exact and known before a cell
// exists.

// MARK: - Counts (views line, channel line)

enum NewsCount {
    /// "980", "1K", "1.2K", "12.4K", "123K", "1.5M": one decimal under 100, rounded down, ".0" dropped.
    static func short(_ n: Int) -> String {
        let v = max(0, n)
        if v < 1000 { return "\(v)" }
        if v < 1_000_000 { return scaled(Double(v) / 1000, "K") }
        return scaled(Double(v) / 1_000_000, "M")
    }

    private static func scaled(_ x: Double, _ suffix: String) -> String {
        if x >= 100 { return "\(Int(x.rounded(.down)))" + suffix }
        let tenths = Int((x * 10).rounded(.down))
        if tenths % 10 == 0 { return "\(tenths / 10)" + suffix }
        return "\(tenths / 10).\(tenths % 10)" + suffix
    }
}

/// The views line's second half (owner pick "Views C"). The data layer picks the post's top reaction
/// (`NewsPost.topReaction`: one rule with the chat's chips); this only decides whether it can be drawn.
/// Custom (animated) reactions are not text, so the line leaves them out rather than print a key.
enum NewsReactionPick {
    static func forViewsLine(_ top: NewsTopReaction?) -> (emoji: String, count: Int)? {
        guard let top, top.count > 0, !top.emoji.isEmpty, !isCustom(top.emoji) else { return nil }
        return (emoji: top.emoji, count: top.count)
    }

    static func isCustom(_ key: String) -> Bool {
        key.hasPrefix("ce_") || key.hasPrefix("cu_") || CustomReaction.isCustom(key)
    }
}

/// The views line's numbers (13 regular secondary): the bar-chart views icon in a 16 pt box, 4 pt to
/// the count, 12 pt between parts (owner's News pictures 2026-12-03: "ılıl 30K").
enum NewsViewsLineMetrics {
    static let font = UIFont.systemFont(ofSize: 13, weight: .regular)
    /// The owner's views drawing (bars on a base line, no eye; 2026-12-03); template, tinted secondary.
    static let iconName = "ic_views_stats"
    static let icon: CGFloat = 16
    static let iconGap: CGFloat = 4
    static let partGap: CGFloat = 12

    /// What VoiceOver reads after the text.
    static func spoken(views: Int, reaction: (emoji: String, count: Int)?) -> String {
        var s = views == 1 ? "1 view" : "\(NewsCount.short(views)) views"
        if let r = reaction { s += ", \(r.emoji) \(r.count)" }
        return s
    }
}

// MARK: - Read mark and the pill (SPEC 6.2, 6.3)

enum NewsReadMath {
    /// How many rows at the top of the window are newer than `mark` (`prefix(while:)`, SPEC 6.2).
    /// 0 when there is no mark: nothing reads as unread and nothing is repositioned.
    static func unreadPrefix(_ entries: [NewsPost], mark: NewsPosition?) -> Int {
        guard let mark else { return 0 }
        return entries.prefix(while: { $0.pos > mark }).count
    }

    /// The newest (smallest index) row whose WHOLE frame is inside the viewport, +-0.5 pt.
    static func newestFullyVisible(_ rows: [(index: Int, frame: CGRect)], top: CGFloat, bottom: CGFloat) -> Int? {
        var best: Int?
        for r in rows where r.frame.minY >= top - 0.5 && r.frame.maxY <= bottom + 0.5 {
            if best == nil || r.index < best! { best = r.index }
        }
        return best
    }

    /// The opening place of the oldest unread row (or the "You stopped here" divider under it): its
    /// bottom on the viewport's bottom, as a distance from the viewport top (SPEC 6.2).
    static func openingDelta(viewportHeight: CGFloat, rowHeight: CGFloat) -> CGFloat {
        max(0, viewportHeight - rowHeight)
    }
}

enum NewsPillText {
    /// "New posts" while newer posts are not loaded; else "N new posts" above the first visible row;
    /// nil = no pill.
    static func label(count: Int, hasNewer: Bool) -> String? {
        if hasNewer { return "New posts" }
        guard count > 0 else { return nil }
        return count == 1 ? "1 new post" : "\(count) new posts"
    }

    static func spoken(count: Int, hasNewer: Bool) -> String {
        if hasNewer { return "New posts" }
        return (count == 1 ? "1 new post" : "\(count) new posts") + ", scroll to top"
    }
}

/// "You stopped here" (SPEC 6.3 option, owner's design): a 28 pt row between the last unread and the
/// first read row, 13 semibold accent text with a hairline each side.
enum NewsDividerMetrics {
    static let height: CGFloat = 28
    static let font = UIFont.systemFont(ofSize: 13, weight: .semibold)
    static let text = "You stopped here"
    static let lineGap: CGFloat = 10
    static let side: CGFloat = 16
}

// MARK: - Expanded row (SPEC 8.3)

enum NewsExpandedMetrics {
    /// Owner's "Full" picture (2026-12-03): a round 46 pt avatar 14 pt in, its top level with the
    /// name's capitals; the text column starts 8 pt past it.
    /// Owner 2026-12-03 (build 1304): 44, not 46. Moved 1 pt right so its centre stays at 37.
    static let avatar: CGFloat = 44
    static let avatarX: CGFloat = 15
    static let avatarY: CGFloat = 8
    /// The content column starts here and ends 16 pt from the right edge.
    static let column: CGFloat = 68
    static let trailing: CGFloat = 16
    /// The views ("ılıl 30K") end 32 pt from the right edge, not at the column's end (the owner's
    /// "Full" picture: measured 31-33 pt on his 430 pt screen).
    static let viewsTrailing: CGFloat = 32
    /// The photo gallery runs from the column to 8 pt from the right edge (the picture).
    static let galleryTrailing: CGFloat = 8
    static let channelLineY: CGFloat = 6
    static let channelLineHeight: CGFloat = 18
    /// "Forwarded from" sits 4 pt under the channel line; the text moves down by 20.
    static let forwardGap: CGFloat = 4
    static let forwardHeight: CGFloat = 16
    static let forwardShift: CGFloat = 20
    /// The first text line's baseline sits 21 pt under the name's (the picture).
    static let textTop: CGFloat = 25
    static let maxLines = 10
    static let showMoreGap: CGFloat = 2
    /// The summary of a post with no text, no media and no card ("Voice message", ...).
    static let summaryPitch: CGFloat = 20
    static let galleryGap: CGFloat = 6
    /// A card that is the post's first block: its gap under the channel line.
    static let cardTopGap: CGFloat = 8
    /// Above the photos: 12 pt under whatever comes before them (the picture).
    static let mediaGap: CGFloat = 12
    /// One photo: the gallery's whole width, its own shape up to 4:5 tall (`singleMaxRatio` =
    /// height / width). Several (owner's album picture 2026-12-03, measured on his 430 pt phone:
    /// tiles 200 x 267, 8-9 pt apart, the second running off the right edge): equal 3:4 portrait
    /// tiles 200 wide (never wider than the column), 8 pt apart, scrolling sideways.
    static let singleMaxRatio: CGFloat = 1.25
    static let albumTileWidth: CGFloat = 200
    /// Album tile height / width (3:4 portrait).
    static let albumTileRatio: CGFloat = 4.0 / 3.0
    static let galleryItemGap: CGFloat = 8
    static let galleryCorner: CGFloat = 16   // owner 2026-12-03: softer, continuous (Apple) corners
    static let videoLabelInset: CGFloat = 8
    static let cardHeight: CGFloat = 56
    static let cardCorner: CGFloat = 12
    static let cardIcon: CGFloat = 24
    /// The article card (owner's design 5, 2026-12-03): the cover the column's width, 180 tall, corner
    /// 16 continuous, its words on a dark fade 12 pt in. No cover: the channel's colour, as tall as
    /// the words need (label + title + 24) and at least 88.
    static let articleCoverHeight: CGFloat = 180
    static let articleMinHeight: CGFloat = 88
    static let articleCorner: CGFloat = 16
    static let articleInset: CGFloat = 12
    static let articleTitleLines = 2
    /// A sticker post (owner's sticker design 2, 2026-12-03): the sticker itself, 160 x 160, aspect
    /// fit, no box, where the text would be, at the column's left.
    static let stickerSide: CGFloat = 160
    static let bottomInset: CGFloat = 18
    /// The channel line: the name, " · 2h" 5 pt after it, the views on the right at least 6 pt away.
    static let metaGap: CGFloat = 6
    static let ageGap: CGFloat = 5

    /// Owner 2026-12-03: bigger and bold, one colour (label), like the reference feed's names.
    static let nameFont = UIFont.systemFont(ofSize: 16, weight: .bold)
    /// " · 2h" right after the name, grey (the picture).
    static let ageFont = UIFont.systemFont(ofSize: 15, weight: .regular)
    static let forwardFont = UIFont.systemFont(ofSize: 13, weight: .regular)
    static let summaryFont = UIFont.systemFont(ofSize: 15, weight: .regular)
    static let cardTitleFont = UIFont.systemFont(ofSize: 15, weight: .semibold)
    static let cardSubtitleFont = UIFont.systemFont(ofSize: 13, weight: .regular)

    /// The article card's fonts follow the chat's text size: scaled with the chat's body font (17 at
    /// the default size, capped there), which is also what the row cache is keyed on, so the layout
    /// and the card always measure the same font. Capped so two title lines and the label still fit
    /// the 180 pt cover.
    static var articleTitleFont: UIFont {
        .systemFont(ofSize: min(30, (19 * BubbleMetrics.bodyFont.pointSize / 17).rounded()), weight: .semibold)
    }
    static var articleLabelFont: UIFont {
        .systemFont(ofSize: min(20, (13 * BubbleMetrics.bodyFont.pointSize / 17).rounded()), weight: .regular)
    }

    /// "Article · 4 min read", or "Article" when the row does not know the reading time.
    static func articleLabel(mins: Int?) -> String {
        guard let mins, mins > 0 else { return "Article" }
        return "Article \u{00B7} \(mins) min read"
    }

    /// The title's height on the card: its lines (at most two) at the title font's line height.
    static func articleTitleHeight(_ title: String, width: CGFloat, font: UIFont) -> CGFloat {
        let line = ceil(font.lineHeight)
        guard !title.isEmpty, width > 0 else { return line }
        let r = (title as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                 attributes: [.font: font], context: nil)
        let lines = min(articleTitleLines, max(1, Int(ceil(r.height / max(1, font.lineHeight) - 0.01))))
        return CGFloat(lines) * line
    }

    /// The card's height in a `width` column: 56 for poll / file / voice; an article 180 with a cover,
    /// else its words + 24 pt padding, at least 88. Pure for given fonts (tests pass their own).
    static func cardBoxHeight(_ card: NewsCard, width: CGFloat, titleFont: UIFont? = nil,
                              labelFont: UIFont? = nil) -> CGFloat {
        guard case .article(let title, let cover, _) = card else { return cardHeight }
        if let cover, !cover.isEmpty { return articleCoverHeight }
        let tf = titleFont ?? articleTitleFont
        let lf = labelFont ?? articleLabelFont
        let words = ceil(lf.lineHeight) + articleTitleHeight(title, width: width - 2 * articleInset, font: tf)
        return max(articleMinHeight, words + 2 * articleInset)
    }

    static func columnWidth(_ width: CGFloat) -> CGFloat { max(0, width - column - trailing) }
    /// The photos' room: from the column to 8 pt from the right edge.
    static func galleryWidth(_ width: CGFloat) -> CGFloat { max(0, width - column - galleryTrailing) }

    /// The channel line's age: "· 2h" (the compact row's age after a middle dot).
    static func ageText(postMs: Int64, nowMs: Int64) -> String {
        "\u{00B7} " + NewsAge.string(postMs: postMs, nowMs: nowMs)
    }

    /// The line pitch for the chat's text size: 22 at the default 17 pt (the owner's design).
    static func pitch(for font: UIFont) -> CGFloat { (font.pointSize * 22 / 17).rounded() }

    /// Every part's frame in row coordinates. `textLines` is the full text's line count (0 = no text
    /// block); `summary` draws one 20 pt summary line instead of the text. `reply` / `quote`: the
    /// heights of the reply box under the text and the quoted post's card under the photos (2026-12-03),
    /// 0 for none. `card`: the card's height (`cardBoxHeight`); nil = the 56 pt card. `sticker`: the
    /// sticker's side (`stickerSide`), 0 for none.
    static func layout(width: CGFloat, forwarded: Bool, textLines: Int, summary: Bool, expanded: Bool,
                       pitch: CGFloat, media: [CGSize], hasCard: Bool, reply: CGFloat = 0,
                       quote: CGFloat = 0, card: CGFloat? = nil, sticker: CGFloat = 0) -> NewsExpandedLayout {
        var l = NewsExpandedLayout()
        let col = columnWidth(width)
        l.channelLine = CGRect(x: column, y: channelLineY, width: col, height: channelLineHeight)
        var y = textTop
        if forwarded {
            l.forward = CGRect(x: column, y: channelLineY + channelLineHeight + forwardGap, width: col,
                               height: forwardHeight)
            y += forwardShift
        }
        var above = false
        if textLines > 0 {
            if above { y += galleryGap }
            if summary {
                l.isSummary = true
                l.textLines = 1
                l.text = CGRect(x: column, y: y, width: col, height: summaryPitch)
                y += summaryPitch
            } else {
                let cut = !expanded && textLines > maxLines
                let drawn = cut ? maxLines : textLines
                l.isCut = cut
                l.textLines = drawn
                l.text = CGRect(x: column, y: y, width: col, height: CGFloat(drawn) * pitch)
                y += CGFloat(drawn) * pitch
                if cut {
                    l.showMore = CGRect(x: column, y: y + showMoreGap, width: col, height: pitch)
                    y += showMoreGap + pitch
                }
            }
            above = true
        }
        // Owner 2026-12-03 (reply picture 4): the reply strip goes UNDER the post's own text.
        if reply > 0 {
            if above { y += galleryGap }
            l.reply = CGRect(x: column, y: y, width: col, height: reply)
            y += reply
            above = true
        }
        if sticker > 0 {
            if above { y += mediaGap }
            let side = min(sticker, col)
            l.sticker = CGRect(x: column, y: y, width: side, height: side)
            y += side
            above = true
        }
        if !media.isEmpty {
            let sizes = NewsGalleryMath.sizes(media, column: galleryWidth(width))
            if above { y += mediaGap }
            var x: CGFloat = 0
            var items: [CGRect] = []
            for s in sizes {
                items.append(CGRect(x: x, y: 0, width: s.width, height: s.height))
                x += s.width + galleryItemGap
            }
            let h = sizes.map(\.height).max() ?? 0
            l.galleryItems = items
            l.galleryContentWidth = max(0, x - galleryItemGap)
            l.gallery = CGRect(x: 0, y: y, width: width, height: h)
            y += h
            above = true
        }
        // The quoted post's box goes under the poster's own photos (owner's picks 8 and 11,
        // 2026-12-03: your photo big, then the box).
        if quote > 0 {
            if above { y += galleryGap }
            l.quote = CGRect(x: column, y: y, width: col, height: quote)
            y += quote
            above = true
        }
        if hasCard {
            // Owner 2026-12-03 late ("article card touches the name and views"): a card with
            // nothing above it still keeps clear of the channel line.
            y += above ? galleryGap : cardTopGap
            let h = max(1, card ?? cardHeight)
            l.card = CGRect(x: column, y: y, width: col, height: h)
            y += h
        }
        l.height = max(y + bottomInset, avatarY + avatar + bottomInset)
        return l
    }
}

struct NewsExpandedLayout: Equatable {
    var height: CGFloat = 0
    var channelLine: CGRect = .zero
    var forward: CGRect?
    /// The text (or summary) block.
    var text: CGRect?
    /// Lines drawn (10 when cut).
    var textLines = 0
    var isSummary = false
    var isCut = false
    var showMore: CGRect?
    /// The horizontal gallery: full row width (content inset 68 left, 8 right).
    var gallery: CGRect?
    /// Gallery items in the gallery's content coordinates, the first at x 0.
    var galleryItems: [CGRect] = []
    var galleryContentWidth: CGFloat = 0
    var card: CGRect?
    /// The reply box above the text and the quoted post's card under it (2026-12-03).
    var reply: CGRect?
    var quote: CGRect?
    /// A sticker post's sticker (2026-12-03).
    var sticker: CGRect?
}

/// Gallery item sizes (SPEC 8.3; one photo per the owner's "Full" picture 2026-12-03). One item: the
/// whole gallery width (floored), height = round(width / ratio) up to round(width x 1.25), at least 1.
/// Several (2+ photos or videos): equal 3:4 portrait tiles, width = min(200, floor(column)), height =
/// round(width x 4/3), 8 pt apart; each fills its tile (aspect fill), whatever its own shape.
enum NewsGalleryMath {
    static func sizes(_ media: [CGSize], column: CGFloat) -> [CGSize] {
        guard !media.isEmpty, column > 0 else { return [] }
        func ratio(_ s: CGSize) -> CGFloat { s.width > 0 && s.height > 0 ? s.width / s.height : 1 }
        if media.count == 1 {
            let r = ratio(media[0])
            let w = column.rounded(.down)
            let height = min((w * NewsExpandedMetrics.singleMaxRatio).rounded(), (w / r).rounded())
            return [CGSize(width: w, height: max(1, height))]
        }
        let w = min(NewsExpandedMetrics.albumTileWidth, column.rounded(.down))
        let tile = CGSize(width: w, height: max(1, (w * NewsExpandedMetrics.albumTileRatio).rounded()))
        return media.map { _ in tile }
    }
}

/// The expanded text: the chat's text size, `label`, links in the chat's link blue (SPEC 8.3).
enum NewsExpandedText {
    /// Trailing spaces and newlines go (leading ones stay, so link ranges keep their place).
    static func trimmedEnd(_ s: String) -> String {
        var t = s
        while let last = t.last, last.isWhitespace || last.isNewline { t.removeLast() }
        return t
    }

    static func attributes(font: UIFont, pitch: CGFloat, rtl: Bool, color: UIColor) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = pitch
        p.maximumLineHeight = pitch
        p.alignment = .natural
        p.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        p.lineBreakMode = .byWordWrapping
        let lift = max(0, (pitch - font.lineHeight) / 2)
        return [.font: font, .foregroundColor: color, .paragraphStyle: p, .baselineOffset: lift]
    }

    /// The body with its links coloured. Ranges outside the text are dropped.
    static func body(_ text: String, links: [NewsLink], font: UIFont, pitch: CGFloat, color: UIColor) -> NSAttributedString {
        let a = NSMutableAttributedString(string: text, attributes: attributes(
            font: font, pitch: pitch, rtl: NewsCompactText.isRightToLeft(text), color: color))
        let len = a.length
        for l in links where l.location >= 0 && l.length > 0 && l.location + l.length <= len {
            a.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: NSRange(location: l.location, length: l.length))
        }
        return a
    }

    /// Lines the text takes at `width` (uncapped; 0 for empty text).
    static func lineCount(_ a: NSAttributedString, width: CGFloat, pitch: CGFloat) -> Int {
        guard a.length > 0 else { return 0 }
        guard width > 1, pitch > 0 else { return 1 }
        let r = a.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                               options: [.usesLineFragmentOrigin], context: nil)
        return max(1, Int(((r.height - 0.5) / pitch).rounded(.up)))
    }

    /// The link under a character, if any.
    static func link(at index: Int, in links: [NewsLink]) -> NewsLink? {
        links.first { index >= $0.location && index < $0.location + $0.length }
    }
}

/// The expanded channel line's time: "10:12" today, "Yesterday", a weekday within the week, else a
/// compact date (the owner's design).
enum NewsExpandedTime {
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()
    private static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE")
        return f
    }()

    static func string(postMs: Int64, nowMs: Int64, calendar: Calendar = .current) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(postMs) / 1000)
        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        if calendar.isDate(d, inSameDayAs: now) || d > now { return clock.string(from: d) }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) {
            return "Yesterday"
        }
        if now.timeIntervalSince(d) < 6 * 86_400 { return weekday.string(from: d) }
        return NewsAge.compactDate(postMs: postMs, nowMs: nowMs)
    }
}

/// The channel's colour for its name in expanded rows. Added rows carry no colour index, so the
/// channel id picks one from the chat's name palette (stable per channel, the design's coloured names).
enum NewsChannelColor {
    static func color(cid: String, colorIndex: Int?) -> UIColor {
        let pal = BubblePalette.senderPalette
        if let i = colorIndex, !pal.isEmpty { return pal[((i % pal.count) + pal.count) % pal.count] }
        return BubblePalette.senderColor(cid)
    }
}

// MARK: - Floating avatar (SPEC 8.3, ANIMATIONS 14)

enum NewsFloatMath {
    /// One avatar per run of same-channel posts: in its slot, stuck to the top of the visible feed
    /// while the run is on screen, parked at the run's end and leaving with it.
    static func avatarY(runTop: CGFloat, runBottom: CGFloat, visibleTop: CGFloat) -> CGFloat {
        let m = NewsExpandedMetrics.self
        let slot = runTop + m.avatarY
        let park = max(slot, runBottom - m.bottomInset - m.avatar)
        return min(max(slot, visibleTop + m.avatarY), park)
    }

    /// A gallery scrolled under the avatar pushes it left, at most by the column (68 pt) [M55].
    static func galleryPush(scrollX: CGFloat) -> CGFloat {
        -min(max(0, scrollX), NewsExpandedMetrics.column)
    }
}

// MARK: - Mode change (SPEC 8.5, ANIMATIONS 2.5, 2.6)

enum NewsMorphMath {
    /// The row crossing the viewport centre and its centre's distance from the viewport top (the
    /// nearest row when none crosses). nil when there are no rows.
    static func centreAnchor(_ rows: [(id: String, frame: CGRect)], visibleTop: CGFloat,
                             visibleHeight: CGFloat) -> (id: String, mid: CGFloat)? {
        let c = visibleTop + visibleHeight / 2
        if let hit = rows.first(where: { $0.frame.minY <= c && $0.frame.maxY > c }) {
            return (hit.id, hit.frame.midY - visibleTop)
        }
        guard let near = rows.min(by: { abs($0.frame.midY - c) < abs($1.frame.midY - c) }) else { return nil }
        return (near.id, near.frame.midY - visibleTop)
    }

    /// Keeping that centre after the change: the row's new top distance from the viewport top.
    static func topDelta(mid: CGFloat, newHeight: CGFloat) -> CGFloat { mid - newHeight / 2 }
}

// MARK: - Pinch (SPEC 8.5 [M50], ANIMATIONS 3)

enum NewsPinchMath {
    static let low: CGFloat = 0.8
    static let high: CGFloat = 1.25
    static let band: CGFloat = 0.0625
    static let rearm: CGFloat = 0.5

    /// ln(ratio) / -ln(0.8): -1 at 0.8 (pinch in = Compact), +1 at 1.25 (spread = Expanded).
    static func progress(ratio: CGFloat) -> CGFloat {
        guard ratio > 0 else { return 0 }
        return log(ratio) / -log(low)
    }

    /// The feed's scale: the fingers' ratio up to 0.8 / 1.25, then a rubber band of at most 6.25 %.
    static func scale(ratio: CGFloat) -> CGFloat {
        let p = progress(ratio: ratio)
        guard abs(p) > 1 else { return ratio }
        let base = p > 0 ? high : low
        let sign: CGFloat = p > 0 ? 1 : -1
        return base * (1 + sign * band * (1 - exp(-(abs(p) - 1))))
    }

    /// ⛔ THE LIST NEVER GROWS PAST THE SCREEN (owner 2026-12-08: "zoom in and out is not working
    /// well", the whole list scaled past both edges). What the fingers see now: spreading leaves the
    /// list at its size (the switch itself is the answer), pinching in shrinks it a little, at most
    /// 6 %, easing in. `ratio` is measured from the last switch, so a new mode starts at 1.
    static let shrinkMax: CGFloat = 0.06
    static func feedback(ratio: CGFloat) -> CGFloat {
        let p = progress(ratio: ratio)
        guard p < 0 else { return 1 }
        return 1 - shrinkMax * tanh(-p)
    }

    /// The mode a crossing asks for, nil inside the range.
    static func target(progress p: CGFloat) -> NewsDisplayMode? {
        if p >= 1 { return .expanded }
        if p <= -1 { return .compact }
        return nil
    }

    /// The system spring 0.5 back to 1: what is left of the start value at `t` seconds (1 -> 0).
    /// Critically damped (stiffness 555.027, mass 1), its own 0.383 s settle stretched to 0.5 s.
    static func springRemaining(_ t: TimeInterval) -> CGFloat {
        guard t > 0 else { return 1 }
        guard t < 0.5 else { return 0 }
        let omega = sqrt(555.027)
        let tau = t * 0.3832 / 0.5
        return CGFloat((1 + omega * tau) * exp(-omega * tau))
    }
}
