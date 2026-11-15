import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// What a channel post's story card shows, gathered on the main actor by `PostToStory`.
struct PostStoryContent {
    var channelName: String
    var channelPhoto: UIImage?
    /// The channel's verified seal, already drawn (`VerifiedMark.badge`), or nil for none.
    var badge: UIImage?
    var text: String
    /// A photo post's photo, or a video post's first frame (then used for the background only).
    var picture: UIImage?
    /// A video post's clip shape, width over height. Nil for a photo or a text post.
    var videoAspect: CGFloat?
    /// A video post shown as a still: its poster with a play mark in the media (v2, the editor card).
    var playMark: Bool = false
    /// An album post's pictures (owner 2026-11-15: an album showed only its first photo), at most
    /// four, in order, each already downscaled to about its drawn size. Two or more draw a mosaic;
    /// `picture` is then the first, for the background.
    var album: [UIImage] = []
    /// Per album picture: a video's poster, which gets a small play mark.
    var albumVideo: [Bool] = []
    /// Album items beyond the four drawn: "+N" on the last tile. 0 = none.
    var albumExtra: Int = 0
}

/// ⛔ "REPOST TO STORY" DRAWN AS A STORY — owner 2026-11-15, his approved mockups. RENDERED MEDIA,
/// never a live reference, so every viewer on every build sees the same card:
///
///   • the background: the post's picture filling the frame, heavily blurred, darkened by 30%; a
///     text post gets a calm two-colour diagonal (#2b5876 to #4e4376);
///   • the card: 84% of the width, 24pt corners, rgb(24,24,28) at 94%, a soft shadow. Header (the
///     channel's photo as a rounded square, its name, the seal), the media, then the words (six
///     lines with "…"; a text post's are larger, six lines too);
///   • under it a "View post" pill, which the story makes a real link (`StoryPostLink`), and
///     "Shared from <channel>" at the bottom.
///
/// Pixels on a 1080x1920 canvas; the design is in points, times 3.
enum PostStoryCard {
    static let canvas = CGSize(width: 1080, height: 1920)
    private static let k: CGFloat = 3

    static let cardCorner: CGFloat = 24 * 3
    static let mediaCorner: CGFloat = 12 * 3
    /// The top of the "Shared from <channel>" line: 130pt above the bottom, clear of the story
    /// viewer's own chrome there. The card block always ends above it (`layout`).
    static let sharedTop: CGFloat = 1920 - 130 * 3

    struct Layout {
        var card: CGRect
        var avatar: CGRect
        var media: CGRect?
        var text: CGRect?
        var textFont: UIFont
        var pill: CGRect
    }

    /// The card's shape for this content. For a video the clip is later placed in `media`.
    static func layout(_ c: PostStoryContent) -> Layout {
        let cardW = (canvas.width * 0.84).rounded()
        let pad = 16 * k
        let headerH = 30 * k
        let gap = 12 * k
        let innerW = cardW - 2 * pad
        var aspect: CGFloat? = c.videoAspect
        // An album draws its mosaic: the media rectangle takes the mosaic's own shape.
        if let mo = mosaic(c) { aspect = mo.size.width / mo.size.height }
        if aspect == nil, let p = c.picture, p.size.width > 0, p.size.height > 0 {
            aspect = p.size.width / p.size.height
        }
        let hasMedia = (aspect ?? 0) > 0
        let font = UIFont.systemFont(ofSize: (hasMedia ? 17 : 22) * k, weight: .regular)
        let words = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Six lines at most for every post, the approved mockup's limit; the last ends with "…".
        let textH = words.isEmpty ? 0 : textHeight(words, font: font, width: innerW, maxLines: 6)

        let pillFont = UIFont.systemFont(ofSize: 16 * k, weight: .semibold)
        let labelW = ceil(("View post" as NSString).size(withAttributes: [.font: pillFont]).width)
        let pillH = 40 * k
        let pillW = 20 * k + labelW + 6 * k + 7 * k + 18 * k
        let pillGap = 16 * k

        // The card and its pill end above "Shared from" (`sharedTop`), which sits clear of the
        // viewer's bottom chrome; the card also stays within ~62% of the height. Media gives way first.
        let topMin = 70 * k
        let blockBottomMax = sharedTop - 20 * k
        let maxCardH = min(canvas.height * 0.62, blockBottomMax - topMin - pillGap - pillH)
        var fixed = pad + headerH + pad
        if textH > 0 { fixed += gap + textH }
        var mediaSize: CGSize?
        if hasMedia, let a = aspect {
            var w = innerW
            var h = w / a
            let room = max(canvas.height * 0.2, maxCardH - fixed - gap)
            if h > room { h = room; w = h * a }
            mediaSize = CGSize(width: w.rounded(), height: h.rounded())
        }
        let cardH = fixed + (mediaSize.map { gap + $0.height } ?? 0)

        // The card and its pill as one block, a little above the middle, never past `blockBottomMax`.
        let blockH = cardH + pillGap + pillH
        let centred = ((canvas.height - blockH) / 2 - 12 * k).rounded()
        let top = max(topMin, min(centred, (blockBottomMax - blockH).rounded()))
        let card = CGRect(x: ((canvas.width - cardW) / 2).rounded(), y: top, width: cardW, height: cardH)
        let avatar = CGRect(x: card.minX + pad, y: card.minY + pad, width: headerH, height: headerH)
        var y = avatar.maxY + gap
        var media: CGRect?
        if let s = mediaSize {
            // Even pixel edges, so the clip's rectangle and the card's hole agree exactly.
            let m = CGRect(x: (card.minX + (cardW - s.width) / 2).rounded(), y: y.rounded(),
                           width: s.width, height: s.height)
            media = m
            y = m.maxY + gap
        }
        let text = textH > 0 ? CGRect(x: card.minX + pad, y: y, width: innerW, height: textH) : nil
        let pill = CGRect(x: ((canvas.width - pillW) / 2).rounded(), y: card.maxY + pillGap,
                          width: pillW.rounded(), height: pillH)
        return Layout(card: card, avatar: avatar, media: media, text: text, textFont: font, pill: pill)
    }

    /// The "View post" pill as a Link tap target (`StoryTapTarget`), a little taller than drawn so
    /// it is easy to hit.
    static func tapTarget(_ l: Layout, url: String) -> StoryTapTarget {
        StoryTapTarget(x: Double(l.pill.midX / canvas.width), y: Double(l.pill.midY / canvas.height),
                       w: Double((l.pill.width + 24) / canvas.width),
                       h: Double((l.pill.height * 1.4) / canvas.height),
                       rotation: 0, url: url, aspect: Double(canvas.width / canvas.height))
    }

    // MARK: Drawing

    /// The whole story frame. `drawMedia` false leaves the media rectangle black for the clip that
    /// `PostStoryVideo` puts there.
    static func render(_ c: PostStoryContent, _ l: Layout, drawMedia: Bool) -> UIImage {
        let full = CGRect(origin: .zero, size: canvas)
        let blurred = c.picture.flatMap { backdrop($0) }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: canvas, format: fmt).image { ctx in
            let cg = ctx.cgContext

            // Background.
            if let blurred {
                cg.saveGState()
                cg.clip(to: full)
                drawFill(blurred, in: full)
                cg.restoreGState()
                UIColor.black.withAlphaComponent(0.3).setFill()
                cg.fill(full)
            } else {
                let colours = [UIColor(red: 0x2b / 255.0, green: 0x58 / 255.0, blue: 0x76 / 255.0, alpha: 1).cgColor,
                               UIColor(red: 0x4e / 255.0, green: 0x43 / 255.0, blue: 0x76 / 255.0, alpha: 1).cgColor]
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colours as CFArray,
                                      locations: [0, 1]) {
                    cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: canvas.width, y: canvas.height), options: [])
                }
            }

            // The card, with a soft shadow.
            let cardPath = UIBezierPath(roundedRect: l.card, cornerRadius: cardCorner)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 10 * k), blur: 30 * k,
                         color: UIColor.black.withAlphaComponent(0.35).cgColor)
            UIColor(red: 24 / 255.0, green: 24 / 255.0, blue: 28 / 255.0, alpha: 0.94).setFill()
            cardPath.fill()
            cg.restoreGState()

            drawHeader(c, l, cg: cg)

            if let m = l.media {
                let path = UIBezierPath(roundedRect: m, cornerRadius: mediaCorner)
                cg.saveGState()
                path.addClip()
                if drawMedia, let p = c.picture {
                    drawFill(p, in: m)
                } else {
                    UIColor.black.setFill()
                    cg.fill(m)
                }
                cg.restoreGState()
            }

            if let t = l.text {
                let words = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
                (words as NSString).draw(with: t.insetBy(dx: 0, dy: -1),
                                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                         attributes: textAttributes(l.textFont), context: nil)
            }

            drawPill(l.pill, cg: cg)

            // "Shared from <channel>", small, at the bottom.
            let sharedFont = UIFont.systemFont(ofSize: 13 * k, weight: .regular)
            let sharedAttrs: [NSAttributedString.Key: Any] = [
                .font: sharedFont, .foregroundColor: UIColor.white.withAlphaComponent(0.72),
                .paragraphStyle: centred()]
            let shared = "Shared from \(c.channelName.isEmpty ? "a channel" : c.channelName)"
            let sharedH = ceil(sharedFont.lineHeight)
            (shared as NSString).draw(with: CGRect(x: 40 * k / 2, y: sharedTop,
                                                   width: canvas.width - 40 * k, height: sharedH + 2),
                                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                      attributes: sharedAttrs, context: nil)
        }
    }

    private static func drawHeader(_ c: PostStoryContent, _ l: Layout, cg: CGContext, ink: UIColor = .white) {
        let a = l.avatar
        let square = UIBezierPath(roundedRect: a, cornerRadius: a.width * 0.3)
        cg.saveGState()
        square.addClip()
        if let photo = c.channelPhoto, photo.size.width > 0, photo.size.height > 0 {
            drawFill(photo, in: a)
        } else {
            UIColor(white: 0.32, alpha: 1).setFill()
            cg.fill(a)
            let letter = String(c.channelName.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 15 * k, weight: .semibold), .foregroundColor: UIColor.white]
            let size = (letter as NSString).size(withAttributes: attrs)
            (letter as NSString).draw(at: CGPoint(x: a.midX - size.width / 2, y: a.midY - size.height / 2),
                                      withAttributes: attrs)
        }
        cg.restoreGState()

        let nameFont = UIFont.systemFont(ofSize: 16 * k, weight: .semibold)
        let badgeSide: CGFloat = 16 * k
        let gap: CGFloat = 4 * k
        let x = a.maxX + 10 * k
        let maxW = l.card.maxX - 16 * k - x - (c.badge != nil ? badgeSide + gap : 0)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: ink,
                                                    .paragraphStyle: style]
        let name = c.channelName.isEmpty ? "Channel" : c.channelName
        let nameW = min(maxW, ceil((name as NSString).size(withAttributes: attrs).width))
        let nameH = ceil(nameFont.lineHeight)
        (name as NSString).draw(with: CGRect(x: x, y: a.midY - nameH / 2, width: max(0, maxW), height: nameH),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: attrs, context: nil)
        if let badge = c.badge {
            badge.draw(in: CGRect(x: x + nameW + gap, y: a.midY - badgeSide / 2, width: badgeSide, height: badgeSide))
        }
    }

    private static func drawPill(_ p: CGRect, cg: CGContext, fill: UIColor = UIColor.white.withAlphaComponent(0.16),
                                 ink: UIColor = .white) {
        fill.setFill()
        UIBezierPath(roundedRect: p, cornerRadius: p.height / 2).fill()
        let font = UIFont.systemFont(ofSize: 16 * k, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        let label = "View post" as NSString
        let size = label.size(withAttributes: attrs)
        let x = p.minX + 20 * k
        label.draw(at: CGPoint(x: x, y: p.midY - size.height / 2), withAttributes: attrs)
        // The chevron, drawn as two strokes (no symbol font off the main thread).
        let cx = x + ceil(size.width) + 6 * k
        let h: CGFloat = 11 * k
        let w: CGFloat = 6 * k
        let chevron = UIBezierPath()
        chevron.move(to: CGPoint(x: cx, y: p.midY - h / 2))
        chevron.addLine(to: CGPoint(x: cx + w, y: p.midY))
        chevron.addLine(to: CGPoint(x: cx, y: p.midY + h / 2))
        chevron.lineWidth = 2.2 * k
        chevron.lineCapStyle = .round
        chevron.lineJoinStyle = .round
        ink.setStroke()
        chevron.stroke()
    }

    // MARK: v2: the editor's background and the card as a sticker

    /// ⛔ V2 (owner 2026-11-15, after testing v1): the post opens in the story EDITOR, as the
    /// reference app does. The photo is this background (the blurred, darkened post media filling
    /// 9:16, or the text post's gradient); the card is one sticker on it (`cardSticker`) the person
    /// can move, pinch and turn, then add their own text, drawing and stickers.
    static func background(_ c: PostStoryContent) -> UIImage {
        let full = CGRect(origin: .zero, size: canvas)
        let blurred = c.picture.flatMap { backdrop($0) }
        let dim = blurred.map { backdropDim($0) } ?? 0.3
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: canvas, format: fmt).image { ctx in
            let cg = ctx.cgContext
            if let blurred {
                cg.saveGState()
                cg.clip(to: full)
                drawFill(blurred, in: full)
                cg.restoreGState()
                UIColor.black.withAlphaComponent(dim).setFill()
                cg.fill(full)
            } else {
                let colours = [UIColor(red: 0x2b / 255.0, green: 0x58 / 255.0, blue: 0x76 / 255.0, alpha: 1).cgColor,
                               UIColor(red: 0x4e / 255.0, green: 0x43 / 255.0, blue: 0x76 / 255.0, alpha: 1).cgColor]
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colours as CFArray,
                                      locations: [0, 1]) {
                    cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: canvas.width, y: canvas.height), options: [])
                }
            }
        }
    }

    struct CardSticker {
        let image: UIImage
        /// The card's width over the picture's width (the picture has a margin for the shadow), so
        /// the editor can size the sticker by the card itself.
        let cardShare: CGFloat
    }

    /// The card on transparency: header, media (a video's poster with a play mark), up to six lines.
    /// `light` is the day card (white, dark words); otherwise the night card of v1. Pixels at the
    /// 1080-wide story scale. The "View post" pill and "Shared from" are the viewer's, drawn live.
    static func cardSticker(_ c: PostStoryContent, light: Bool) -> CardSticker {
        let l = layout(c)
        let bounds = l.card
        let margin = 24 * k
        let size = CGSize(width: (bounds.width + 2 * margin).rounded(.up),
                          height: (bounds.height + 2 * margin).rounded(.up))
        let ink = light ? UIColor(red: 20 / 255.0, green: 20 / 255.0, blue: 24 / 255.0, alpha: 1) : UIColor.white
        let fmt = UIGraphicsImageRendererFormat()
        // TWICE the story pixels: the editor bakes stickers into a frame up to 1320 wide
        // (`StoryPhoto.wordsCanvasWidth`) and the card may be pinched bigger, so a 1x card would be
        // stretched there. The media inside is drawn from the full-resolution picture.
        fmt.scale = 2
        fmt.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let cg = ctx.cgContext
            cg.translateBy(x: margin - bounds.minX, y: margin - bounds.minY)

            let cardPath = UIBezierPath(roundedRect: l.card, cornerRadius: cardCorner)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 6 * k), blur: 16 * k,
                         color: UIColor.black.withAlphaComponent(light ? 0.22 : 0.35).cgColor)
            (light ? UIColor(white: 1, alpha: 0.98)
                   : UIColor(red: 24 / 255.0, green: 24 / 255.0, blue: 28 / 255.0, alpha: 0.96)).setFill()
            cardPath.fill()
            cg.restoreGState()

            drawHeader(c, l, cg: cg, ink: ink)

            if let m = l.media {
                cg.saveGState()
                UIBezierPath(roundedRect: m, cornerRadius: mediaCorner).addClip()
                if mosaic(c) == nil {
                    if let p = c.picture { drawFill(p, in: m) } else { UIColor.black.setFill(); cg.fill(m) }
                }
                cg.restoreGState()
                if let mo = mosaic(c) { drawMosaic(c, mo, in: m, cg: cg) } else if c.playMark { drawPlayMark(in: m) }
            }

            if let t = l.text {
                let words = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
                var attrs = textAttributes(l.textFont)
                attrs[.foregroundColor] = light ? ink.withAlphaComponent(0.9) : UIColor.white.withAlphaComponent(0.94)
                (words as NSString).draw(with: t.insetBy(dx: 0, dy: -1),
                                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                         attributes: attrs, context: nil)
            }

            // ⛔ NO PILL AND NO "Shared from" IN THE PICTURE ANY MORE (owner 2026-11-15: both looked
            // soft after the story's JPEG). The viewer draws them live under the card for a story
            // whose `post` carries `v: 2` (`StoryPostLink.chromeVersion`).
        }
        return CardSticker(image: image, cardShare: bounds.width / size.width)
    }

    // MARK: Album mosaic

    /// An album's arrangement: the chat album bubble's own solver (`MediaGroupLayout`, the same
    /// shape rules: two side by side, three as one large and two stacked or as strips, four as a
    /// grid, by the pictures' shapes), on the up-to-four pictures drawn. Nil under two.
    static func mosaic(_ c: PostStoryContent) -> MediaGroupLayout.Result? {
        guard c.album.count >= 2 else { return nil }
        let sizes = c.album.map { CGSize(width: max(1, $0.size.width), height: max(1, $0.size.height)) }
        let r = MediaGroupLayout.solve(itemSizes: sizes, maxSize: CGSize(width: 300, height: 300))
        return r.size.width > 1 && r.size.height > 1 && !r.tiles.isEmpty ? r : nil
    }

    /// The mosaic in `m`: small gaps (the solver's, scaled), only the outer corners rounded, a small
    /// play mark on a video's poster, "+N" over the last tile when the album has more.
    private static func drawMosaic(_ c: PostStoryContent, _ mo: MediaGroupLayout.Result, in m: CGRect, cg: CGContext) {
        let sx = m.width / mo.size.width, sy = m.height / mo.size.height
        for t in mo.tiles where t.index < c.album.count {
            let r = CGRect(x: m.minX + t.rect.minX * sx, y: m.minY + t.rect.minY * sy,
                           width: t.rect.width * sx, height: t.rect.height * sy)
            var corners: UIRectCorner = []
            if t.edges.contains(.top) && t.edges.contains(.left) { corners.insert(.topLeft) }
            if t.edges.contains(.top) && t.edges.contains(.right) { corners.insert(.topRight) }
            if t.edges.contains(.bottom) && t.edges.contains(.left) { corners.insert(.bottomLeft) }
            if t.edges.contains(.bottom) && t.edges.contains(.right) { corners.insert(.bottomRight) }
            let path = UIBezierPath(roundedRect: r, byRoundingCorners: corners,
                                    cornerRadii: CGSize(width: mediaCorner, height: mediaCorner))
            cg.saveGState()
            path.addClip()
            drawFill(c.album[t.index], in: r)
            let last = t.index == c.album.count - 1
            if last && c.albumExtra > 0 {
                UIColor.black.withAlphaComponent(0.45).setFill()
                cg.fill(r)
            }
            cg.restoreGState()
            if last && c.albumExtra > 0 {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 28 * k, weight: .semibold), .foregroundColor: UIColor.white]
                let s = "+\(c.albumExtra)" as NSString
                let size = s.size(withAttributes: attrs)
                s.draw(at: CGPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2), withAttributes: attrs)
            } else if t.index < c.albumVideo.count, c.albumVideo[t.index] {
                drawPlayMark(in: r, largest: 30 * k)
            }
        }
    }

    /// A picture at most `maxPixels` on its long side, drawn once at that size, so a mosaic of
    /// camera photos does not hold four full-size bitmaps. Smaller pictures come back as they are.
    static func downscaled(_ image: UIImage, maxPixels: CGFloat) -> UIImage {
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let long = max(px.width, px.height)
        guard long > maxPixels, long > 0 else { return image }
        let s = maxPixels / long
        let size = CGSize(width: (px.width * s).rounded(), height: (px.height * s).rounded())
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// A round play mark in the middle of a video post's poster.
    private static func drawPlayMark(in m: CGRect, largest: CGFloat = 48 * 3) {
        let d = min(largest, min(m.width, m.height) * 0.4)
        let circle = CGRect(x: m.midX - d / 2, y: m.midY - d / 2, width: d, height: d)
        UIColor.black.withAlphaComponent(0.45).setFill()
        UIBezierPath(ovalIn: circle).fill()
        let t = d * 0.36
        let tri = UIBezierPath()
        tri.move(to: CGPoint(x: circle.midX - t * 0.4, y: circle.midY - t / 2))
        tri.addLine(to: CGPoint(x: circle.midX + t * 0.6, y: circle.midY))
        tri.addLine(to: CGPoint(x: circle.midX - t * 0.4, y: circle.midY + t / 2))
        tri.close()
        UIColor.white.setFill()
        tri.fill()
    }

    // MARK: Helpers

    private static func centred() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = .byTruncatingTail
        return p
    }

    private static func lineGap(_ font: UIFont) -> CGFloat { (font.pointSize * 0.18).rounded() }

    private static func textAttributes(_ font: UIFont) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = lineGap(font)
        return [.font: font, .foregroundColor: UIColor.white.withAlphaComponent(0.94), .paragraphStyle: p]
    }

    /// The words' height, at most `maxLines` lines (the draw then ends the last one with "…").
    private static func textHeight(_ text: String, font: UIFont, width: CGFloat, maxLines: Int) -> CGFloat {
        let natural = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin],
                                                      attributes: textAttributes(font), context: nil).height
        let cap = (font.lineHeight + lineGap(font)) * CGFloat(maxLines)
        return ceil(min(natural, cap))
    }

    /// Aspect-fill into `r` (the caller clips).
    private static func drawFill(_ image: UIImage, in r: CGRect) {
        let s = max(r.width / max(1, image.size.width), r.height / max(1, image.size.height))
        let w = image.size.width * s, h = image.size.height * s
        image.draw(in: CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h))
    }

    /// ⛔ HOW DARK THE BLURRED BACKGROUND IS MADE, so the words drawn straight on it stay readable.
    /// "Shared from <channel>" (white at 0.9, under the pill, in BOTH cards) sits on this background,
    /// not on the card. At the old fixed 0.3, a bright post (a white document, snow) left the ground
    /// at about #B3B3B3 and that line at about 2:1. So the dim follows the backdrop's mean luma `Y`
    /// (0...255): enough to bring it down to about 130, which keeps the line above 3:1 (about 3.4:1
    /// at 130), never less than the old 0.3, never more than 0.5. An ordinary or dark photo keeps 0.3.
    private static func backdropDim(_ image: UIImage) -> CGFloat {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return 0.3 }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0.3 }
        var sum: Double = 0
        var i = 0
        while i < px.count {
            sum += 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
            i += 4
        }
        let y = sum / Double(w * h)
        guard y > 1 else { return 0.3 }
        return min(0.5, max(0.3, CGFloat(1 - 130 / y)))
    }

    /// The picture, small and heavily blurred: drawn at an eighth of the canvas and blurred there,
    /// which is the same look as a huge blur at full size for a fraction of the work.
    private static func backdrop(_ image: UIImage) -> UIImage? {
        let small = CGSize(width: canvas.width / 8, height: canvas.height / 8)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let tiny = UIGraphicsImageRenderer(size: small, format: fmt).image { _ in
            drawFill(image, in: CGRect(origin: .zero, size: small))
        }
        guard let cg = tiny.cgImage else { return tiny }
        let ci = CIImage(cgImage: cg)
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = ci.clampedToExtent()
        blur.radius = 9
        guard let out = blur.outputImage?.cropped(to: ci.extent),
              let done = CIContext().createCGImage(out, from: ci.extent) else { return tiny }
        return UIImage(cgImage: done)
    }
}

/// ⛔ A VIDEO POST'S STORY: the post's clip playing inside the card. One pass through Core Image per
/// frame: the clip filled into the card's media rectangle, its corners rounded by a mask, over the
/// baked background and card (`PostStoryCard.render` with the media left black). Written by the
/// story encoder's own writer (`StoryVideoEncoder.write`: HEVC where there is one, the clip's frame
/// rate, the story bitrate, audio kept), so the 1080x1920 result is posted as it is by the normal
/// pipeline (`prepareStory` copies an already story-shaped file instead of encoding it again).
enum PostStoryVideo {
    static func render(source: URL, still: UIImage, media: CGRect, corner: CGFloat,
                       maxSeconds: Double, progress: (@Sendable (Double) -> Void)? = nil) async -> URL? {
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform),
              let duration = try? await asset.load(.duration), duration.seconds > 0.05,
              let stillCG = still.cgImage else { return nil }
        let d = natural.applying(transform)
        let shown = CGSize(width: abs(d.width), height: abs(d.height))
        guard shown.width > 1, shown.height > 1 else { return nil }

        let canvas = PostStoryCard.canvas
        let full = CGRect(origin: .zero, size: canvas)
        let baked = CIImage(cgImage: stillCG)
        // A `let`, not a `var`: the frame handler below runs concurrently and may only read it.
        let under = abs(baked.extent.width - canvas.width) > 0.5 || abs(baked.extent.height - canvas.height) > 0.5
            ? baked.transformed(by: CGAffineTransform(scaleX: canvas.width / baked.extent.width,
                                                      y: canvas.height / baked.extent.height))
            : baked
        // Core Image counts from the bottom-left; the layout from the top-left.
        let hole = CGRect(x: media.minX, y: canvas.height - media.maxY, width: media.width, height: media.height)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        let maskImage = UIGraphicsImageRenderer(size: canvas, format: fmt).image { _ in
            UIColor.white.setFill()
            UIBezierPath(roundedRect: media, cornerRadius: corner).fill()
        }
        guard let maskCG = maskImage.cgImage else { return nil }
        let mask = CIImage(cgImage: maskCG)
        let fps = await StoryVideoEncoder.frameRate(of: track)

        let comp: AVMutableVideoComposition
        do {
            comp = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
                var f = request.sourceImage
                // Some OS versions hand the frame over already rotated and some do not; the size
                // says which (the same test `StoryVideoEncoder.encode` uses). iOS 26 hands it over rotated.
                let ext = f.extent.size
                let alreadyRotated = abs(ext.width - shown.width) < 2 && abs(ext.height - shown.height) < 2
                if !alreadyRotated { f = f.transformed(by: transform) }
                f = f.transformed(by: CGAffineTransform(translationX: -f.extent.minX, y: -f.extent.minY))
                let s = max(hole.width / max(1, f.extent.width), hole.height / max(1, f.extent.height))
                if s < 0.999 {
                    let lz = CIFilter.lanczosScaleTransform()
                    lz.inputImage = f
                    lz.scale = Float(s)
                    lz.aspectRatio = 1
                    f = lz.outputImage ?? f.transformed(by: CGAffineTransform(scaleX: s, y: s))
                } else {
                    f = f.transformed(by: CGAffineTransform(scaleX: s, y: s))
                }
                f = f.transformed(by: CGAffineTransform(translationX: hole.midX - f.extent.midX,
                                                        y: hole.midY - f.extent.midY))
                    .cropped(to: hole)
                let blend = CIFilter.blendWithAlphaMask()
                blend.inputImage = f
                blend.backgroundImage = under
                blend.maskImage = mask
                let out = (blend.outputImage ?? under).cropped(to: full)
                request.finish(with: out, context: nil)
            }
        } catch { return nil }
        comp.renderSize = canvas
        comp.frameDuration = CMTime(seconds: 1 / fps, preferredTimescale: 60_000)
        comp.sourceTrackIDForFrameTiming = track.trackID
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let seconds = min(duration.seconds, maxSeconds)
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600))
        if Task.isCancelled { return nil }
        let out = PostStoryTemp.newURL()
        // Cancellable: leaving the chat or the app stops the reader and the write fails.
        let ok = await StoryVideoEncoder.write(asset: asset, track: track, composition: comp, range: range,
                                               stripAudio: false, size: canvas, fps: fps, to: out,
                                               progress: progress, cancellable: true)
        guard ok, !Task.isCancelled else { PostStoryTemp.remove(out); return nil }
        return out
    }

    /// The finished story's first frame, for the uploading card and the story's cover.
    static func poster(_ url: URL) async -> Data? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = PostStoryCard.canvas
        guard let r = try? await gen.image(at: .zero) else { return nil }
        return UIImage(cgImage: r.image).jpegData(compressionQuality: 0.85)
    }

    /// A clip's first frame and its shape (width over height), for the card's background and layout.
    static func firstFrame(_ url: URL) async -> (image: UIImage?, aspect: CGFloat?) {
        let asset = AVURLAsset(url: url)
        var aspect: CGFloat?
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let natural = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let d = natural.applying(transform)
            if abs(d.height) > 1 { aspect = abs(d.width) / abs(d.height) }
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 2048, height: 2048)   // the card's poster: full quality
        // 0.1 s skips a black first frame; a clip shorter than that has none there, so .zero next.
        var frame = (try? await gen.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)))
            .map { UIImage(cgImage: $0.image) }
        if frame == nil {
            frame = (try? await gen.image(at: .zero)).map { UIImage(cgImage: $0.image) }
        }
        return (frame, aspect)
    }
}

/// The video drafts' mp4 files in the temporary folder, all named `poststory-<uuid>.mp4`.
enum PostStoryTemp {
    static let prefix = "poststory-"

    static func newURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(UUID().uuidString).mp4")
    }

    static func remove(_ url: URL?) {
        guard let url, url.lastPathComponent.hasPrefix(prefix) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// At launch: nothing from an earlier run is still needed (a resumed post uses the outbox's copy).
    static func sweep() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for n in names where n.hasPrefix(prefix) { try? fm.removeItem(at: dir.appendingPathComponent(n)) }
    }
}
