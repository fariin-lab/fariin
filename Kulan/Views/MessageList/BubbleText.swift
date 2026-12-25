import UIKit

// ===== The bubble's text, and the footer that shares its last line =====
//
// The reference app's footer rule, which this reproduces exactly: the timestamp shares the
// message's LAST line when it fits, otherwise it drops to a row of its own. The fit case works by
// appending an INVISIBLE run that mirrors the real footer to the end of the body, so only the last
// line leaves a gap, with the real footer drawn on top of that gap. An `HStack { text; time }`
// instead reserves a full-height column beside the text and every line wraps early.
//
// ⚠️ THE RESERVATION IS REAL TEXT, NOT A SPACER BOX. An `NSTextAttachment` sized to the footer's
// width is one unbreakable glyph, so a long last word plus the box wraps differently from the same
// word plus breakable text.
// ⛔ SUPERSEDED 2026-09-26: there is no reservation any more. `build` measures the last laid-out
// line directly, the reference app's way — see `footerWidth`.
// Mirroring the footer's actual runs is what keeps the two decisions consistent.

enum BubbleText {
    // Built ONCE. Constructing an NSDataDetector or an NSRegularExpression per bubble per render
    // was the main scroll-jank source before the migration.
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let mentionRegex = try? NSRegularExpression(pattern: "@([A-Za-z0-9_]{3,24})")
    /// #hashtag: '#' then letters (any script), digits or '_', not glued to a word before it
    /// ("a#b" is no tag). Digits-only ("#1") is refused in `tagRanges`.
    private static let hashtagRegex = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{M}\\p{N}_#])#[\\p{L}\\p{M}\\p{N}_]+")
    /// $cashtag: '$' then 1-8 ASCII letters ($BTC, $aapl), not glued to a word before it and not
    /// running on into more letters or digits, so "$100" and "$ABCDEFGHI" are no tags.
    private static let cashtagRegex = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{M}\\p{N}_$])\\$[A-Za-z]{1,8}(?![\\p{L}\\p{N}_])")

    /// The #hashtag and $cashtag ranges in `text` (the reference app's rules), UTF-16.
    static func tagRanges(in text: String) -> [NSRange] {
        guard text.contains("#") || text.contains("$") else { return [] }
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var out: [NSRange] = []
        if text.contains("#"), let re = hashtagRegex {
            for m in re.matches(in: text, range: whole) {
                // At least one letter or underscore after '#': "#2024" stays plain text.
                let tail = ns.substring(with: NSRange(location: m.range.location + 1, length: m.range.length - 1))
                if tail.unicodeScalars.contains(where: { $0 == "_" || CharacterSet.letters.contains($0) }) {
                    out.append(m.range)
                }
            }
        }
        if text.contains("$"), let re = cashtagRegex {
            for m in re.matches(in: text, range: whole) { out.append(m.range) }
        }
        return out
    }

    /// A link range the renderer turned into a tappable run, so the cell can hit-test taps without
    /// re-running the detector.
    struct LinkRun: Equatable {
        var range: NSRange
        var url: URL
        /// Words the author linked to an address they do not show (Format > Link): a tap asks
        /// first and shows the address, so a link cannot pretend to be another site.
        var hidden = false
    }

    struct Built {
        var body: NSAttributedString
        var links: [LinkRun]
        var metaOnOwnLine: Bool
        /// The last line plus the footer, when the footer shares that line; 0 when it has its own row.
        var minContentWidth: CGFloat
    }

    // ── The body ──

    /// Body text with tappable links, @usernames, group mentions and the in-chat search highlight.
    /// `textColor` is the resolved foreground for this bubble (white on mine, black/white on theirs).
    /// `liveEmoji`: words drawn in the bubble's body label, which lays moving views over its custom
    /// emoji, so a still not drawn yet is drawn off the main thread (`CustomEmojiText.inline`).
    static func body(_ t: BubbleBody.TextBody, isMe: Bool, textColor: UIColor,
                     accent: UIColor, linkColor styledLink: UIColor? = nil,
                     liveEmoji: Bool = false) -> (NSMutableAttributedString, [LinkRun]) {
        // CUSTOM EMOJI IN TEXT (owner 2026-11-28, `CustomEmojiText`): the words are styled as usual
        // with the alt emoji in place, then each custom one becomes its picture, and every tap run
        // moves onto the shorter string. Drawn for every reader, whoever sent it.
        if t.links.contains(where: { CustomEmojiText.isMarker($0.url) }) {
            var plain = t
            plain.links = t.links.filter { !CustomEmojiText.isMarker($0.url) }
            let (out, runs) = body(plain, isMe: isMe, textColor: textColor, accent: accent, linkColor: styledLink)
            let done = CustomEmojiText.inline(out, links: t.links, font: BubbleMetrics.bodyFont,
                                              cachedOnly: liveEmoji)
            guard !done.isEmpty else { return (out, runs) }
            return (out, runs.compactMap { run in
                CustomEmojiText.moved(run.range, spans: done).map { var r = run; r.range = $0; return r }
            })
        }
        let full = t.text
        let out = NSMutableAttributedString(string: full, attributes: [
            .font: BubbleMetrics.bodyFont,
            .foregroundColor: textColor,
        ])
        let ns = full as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var links: [LinkRun] = []

        // Bold spans the author set (channel posts). Same size, heavier weight; this one string is
        // both measured and drawn, so the height stays right.
        if !t.bold.isEmpty {
            let boldFont = UIFont.systemFont(ofSize: BubbleMetrics.bodyFont.pointSize, weight: .semibold)
            for r in TextFormat.normalized(t.bold, length: ns.length) {
                out.addAttribute(.font, value: boldFont, range: r)
            }
        }

        // Italic, underline, strikethrough (owner 2026-12-19): on the same one string, after bold so
        // a bold-italic word keeps its weight.
        TextFormat.applyStyles(t.links, to: out)

        // #hashtags and $cashtags in every chat (channel posts 2026-11-20, all chats 2026-11-21): the
        // link colour, no line on theirs. On my bubble (or a bubble style) the colour is the text's
        // own, so a line marks the tag, the way linked words are marked there.
        // First, so the search highlight, links, @names and Format > Link below all paint over a tag.
        // Each tag is a run to `TagPosts.url` (Tag Search, Fariin Plus), added LAST and only where no
        // other run sits: an address with "#part" in it or a linked word keeps its own tap. Whether
        // the tap does anything is decided at the tap (`MessageRowCell`), so `.off` stays a plain tap.
        var tagRuns: [LinkRun] = []
        if t.tags {
            let tagColor: UIColor = styledLink ?? (isMe ? .white : .systemBlue)
            for r in tagRanges(in: full) where r.location + r.length <= ns.length {
                out.addAttribute(.foregroundColor, value: tagColor, range: r)
                if isMe || styledLink != nil {
                    out.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r)
                }
                if let url = TagPosts.url(for: ns.substring(with: r)) {
                    tagRuns.append(LinkRun(range: r, url: url))
                }
            }
        }
        func withTags(_ runs: [LinkRun]) -> [LinkRun] {
            guard !tagRuns.isEmpty else { return runs }
            let free = tagRuns.filter { tag in !runs.contains { NSIntersectionRange($0.range, tag.range).length > 0 } }
            return runs + free
        }

        // In-chat search: highlight the matched TERM, never the whole bubble. Case, diacritic and
        // width insensitive so the highlight finds exactly what the search matched.
        // 2026-09-24 decision D2: each query term, not the whole query as one string (see ChatSearch).
        if t.searchTerm.count >= 2 {
            for sr in ChatSearch.highlightRanges(in: full, query: t.searchTerm) {
                out.addAttributes([.backgroundColor: UIColor.systemYellow, .foregroundColor: UIColor.black],
                                  range: NSRange(sr, in: full))
            }
        }

        // Fast path: no links, no @, no mentions → skip all regex work (the common case).
        // A bare "fariin.com" is a link too (owner 2026-11-06), so the test is the detector's own
        // cheap pre-check, not only "http".
        guard LinkPreviewService.mayHoldLink(full) || full.contains("@") || !t.mentionTokens.isEmpty
                || !t.links.isEmpty else {
            return (out, withTags(links))
        }

        // WHITE on my bubble: the fill is systemBlue (or a vivid custom chat colour), so a blue link
        // was blue-on-blue and effectively invisible. The underline still marks it as tappable.
        // A bubble style passes its own text colour: white links vanished on a pastel (5-angle check).
        let linkColor: UIColor = styledLink ?? (isMe ? .white : .systemBlue)
        func style(_ r: NSRange, url: URL?, underline: Bool) {
            guard r.location != NSNotFound, r.location + r.length <= ns.length else { return }
            out.addAttribute(.foregroundColor, value: linkColor, range: r)
            if underline { out.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
            if let url { links.append(LinkRun(range: r, url: url)) }
        }

        if let detector = linkDetector {
            for m in detector.matches(in: full, range: whole) where m.url != nil {
                // A bare domain opens as https (LinkPreviewService.linkURL).
                style(m.range, url: LinkPreviewService.linkURL(m, in: full), underline: true)
            }
        }
        // @usernames → kulan://u/<handle>, resolved on tap.
        if let re = mentionRegex {
            for m in re.matches(in: full, range: whole) where m.numberOfRanges > 1 {
                let handle = ns.substring(with: m.range(at: 1))
                style(m.range, url: URL(string: "kulan://u/\(handle)"), underline: false)
            }
        }
        // Group @mentions by display name → bold, and accent-tinted on an incoming bubble. Applied
        // last so it overrides the generic username style above.
        // `count > 1` because a mention token is "@" + the display name, and an unresolved name
        // makes that a bare "@" — which would then bold and tint every at-sign in the message.
        var mentionRanges: [NSRange] = []
        for token in t.mentionTokens where token.count > 1 {
            var from = 0
            while from < ns.length {
                let r = ns.range(of: token, range: NSRange(location: from, length: ns.length - from))
                guard r.location != NSNotFound, r.length > 0 else { break }
                out.addAttribute(.font, value: UIFont.systemFont(ofSize: 17, weight: .semibold), range: r)
                if !isMe { out.addAttribute(.foregroundColor, value: accent, range: r) }
                mentionRanges.append(r)
                from = r.location + r.length
            }
        }
        // 2026-10-19: a display-name mention ("@Amina Yusuf") also matched the @username pattern on
        // its first word, so a tap opened kulan://u/Amina, a stranger or nobody. Drop the username
        // link wherever it sits inside a member mention.
        if !mentionRanges.isEmpty {
            links.removeAll { run in
                run.url.scheme == "kulan" && run.url.host == "u"
                    && mentionRanges.contains { NSIntersectionRange($0, run.range).length > 0 }
            }
        }
        // Words the author linked (Format > Link, owner 2026-11-16). Last, so they win over an
        // address or @name found inside them.
        for k in TextFormat.normalizedLinks(t.links, length: ns.length) where !TextStyleMark.isMark(k.url) {
            guard let url = URL(string: k.url) else { continue }
            links.removeAll { NSIntersectionRange($0.range, k.range).length > 0 }
            out.addAttribute(.foregroundColor, value: linkColor, range: k.range)
            // No line under linked words (owner 2026-11-17): the colour marks them. On my bubble the
            // link is the same white as the text (a bubble style: its own text colour), so the line
            // stays there or the link would vanish.
            if isMe || styledLink != nil {
                out.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: k.range)
            }
            let words = ns.substring(with: k.range)
            links.append(LinkRun(range: k.range, url: url, hidden: TextLink.cleanURL(words) != k.url))
        }
        // A group mention ("@Name #1") is not a tag either.
        if !mentionRanges.isEmpty {
            tagRuns.removeAll { tag in mentionRanges.contains { NSIntersectionRange($0, tag.range).length > 0 } }
        }
        return (out, withTags(links))
    }

    // ── The footer ──

    /// The VISIBLE footer: "edited", the time, and the tick.
    /// ⛔ `showClock` IS GONE, AND THAT REVERSES AN OLDER RULE OF HIS ON HIS NEWER WORD.
    ///
    /// This footer used to hold the sending glyph back for 0.8s, on a 2026-08-12 note reasoning
    /// that "the reference never shows a clock on a healthy send". Read from their own source
    /// (`CVComponentFooter`, the `messageStatus` switch) that is not what they do:
    ///
    ///     case .uploading, .sending:
    ///         statusIndicator = StatusIndicator(imageName: "message_status_sending", isAnimated: true)
    ///
    /// No window, no delay — the indicator is there from the first frame and it SPINS. His report,
    /// 2026-08-26, with a photograph of the empty gap the grace window leaves: "time icon is
    /// coming late". So the glyph appears immediately, and `VoiceBubbleView`-style live state is
    /// not needed for it because the state it draws is already in the model.
    /// `solidTicks`: on a picture's dark capsule every tick is drawn at full strength, like the time
    /// beside it (owner, 2026-09-27: the faded "sent" tick read as a grey smudge there). The count
    /// still tells sent from read.
    /// 950, 1.2K, 16K, 1.5M: a channel post's views as the footer shows them.
    static func compactViews(_ n: Int) -> String {
        func short(_ v: Double, _ unit: String) -> String {
            if v >= 10 { return "\(Int(v))\(unit)" }
            let tenths = Int((v * 10).rounded(.down))
            return tenths % 10 == 0 ? "\(tenths / 10)\(unit)" : "\(tenths / 10).\(tenths % 10)\(unit)"
        }
        if n < 1000 { return "\(n)" }
        if n < 1_000_000 { return short(Double(n) / 1000, "K") }
        // A B step (audit E9): a billion read "1000M".
        if n < 1_000_000_000 { return short(Double(n) / 1_000_000, "M") }
        return short(Double(n) / 1_000_000_000, "B")
    }

    /// Marks the views eye, so the photo pill knows its line carries one (`floatingMeta`).
    static let viewsEyeKey = NSAttributedString.Key("kulan.viewsEye")
    /// Marks the replies arrow, for the same reason as `viewsEyeKey`.
    static let repliesArrowKey = NSAttributedString.Key("kulan.repliesArrow")

    /// A group message's reply count as the footer shows it: whole thousands and millions, no
    /// decimals (1500 reads "1K", 1000 still reads "1000"), the reference app's rule.
    static func compactReplies(_ n: Int) -> String {
        if n > 1_000_000 { return "\(n / 1_000_000)M" }
        if n > 1000 { return "\(n / 1000)K" }
        return "\(n)"
    }

    /// The views icon with `gap` points of clear space on its right (see meta()), tinted `color`.
    /// The padded bitmap is cached UNTINTED (meta() runs for every channel bubble on every layout
    /// pass) and the tint goes on top with `withTintColor`, as before: the received meta colour is
    /// dynamic (secondaryLabel), and baking it into the bitmap would freeze light or dark.
    private static var viewsIconCache: [String: UIImage] = [:]
    private static let viewsIconLock = NSLock()
    private static func paddedViewsIcon(_ icon: UIImage, side: CGFloat, gap: CGFloat, color: UIColor) -> UIImage {
        let key = "\(side)|\(gap)"
        viewsIconLock.lock(); defer { viewsIconLock.unlock() }
        let base: UIImage
        if let hit = viewsIconCache[key] {
            base = hit
        } else {
            let fmt = UIGraphicsImageRendererFormat.preferred()
            fmt.opaque = false
            base = UIGraphicsImageRenderer(size: CGSize(width: side + gap, height: side), format: fmt).image { _ in
                icon.withTintColor(.black, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            if viewsIconCache.count > 8 { viewsIconCache.removeAll() }
            viewsIconCache[key] = base
        }
        return base.withTintColor(color, renderingMode: .alwaysOriginal)
    }

    static func meta(_ m: MetaChrome, isMe: Bool, color: UIColor, solidTicks: Bool = false,
                     plainHeader: Bool = false) -> NSAttributedString {
        let s = NSMutableAttributedString()
        // A signed channel post: the admin's name first (Sign Posts), at most 24 characters.
        if let who = m.signature, !who.isEmpty {
            let short = who.count > 24 ? String(who.prefix(23)) + "…" : who
            s.append(NSAttributedString(string: short + "  ", attributes: [
                .font: BubbleMetrics.metaItalicFont, .foregroundColor: color]))
        }
        // A channel post (2026-10-28): the eye and how many have seen it, before everything else.
        // Owner 2026-11-15 (close-up of "eye 1 1:32 PM"): the three did not sit as one group. Now:
        //  · the eye is drawn at the text's own weight and size (it was semibold, heavier than the
        //    digits), so it reads as part of the line;
        //  · its INK is centred on the digits' middle (cap height / 2). The symbol image carries
        //    clear space of its own (alignmentRectInsets); centring the whole image put the eye off;
        //  · fixed gaps instead of spaces: eye→count 3pt, count→time 6pt (one space and two spaces
        //    of this font were 3.7 and 6.7pt and looked uneven).
        // Owner 2026-11-19: the filled eye, not the outline.
        // Owner 2026-12-03 ("views icon channels change, use this"): his bar-chart drawing
        // (ic_views_stats) replaces the eye. Its ink fills the 24 box from 1.25 to 22.75, so the box
        // is sized to make the ink exactly the digits' cap height, and lowered by the 1.25 margin so
        // the bars stand on the baseline with the digits. Still tagged `viewsEyeKey` (pill lift).
        // Owner 2026-12-03 (build 1304 close-up, "looks small and no space between icon and number"):
        //  · his newer drawing, ink 1...23 of the 24 box (22 tall);
        //  · the ink is 1.35 x the digits' cap height, centred on the digits' middle, so it reads
        //    as an icon and not as a tiny glyph;
        //  · the 4 pt gap is clear space INSIDE the attachment image. `.kern` on an attachment
        //    character was not applied on the phone (icon and digits touched), so never rely on it.
        if !plainHeader, let v = m.views, let eye = UIImage(named: "ic_views_stats") {
            let font = BubbleMetrics.metaFont
            // Owner 2026-12-03 late ("looks small, add size but not too much"): 1.35 -> 1.6.
            let ink = (font.capHeight * 1.6).rounded(.up)
            let side = ink * 24 / 22
            let gap: CGFloat = 4
            let a = NSTextAttachment()
            a.image = paddedViewsIcon(eye, side: side, gap: gap, color: color)
            // Owner 2026-12-04 ("looks incomplete"): centred on the digits, the ink went ~2.6 pt
            // under the baseline, past the line's descent, and the base line of the chart was cut
            // off. The ink's bottom now sits 1.5 pt under the baseline (inside the descent), and
            // the icon is never lower than centred.
            let centred = font.capHeight / 2 - side / 2
            let inkBottomAt: CGFloat = -min(1.5, abs(font.descender) - 0.5)
            let y = max(centred, inkBottomAt - side / 24)
            a.bounds = CGRect(x: 0, y: y, width: side + gap, height: side)
            let eyeStr = NSMutableAttributedString(attachment: a)
            eyeStr.addAttribute(viewsEyeKey, value: true, range: NSRange(location: 0, length: eyeStr.length))
            s.append(eyeStr)
            let count = NSMutableAttributedString(string: compactViews(v), attributes: [
                .font: font, .foregroundColor: color])
            count.addAttribute(.kern, value: 6, range: NSRange(location: count.length - 1, length: 1))
            s.append(count)
        }
        // A group message's replies (owner 2026-12-01): a reply arrow and the count, drawn the
        // same way as the views eye above (the text's size and weight, ink centred on the digits,
        // 3pt arrow -> count, 6pt count -> what follows). Not a button.
        if let r = m.replies, r > 0,
           let arrow = UIImage(systemName: "arrowshape.turn.up.left.fill",
                               withConfiguration: UIImage.SymbolConfiguration(
                                  pointSize: (BubbleMetrics.metaFont.pointSize * 0.86).rounded(), weight: .regular)) {
            let font = BubbleMetrics.metaFont
            let a = NSTextAttachment()
            a.image = arrow.withTintColor(color, renderingMode: .alwaysOriginal)
            a.bounds = CGRect(x: 0, y: (font.capHeight - arrow.size.height) / 2,
                              width: arrow.size.width, height: arrow.size.height)
            let arrowStr = NSMutableAttributedString(attachment: a)
            arrowStr.addAttribute(.kern, value: 3, range: NSRange(location: 0, length: arrowStr.length))
            arrowStr.addAttribute(repliesArrowKey, value: true, range: NSRange(location: 0, length: arrowStr.length))
            s.append(arrowStr)
            let count = NSMutableAttributedString(string: compactReplies(r), attributes: [
                .font: font, .foregroundColor: color])
            count.addAttribute(.kern, value: 6, range: NSRange(location: count.length - 1, length: 1))
            s.append(count)
        }
        if m.edited {
            s.append(NSAttributedString(string: "edited ", attributes: [
                .font: BubbleMetrics.metaItalicFont, .foregroundColor: color]))
        }
        s.append(NSAttributedString(string: m.timeText, attributes: [
            .font: BubbleMetrics.metaFont, .foregroundColor: color]))
        // ⛔ TIME → TIMER → TICK — owner, 2026-09-29. The timer used to be a separate view laid
        // just LEFT of the time, with room reserved for it by hand in three places, and it drifted
        // out of place. It is part of the footer text now, so it is measured with it everywhere the
        // footer is (inline, own line, photo capsule, reaction row) and cannot land anywhere else.
        if plainHeader, let count = m.views {
            let font = BubbleMetrics.metaFont
            if s.length > 0 { s.addAttribute(.kern, value: 8, range: NSRange(location: s.length - 1, length: 1)) }
            if let bars = UIImage(named: "ic_views_stats") {
                // Keep the drawing within the font's ascent/descent. A taller attachment
                // moves the entire timestamp down relative to the channel name.
                let side = min(ceil(font.capHeight * 1.6) * 24 / 22,
                               2 * font.ascender - font.capHeight,
                               font.capHeight - 2 * font.descender)
                let gap: CGFloat = 4
                let icon = NSTextAttachment()
                icon.image = paddedViewsIcon(bars, side: side, gap: gap, color: color)
                icon.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side + gap, height: side)
                let image = NSMutableAttributedString(attachment: icon)
                image.addAttributes([viewsEyeKey: true, .font: font], range: NSRange(location: 0, length: 1))
                s.append(image)
            }
            s.append(NSAttributedString(string: compactViews(count), attributes: [.font: font, .foregroundColor: color]))
        }
        if m.expiresAt != nil,
           let t = UIImage(systemName: "timer",
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)) {
            let a = NSTextAttachment()
            a.image = t.withTintColor(color, renderingMode: .alwaysOriginal)
            let cap = BubbleMetrics.metaFont.capHeight
            a.bounds = CGRect(x: 0, y: (cap - t.size.height) / 2, width: t.size.width, height: t.size.height)
            s.append(NSAttributedString(string: " ", attributes: [.font: BubbleMetrics.metaFont]))
            s.append(NSAttributedString(attachment: a))
        }
        // ⛔ A FAILED SEND HAS NO FOOTER GLYPH. Theirs: `case .failed: // No status indicator icon.`
        // The red (!) outside the bubble says it, and drawing both put two exclamation marks on one
        // message — which is what his 2026-08-26 screenshot shows.
        // A channel post is drawn on the reader's side (`isMe` false) yet carries the sending clock
        // while it goes out: its slot is reserved too, or the clock sat on "PM" (owner 2026-11-10).
        guard isMe || m.tick == .sending, m.tick != .none, m.tick != .failed,
              let img = BubbleTicks.image(m.tick) else { return s }
        let a = NSTextAttachment()
        // ⛔ WHILE SENDING THE SLOT IS RESERVED BUT EMPTY. The spinning clock is a separate view
        // laid over this slot (`MessageRowView.setSendingSpin`), because an attachment cannot
        // rotate. Drawing the glyph here as well put a still clock UNDER the spinning one — his
        // 2026-08-26 screenshot, two clocks overlapping. Same image, same size, clear ink: the
        // footer measures identically, so the bubble never resizes when the tick lands.
        // ⛔ READ IS SOLID, SENT AND DELIVERED ARE FADED — 2026-09-25. My bubble is always a strong
        // colour with white text (any chat colour, any gradient, a dark photo capsule), so a coloured
        // "read" tick would vanish on the one that matches it: blue on the default blue bubble. Full
        // white against half white is readable on every one of them, and the tick COUNT carries the
        // rest (one = on the server, two = on their phone). The chat list, on a plain background,
        // is where read turns blue.
        let ink: UIColor
        switch m.tick {
        case .sending: ink = .clear
        case .failed: ink = .systemRed
        case .read: ink = color.withAlphaComponent(1)
        default: ink = color.withAlphaComponent(solidTicks ? 1 : 0.55)
        }
        a.image = img.withTintColor(ink, renderingMode: .alwaysOriginal)
        // ⛔ CENTRED ON THE CAP HEIGHT, AND IT MUST NOT MAKE THE LINE TALLER — his screenshot,
        // 2026-08-28: on a photo, the timestamp sits low in its dark pill with a visible gap above
        // it and almost none below. Measured off that screenshot: a 59px pill with 27px above the
        // digits and 11px below.
        //
        // THE PILL WAS NOT THE PROBLEM; THIS LINE WAS. `y: -1` hangs a symbol image that is about
        // 12pt tall one point below the baseline, so it reaches ~11pt ABOVE it — past the 10pt
        // font's own ascent. `boundingRect` then reports a line ~2pt taller than the font's, the
        // capsule is built from that inflated box (`floatingMeta`), and the capsule grows UPWARD
        // while the text stays where its baseline puts it. The gap all ends up on top.
        //
        // Centring the glyph on the cap height is where the eye expects a tick beside text anyway,
        // and it keeps the glyph inside the font's own ascent/descent, so the line box is the
        // font's line box and every footer in the app is measured from the same number again.
        let f = BubbleMetrics.metaFont
        a.bounds = CGRect(x: 0, y: (f.capHeight - img.size.height) / 2,
                          width: img.size.width, height: img.size.height)
        // ⛔ THE SPACE CARRIES THE TIME'S FONT — owner, 2026-09-28, a GIF and a photo: the time and
        // tick sat right in the grey pill, the tick against its edge. A run with no font is measured
        // (`lineSize`, `boundingRect`) in the 12pt default, but a label DRAWS it in its own font, so
        // the drawn line was wider than the pill built around the measured one and every extra point
        // landed on the right. With the font stated, measure and draw are the same string.
        s.append(NSAttributedString(string: " ", attributes: [.font: f]))
        s.append(NSAttributedString(attachment: a))
        return s
    }

    /// ⛔ THE REFERENCE APP'S FOOTER RULE, READ FROM ITS SOURCE — owner, 2026-09-26: "study the
    /// actual layout logic and reproduce it, short, long, multi-line, every case".
    ///
    /// Theirs measures the width of the text's LAST LAID-OUT LINE and adds the footer's own width.
    /// If that fits inside the widest the bubble may be, the footer sits on that line, adds no
    /// height, and the bubble widens to hold both. If not, the footer takes a row of its own under
    /// the text. A right-to-left last line always drops (its trailing edge is on the wrong side).
    ///
    /// This replaces two guesses that disagreed with each other: an INVISIBLE copy of the footer
    /// appended to the text (which wrapped onto a thin line of its own when the last line was
    /// nearly full, so the time was drawn against the words above), and a "longest word" test that
    /// took a run of emoji with no spaces for one enormous word and dropped the time off a last row
    /// that had plenty of room.
    ///
    /// ⚠️ THE FOOTER IS MEASURED IN ITS WIDEST STATE (the read pair) for every send state, so a
    /// bubble never resizes as its message goes from sending to sent to read. A failed send draws
    /// no glyph and reserves none.
    static func footerWidth(_ m: MetaChrome, isMe: Bool) -> CGFloat {
        var widest = m
        if isMe, m.tick != .failed { widest.tick = .read }
        // The timer icon is inside `meta` itself now (time → timer → tick), so it is measured there.
        return BubbleMetrics.metaInlineGap + lineSize(meta(widest, isMe: isMe, color: .black)).width
    }

    /// The width of the last line `s` lays out into at `width`, or nil when the footer cannot share
    /// it: the line reads right to left, or the text ends in a newline (an empty last line the
    /// measured height does not include, so a footer "on" it would sit on the line above).
    static func trailingLineWidth(_ s: NSAttributedString, width: CGFloat) -> CGFloat? {
        guard s.length > 0 else { return 0 }
        let storage = NSTextStorage(attributedString: s)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: max(1, width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        if !layout.extraLineFragmentRect.isEmpty { return nil }
        let lastGlyph = layout.numberOfGlyphs - 1
        guard lastGlyph >= 0 else { return 0 }
        var lineGlyphs = NSRange()
        let used = layout.lineFragmentUsedRect(forGlyphAt: lastGlyph, effectiveRange: &lineGlyphs)
        let chars = layout.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
        let line = (s.string as NSString).substring(with: chars)
        if line.unicodeScalars.contains(where: isRightToLeft) { return nil }
        return ceil(used.maxX)
    }

    /// Hebrew, Arabic, Syriac, Thaana, NKo, Samaritan, and their presentation forms.
    private static func isRightToLeft(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true
        default: return false
        }
    }

    /// Body + links, and where the footer goes, decided against `textAvail` (the widest the text
    /// may wrap in — the bubble's cap minus its insets, or a media box minus its caption insets).
    /// `minContentWidth` is what the content must be at least as wide as when the footer shares the
    /// last line: that line plus the footer.
    static func build(_ t: BubbleBody.TextBody, meta: MetaChrome, isMe: Bool,
                      textColor: UIColor, accent: UIColor, textAvail: CGFloat,
                      linkColor: UIColor? = nil, liveEmoji: Bool = false) -> Built {
        // The quote preview's placeholder words (2026-11-21) are drawn faint.
        let textColor = t.placeholder ? textColor.withAlphaComponent(0.45) : textColor
        let (body, links) = self.body(t, isMe: isMe, textColor: textColor, accent: accent, linkColor: linkColor,
                                      liveEmoji: liveEmoji)
        // No footer at all (a plain message, 2026-12-25): the words alone decide the width.
        if meta.isBlank { return Built(body: body, links: links, metaOnOwnLine: false, minContentWidth: 0) }
        let footer = footerWidth(meta, isMe: isMe)
        if let trailing = trailingLineWidth(body, width: textAvail), trailing + footer <= textAvail {
            return Built(body: body, links: links, metaOnOwnLine: false,
                         minContentWidth: ceil(trailing + footer))
        }
        return Built(body: body, links: links, metaOnOwnLine: true, minContentWidth: 0)
    }

    // ── Measurement ──

    /// The rect an attributed string occupies at `width`. `ceil` on both axes: a fractional height
    /// handed to a cell frame is rounded by UIKit at draw time, and a row measured 0.3pt short
    /// clips its own descenders.
    static func size(_ s: NSAttributedString, width: CGFloat) -> CGSize {
        guard s.length > 0 else { return .zero }
        let r = s.boundingRect(with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
                               options: [.usesLineFragmentOrigin, .usesFontLeading],
                               context: nil)
        var out = CGSize(width: ceil(r.width), height: ceil(r.height))
        // Words with custom emoji (owner 2026-11-29: a channel post lost its last line under the
        // label): also asked of the label's own layout, and the larger answer kept, so the frame
        // handed to the label always holds every line it draws (`CustomEmojiText.labelSize`).
        if CustomEmojiText.hasEmoji(s), let l = CustomEmojiText.labelSize(s, width: width) {
            out.width = max(out.width, min(ceil(l.width), ceil(max(1, width))))
            out.height = max(out.height, ceil(l.height))
        }
        return out
    }

    /// A single line that must never wrap or truncate — the footer, a duration badge, a chip.
    ///
    /// ⚠️ It measures against an UNBOUNDED width and adds a point of slack. `boundingRect` and a
    /// UILabel's own typesetting can disagree by a fraction on a string carrying an image
    /// attachment (the tick), and when the label's frame IS the measured width that fraction is
    /// enough to drop the attachment — the owner's "2:44 PM…" with the ticks gone.
    static func lineSize(_ s: NSAttributedString) -> CGSize {
        guard s.length > 0 else { return .zero }
        let unbounded = CGFloat.greatestFiniteMagnitude
        let r = s.boundingRect(with: CGSize(width: unbounded, height: unbounded),
                               options: [.usesLineFragmentOrigin, .usesFontLeading],
                               context: nil)
        return CGSize(width: ceil(r.width) + 1, height: ceil(r.height))
    }

    /// The jumbomoji point size for a 1…5 emoji message — the reference app's multipliers on the
    /// body point size, verbatim.
    static func jumbomojiFont(_ count: Int) -> UIFont {
        let base: CGFloat = 17
        let size: CGFloat
        switch count {
        case 1: size = base * 3.5
        case 2: size = base * 3.0
        case 3: size = base * 2.75
        case 4: size = base * 2.5
        default: size = base * 2.25   // 5 is the maximum that still counts as jumbomoji
        }
        return .systemFont(ofSize: size)
    }
}
