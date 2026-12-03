import UIKit

// THE NEWS LIST'S GEOMETRY (newsfeed SPEC 8.2, 8.4, 8.5). Everything here is exact: the list never
// estimates a row height, so an update above the viewport moves the visible rows by an exact amount
// and the list can put them back. Pure maths lives in the enums below (unit-tested in
// `NewsLayoutTests`); `NewsFeedLayout` only stacks the heights it is handed.

// MARK: - Compact row metrics (SPEC 8.2)

/// The compact row's numbers. Fixed sizes in v1 (Dynamic Type keeps the row as is, SPEC 8.2 [m21]).
enum NewsRowMetrics {
    static let side: CGFloat = 16
    static let topInset: CGFloat = 8
    static let headerHeight: CGFloat = 22
    /// Every header part is centred on this y.
    static let headerCenterY: CGFloat = 19
    static let avatar: CGFloat = 16
    /// avatar > name > verified badge > age.
    static let gap: CGFloat = 4
    static let verified: CGFloat = 16
    static let textTop: CGFloat = 31
    static let bottomInset: CGFloat = 7
    /// Stage 2, owner pick "Views C" (2026-12-02): a quiet line under the post text, eye + view count,
    /// then the top reaction and its count. 13 regular secondary, 4 pt under the last text line.
    static let viewsGap: CGFloat = 4
    static let viewsHeight: CGFloat = 18
    static let linePitch: CGFloat = 20
    static let maxLines = 3
    static let thumb: CGFloat = 82
    static let thumbCorner: CGFloat = 10
    static let thumbGap: CGFloat = 16
    /// The video label sits this far in from the thumbnail's bottom-left corner.
    static let videoLabelInset: CGFloat = 6
    /// Between the page's top content and the first feed row. 0: the page's top content ends with its
    /// own 8 pt gap (SPEC 8.1 item 5, `NewsTopContent`), so the list adds none.
    static let feedGap: CGFloat = 0

    static let nameFont = UIFont.systemFont(ofSize: 15, weight: .semibold)
    static let ageFont = UIFont.systemFont(ofSize: 13, weight: .regular)
    static let textFont = UIFont.systemFont(ofSize: 15, weight: .regular)
    static let videoFont = UIFont.systemFont(ofSize: 11, weight: .semibold)

    /// The views line adds 22 (4 gap + 18 line): 1 line 80, 2 lines 100, 3 lines 120; with a
    /// thumbnail at least 98 (stage 1 was 58 / 78 / 98 without the views line).
    /// `quote`: the quote box's height under the text (2026-12-03), 0 for none; it adds
    /// `quoteGap` + its height.
    static func compactHeight(lines: Int, hasThumb: Bool, quote: CGFloat = 0) -> CGFloat {
        let n = max(1, min(maxLines, lines))
        let h = textTop + CGFloat(n) * linePitch + quoteRoom(quote) + viewsGap + viewsHeight + bottomInset
        return hasThumb ? max(h, topInset + thumb + topInset) : h
    }

    /// The views line under `lines` lines of text (and the quote box, if any), as wide as the text column.
    static func viewsFrame(width: CGFloat, hasThumb: Bool, lines: Int, quote: CGFloat = 0) -> CGRect {
        let n = max(1, min(maxLines, lines))
        return CGRect(x: side, y: textTop + CGFloat(n) * linePitch + quoteRoom(quote) + viewsGap,
                      width: textWidth(width: width, hasThumb: hasThumb), height: viewsHeight)
    }

    /// A quoted post's box (2026-12-03): 6 pt under the text, as wide as the text column.
    static let quoteGap: CGFloat = 6
    static func quoteRoom(_ quote: CGFloat) -> CGFloat { quote > 0 ? quoteGap + quote : 0 }
    static func quoteFrame(width: CGFloat, hasThumb: Bool, lines: Int, quote: CGFloat) -> CGRect {
        let n = max(1, min(maxLines, lines))
        return CGRect(x: side, y: textTop + CGFloat(n) * linePitch + quoteGap,
                      width: textWidth(width: width, hasThumb: hasThumb), height: quote)
    }

    /// The per-row unread dot (Added, stage 2): 6 pt, accent, left of the avatar, centred on the header line.
    static let unreadDot: CGFloat = 6
    static func unreadDotFrame() -> CGRect {
        CGRect(x: 5, y: headerCenterY - unreadDot / 2, width: unreadDot, height: unreadDot)
    }

    /// The text column and the header line share this width: W - 32, or W - 32 - 98 with a thumbnail.
    static func textWidth(width: CGFloat, hasThumb: Bool) -> CGFloat {
        max(0, width - 2 * side - (hasThumb ? thumb + thumbGap : 0))
    }

    /// The name's room: header - 16 - 4 - 4 - age - (verified ? 20 : 0). It truncates past this.
    static func nameMaxWidth(headerWidth: CGFloat, ageWidth: CGFloat, verified isVerified: Bool) -> CGFloat {
        max(0, headerWidth - avatar - gap - gap - ageWidth - (isVerified ? verified + gap : 0))
    }

    /// Thumbnail at x = W - 16 - 82, y = 8. The row stays left-to-right; only the text follows the post.
    static func thumbFrame(width: CGFloat) -> CGRect {
        CGRect(x: width - side - thumb, y: topInset, width: thumb, height: thumb)
    }

    /// The header parts laid out left to right from x 16. `nameWidth` is the name's own width
    /// (it is clamped to `nameMaxWidth` here).
    struct Header: Equatable {
        var avatar: CGRect
        var name: CGRect
        var verified: CGRect?
        var age: CGRect
    }

    static func header(width: CGFloat, hasThumb: Bool, nameWidth: CGFloat, ageWidth: CGFloat,
                       isVerified: Bool) -> Header {
        let headerWidth = textWidth(width: width, hasThumb: hasThumb)
        let lineTop = headerCenterY - headerHeight / 2
        let av = CGRect(x: side, y: headerCenterY - avatar / 2, width: avatar, height: avatar)
        let nameW = min(ceil(nameWidth), nameMaxWidth(headerWidth: headerWidth, ageWidth: ageWidth,
                                                       verified: isVerified))
        let name = CGRect(x: av.maxX + gap, y: lineTop, width: max(0, nameW), height: headerHeight)
        var x = name.maxX + gap
        var badge: CGRect? = nil
        if isVerified {
            badge = CGRect(x: x, y: headerCenterY - verified / 2, width: verified, height: verified)
            x += verified + gap
        }
        let age = CGRect(x: x, y: lineTop, width: ceil(ageWidth), height: headerHeight)
        return Header(avatar: av, name: name, verified: badge, age: age)
    }

    /// The text block's frame for `lines` lines.
    static func textFrame(width: CGFloat, hasThumb: Bool, lines: Int) -> CGRect {
        let n = max(1, min(maxLines, lines))
        return CGRect(x: side, y: textTop, width: textWidth(width: width, hasThumb: hasThumb),
                      height: CGFloat(n) * linePitch)
    }

    /// "0:12", "1:05", "1:02:03".
    static func durationLabel(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Status rows (SPEC 8.4)

enum NewsStatusMetrics {
    static let side: CGFloat = 32
    static let top: CGFloat = 32
    static let buttonGap: CGFloat = 12
    static let bottom: CGFloat = 32
    static let buttonHeight: CGFloat = 22
    static let textFont = UIFont.systemFont(ofSize: 15, weight: .regular)
    static let buttonFont = UIFont.systemFont(ofSize: 17, weight: .semibold)

    static func text(_ status: NewsStatus) -> String {
        switch status {
        case .loadingSkeleton: return ""
        case .emptyForYou: return "No posts for you yet"
        case .emptyAdded: return "Posts from your channels appear here"
        case .caughtUp: return "You're all caught up"
        case .error: return "Couldn't load posts"
        case .loadMoreFailed: return "Couldn't load more posts"
        case .emptyTopic: return "No posts on this topic yet"
        }
    }

    /// The button under the text, nil when there is none.
    static func button(_ status: NewsStatus) -> String? {
        switch status {
        case .emptyForYou: return "Refresh"
        case .caughtUp: return "Open Added"
        case .error, .loadMoreFailed: return "Retry"
        case .emptyTopic: return "Show All"
        case .loadingSkeleton, .emptyAdded: return nil
        }
    }

    /// A second button beside the first (SPEC 6.4 [M13]: caught up -> "Find channels"), nil for the rest.
    static func secondButton(_ status: NewsStatus) -> String? {
        status == .caughtUp ? "Find channels" : nil
    }

    /// Space between two buttons on one line.
    static let buttonSpacing: CGFloat = 24

    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let r = (text as NSString).boundingRect(with: CGSize(width: max(1, width - 2 * side), height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: textFont], context: nil)
        return ceil(r.height)
    }

    static func height(_ status: NewsStatus, width: CGFloat) -> CGFloat {
        var h = top + textHeight(text(status), width: width)
        if button(status) != nil { h += buttonGap + buttonHeight }
        return h + bottom
    }
}

// MARK: - Age (SPEC 8.2)

/// The server-time correction for ages: `now + skew` (SPEC 8.2 [m37]). L1 may set `skewMs` from a
/// server timestamp; 0 until then.
@MainActor enum NewsClock {
    static var skewMs: Int64 = 0
    static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) + skewMs }
}

enum NewsAge {
    /// < 1 s or negative "now"; < 60 s "30s"; < 1 h "6m"; < 24 h "4h"; < 7 d "3d"; else a medium compact date.
    static func string(postMs: Int64, nowMs: Int64) -> String {
        let delta = (nowMs - postMs) / 1000
        if delta < 1 { return "now" }
        if delta < 60 { return "\(delta)s" }
        if delta < 3600 { return "\(delta / 60)m" }
        if delta < 86_400 { return "\(delta / 3600)h" }
        if delta < 7 * 86_400 { return "\(delta / 86_400)d" }
        return compactDate(postMs: postMs, nowMs: nowMs)
    }

    private static let sameYear: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()
    private static let otherYear: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMdyyyy")
        return f
    }()

    static func compactDate(postMs: Int64, nowMs: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(postMs) / 1000)
        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        let cal = Calendar.current
        let same = cal.component(.year, from: d) == cal.component(.year, from: now)
        return (same ? sameYear : otherYear).string(from: d)
    }

    /// How long until the string can change, so the live label ticks no more often than it must.
    static func refreshInterval(postMs: Int64, nowMs: Int64) -> TimeInterval {
        let delta = (nowMs - postMs) / 1000
        if delta < 60 { return 1 }
        if delta < 3600 { return 30 }
        return 300
    }
}

// MARK: - Compact text (SPEC 8.2)

enum NewsCompactText {
    /// One line of grey preview text: newlines become spaces, runs of spaces collapse; empty text
    /// shows the summary ("Photo", "Poll: ..."). Forwarded posts prefix nothing in compact.
    static func display(_ post: NewsPost) -> String {
        let flat = flatten(post.text)
        return flat.isEmpty ? flatten(post.summary) : flat
    }

    static func flatten(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf16.count)
        var lastSpace = true
        for ch in s {
            if ch.isNewline || ch.isWhitespace {
                if !lastSpace { out.append(" ") }
                lastSpace = true
            } else {
                out.append(ch)
                lastSpace = false
            }
        }
        while out.last == " " { out.removeLast() }
        return out
    }

    /// The post's base direction from its first strong letter (Hebrew / Arabic / Syriac / Thaana /
    /// N'Ko and their presentation forms count as right to left) [m41].
    static func isRightToLeft(_ s: String) -> Bool {
        for u in s.unicodeScalars {
            let v = u.value
            if (0x0590...0x08FF).contains(v) || (0xFB1D...0xFDFF).contains(v) || (0xFE70...0xFEFF).contains(v) {
                return true
            }
            if u.properties.isAlphabetic { return false }
        }
        return false
    }

    static func paragraph(rtl: Bool, truncating: Bool) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = NewsRowMetrics.linePitch
        p.maximumLineHeight = NewsRowMetrics.linePitch
        p.alignment = .natural
        p.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        p.lineBreakMode = truncating ? .byTruncatingTail : .byWordWrapping
        return p
    }

    /// Attributes for drawing (the label truncates the third line) and for measuring (word wrap).
    static func attributes(rtl: Bool, color: UIColor, truncating: Bool) -> [NSAttributedString.Key: Any] {
        // The font's own glyphs sit low in a 20 pt line; lift them so the text is centred in its pitch.
        let font = NewsRowMetrics.textFont
        let lift = max(0, (NewsRowMetrics.linePitch - font.lineHeight) / 2)
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph(rtl: rtl, truncating: truncating),
                .baselineOffset: lift]
    }

    /// Lines the text takes at `width`, capped at 3 (1 for empty text).
    static func lineCount(_ s: String, width: CGFloat) -> Int {
        guard !s.isEmpty, width > 1 else { return 1 }
        let a = NSAttributedString(string: s, attributes: attributes(rtl: isRightToLeft(s), color: .black,
                                                                       truncating: false))
        let r = a.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                               options: [.usesLineFragmentOrigin], context: nil)
        let lines = Int(((r.height - 0.5) / NewsRowMetrics.linePitch).rounded(.up))
        return max(1, min(NewsRowMetrics.maxLines, lines))
    }
}

// MARK: - Skeleton shapes (SPEC 8.4)

enum NewsSkeletonMetrics {
    static let ageBar = CGSize(width: 24, height: 9)
    static let ageBarGap: CGFloat = 8
    static let textBarHeight: CGFloat = 11
    static let textBarRadius: CGFloat = 5.5
    static let tails: [CGFloat] = [0.56, 0.72, 0.44, 0.64, 0.5, 0.68, 0.38]
    /// The name bar's share of the header width (ours: the reference measures placeholder text).
    static let nameBars: [CGFloat] = [0.42, 0.3, 0.5, 0.36, 0.46, 0.33]
    /// As tall as a real 3-line compact row (the views line's room included, 120), so the rows that
    /// replace the skeleton land where its bars were.
    static let rowHeight: CGFloat = NewsRowMetrics.compactHeight(lines: 3, hasThumb: false)

    static func hasThumb(index: Int) -> Bool { index % 3 != 0 }

    /// Widths of the three text bars of row `index` in a text column `width` wide: 100 %, 93 %, tail.
    static func textBarWidths(index: Int, width: CGFloat) -> [CGFloat] {
        [width, (width * 0.93).rounded(), (width * tails[index % tails.count]).rounded()]
    }

    /// Every shape of row `index` in row coordinates (the row is `rowHeight` tall).
    static func shapes(index: Int, width: CGFloat) -> [(rect: CGRect, radius: CGFloat)] {
        let thumb = hasThumb(index: index)
        let col = NewsRowMetrics.textWidth(width: width, hasThumb: thumb)
        let cy = NewsRowMetrics.headerCenterY
        var out: [(rect: CGRect, radius: CGFloat)] = []
        let av = NewsRowMetrics.avatar
        out.append((CGRect(x: NewsRowMetrics.side, y: cy - av / 2, width: av, height: av), av / 2))
        let nameX = NewsRowMetrics.side + av + NewsRowMetrics.gap
        let nameW = (col * nameBars[index % nameBars.count]).rounded()
        out.append((CGRect(x: nameX, y: cy - textBarHeight / 2, width: nameW, height: textBarHeight), textBarRadius))
        out.append((CGRect(x: nameX + nameW + ageBarGap, y: cy - ageBar.height / 2, width: ageBar.width,
                           height: ageBar.height), ageBar.height / 2))
        for (i, w) in textBarWidths(index: index, width: col).enumerated() {
            let y = NewsRowMetrics.textTop + CGFloat(i) * NewsRowMetrics.linePitch
                + (NewsRowMetrics.linePitch - textBarHeight) / 2
            out.append((CGRect(x: NewsRowMetrics.side, y: y, width: w, height: textBarHeight), textBarRadius))
        }
        if thumb { out.append((NewsRowMetrics.thumbFrame(width: width), NewsRowMetrics.thumbCorner)) }
        return out
    }
}

// MARK: - The layout (SPEC 8.5)

/// One column of rows with exact heights, under the page's top content. Heights come from the list
/// controller by item identity (`heightForItem`), so they are always the new snapshot's during an
/// update. No estimates, no self-sizing.
final class NewsFeedLayout: UICollectionViewLayout {
    /// The top content's height (Friends heading + strip + its 8 pt gap); the feed starts under it.
    var topHeight: CGFloat = 0 {
        didSet { if topHeight != oldValue { invalidateLayout() } }
    }
    /// Height of the item at an index path (section 0 = the feed). Stage 2: the controller answers by
    /// the display mode (compact / expanded) and Show more state.
    var heightForItem: (IndexPath) -> CGFloat = { _ in 0 }

    private var attributes: [UICollectionViewLayoutAttributes] = []
    private var previousAttributes: [UICollectionViewLayoutAttributes] = []
    private var contentHeight: CGFloat = 0
    private var width: CGFloat = 0

    /// Where the first feed row starts.
    var feedTop: CGFloat { topHeight > 0 ? topHeight + NewsRowMetrics.feedGap : 0 }

    override func prepare() {
        super.prepare()
        // Kept for the fade-out of deleted rows (their frames before the update).
        previousAttributes = attributes
        attributes.removeAll(keepingCapacity: true)
        guard let cv = collectionView else { contentHeight = 0; return }
        width = cv.bounds.width
        var y = feedTop
        let sections = cv.numberOfSections
        for s in 0..<sections {
            let n = cv.numberOfItems(inSection: s)
            for i in 0..<n {
                let ip = IndexPath(item: i, section: s)
                let h = max(0, heightForItem(ip))
                let a = UICollectionViewLayoutAttributes(forCellWith: ip)
                a.frame = CGRect(x: 0, y: y, width: width, height: h)
                attributes.append(a)
                y += h
            }
        }
        contentHeight = y
    }

    override var collectionViewContentSize: CGSize { CGSize(width: width, height: contentHeight) }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !attributes.isEmpty else { return [] }
        // Rows are sorted by y: binary search the first row reaching into the rect.
        var lo = 0, hi = attributes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if attributes[mid].frame.maxY <= rect.minY { lo = mid + 1 } else { hi = mid }
        }
        var out: [UICollectionViewLayoutAttributes] = []
        var i = lo
        while i < attributes.count, attributes[i].frame.minY < rect.maxY {
            out.append(attributes[i])
            i += 1
        }
        return out
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        attributes.first { $0.indexPath == indexPath }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != width
    }

    /// The prepared frame of an item, nil when it is not in the layout.
    func frame(at indexPath: IndexPath) -> CGRect? {
        attributes.first { $0.indexPath == indexPath }?.frame
    }

    /// The prepared frame of feed item `item` in O(1): the feed is one section, so the attributes
    /// array is in item order. Falls back to the search when that does not hold.
    func frame(atItem item: Int) -> CGRect? {
        guard item >= 0 else { return nil }
        if item < attributes.count, attributes[item].indexPath.section == 0, attributes[item].indexPath.item == item {
            return attributes[item].frame
        }
        return frame(at: IndexPath(item: item, section: 0))
    }

    // MARK: Inserted and deleted rows (ANIMATIONS 7.8)
    //
    // A row inserted or removed during an animated update fades in its own final place instead of
    // showing at full alpha on top of the rows sliding past it. Rows that only move are untouched.

    private var insertedPaths = Set<IndexPath>()
    private var deletedPaths = Set<IndexPath>()

    /// Set by the list for one animated update (new posts sliding in at the top): inserted rows
    /// also start this far below their place and rise into it while they fade in. 0 = fade only.
    var insertRise: CGFloat = 0

    override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updateItems)
        insertedPaths.removeAll()
        deletedPaths.removeAll()
        for u in updateItems {
            switch u.updateAction {
            case .insert:
                if let ip = u.indexPathAfterUpdate, ip.item != NSNotFound { insertedPaths.insert(ip) }
            case .delete:
                if let ip = u.indexPathBeforeUpdate, ip.item != NSNotFound { deletedPaths.insert(ip) }
            default:
                break
            }
        }
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        insertedPaths.removeAll()
        deletedPaths.removeAll()
        previousAttributes.removeAll()
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let base = super.initialLayoutAttributesForAppearingItem(at: itemIndexPath)
        guard insertedPaths.contains(itemIndexPath),
              let fin = layoutAttributesForItem(at: itemIndexPath)?.copy() as? UICollectionViewLayoutAttributes
        else { return base }
        fin.alpha = 0
        if insertRise != 0 { fin.transform = CGAffineTransform(translationX: 0, y: insertRise) }
        return fin
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let base = super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        guard deletedPaths.contains(itemIndexPath),
              let old = previousAttributes.first(where: { $0.indexPath == itemIndexPath })?.copy()
                as? UICollectionViewLayoutAttributes
        else { return base }
        old.alpha = 0
        return old
    }
}
