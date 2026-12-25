import Combine
import FirebaseFirestore
import UIKit

// ===== The card bubbles =====
//
// A shared place and a shared contact. Both are static pictures over a plan; neither owns any
// state, and every tap is hit-tested from the plan by the cell.

/// A shared place: the map picture flush to the top and the sides, the label under it.
///
/// ⚠️ IT IS A STILL, NOT AN EMBEDDED MAP, and it goes through the SAME `MapSnapshotCache` the
/// SwiftUI card used. A live map view inside a recycled cell is a renderer per bubble; and sharing
/// the cache means a place that has already been drawn once — including by the old path — costs
/// nothing to draw again.
final class LocationBubbleView: UIView {
    private let map = UIImageView()
    private let pin = UIImageView()
    private let label = UILabel()
    private let chevron = UIImageView()
    private let button = UIView()
    private let buttonLabel = UILabel()
    /// Live location: the sharer's photo in a white ring on the map, a green ring breathing out of it.
    private let avatar = UIImageView()
    private let pulse = CAShapeLayer()
    private var avatarURL: String?
    private var renderedKey: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        map.contentMode = .scaleAspectFill
        map.clipsToBounds = true
        map.backgroundColor = .secondarySystemFill
        addSubview(map)
        pin.contentMode = .scaleAspectFit
        addSubview(pin)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        chevron.contentMode = .scaleAspectFit
        addSubview(chevron)
        button.layer.cornerCurve = .continuous
        addSubview(button)
        pulse.fillColor = UIColor(red: 0x34/255, green: 0xC7/255, blue: 0x59/255, alpha: 1).cgColor
        layer.addSublayer(pulse)
        avatar.contentMode = .scaleAspectFill
        avatar.clipsToBounds = true
        avatar.layer.borderColor = UIColor.white.cgColor
        avatar.layer.borderWidth = 3
        avatar.backgroundColor = .systemGray4
        addSubview(avatar)
        buttonLabel.textAlignment = .center
        addSubview(buttonLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyAvatar(_ l: BubbleBody.LocationBody, map: CGRect) {
        guard let live = l.live else {
            avatar.isHidden = true; pulse.isHidden = true; pulse.removeAllAnimations(); return
        }
        let s: CGFloat = 44
        let r = CGRect(x: map.midX - s / 2, y: map.midY - s / 2, width: s, height: s)
        avatar.isHidden = false
        avatar.frame = r
        avatar.layer.cornerRadius = s / 2
        pulse.isHidden = !live
        pulse.frame = r
        pulse.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: r.size)).cgPath
        if live, pulse.animation(forKey: "breathe") == nil {
            let scale = CABasicAnimation(keyPath: "transform.scale"); scale.fromValue = 1; scale.toValue = 1.6
            let fade = CABasicAnimation(keyPath: "opacity"); fade.fromValue = 0.5; fade.toValue = 0
            let g = CAAnimationGroup(); g.animations = [scale, fade]; g.duration = 1.6; g.repeatCount = .infinity
            // Audit 2026-11-26 (A17): kept on the layer. iOS strips a removable animation when the app
            // goes to the background, and nothing re-added it, so a live share looked ended. The
            // model values never change, and the non-live paths still remove it.
            g.isRemovedOnCompletion = false
            pulse.add(g, forKey: "breathe")
        } else if !live {
            pulse.removeAllAnimations()
        }
        guard avatarURL != l.photo else { return }
        avatarURL = l.photo
        avatar.image = nil
        guard let url = l.photo, !url.isEmpty else { return }
        if let hit = ProfilePhotoLoader.shared.cachedAvatar(url) { avatar.image = hit; return }
        Task { @MainActor [weak self] in
            let img = await ProfilePhotoLoader.shared.avatar(url)
            guard let self, self.avatarURL == url else { return }
            self.avatar.image = img
        }
    }

    func configure(_ l: BubbleBody.LocationBody, plan: LocationPlan, tint: UIColor, dark: Bool, glass: Bool = false, flat: Bool = false) {
        map.layer.cornerRadius = flat ? BubbleMetrics.bigCorner : 0
        map.frame = plan.map
        label.frame = plan.label
        label.attributedText = plan.labelAttr
        pin.frame = plan.pin
        if l.live != nil {
            pin.image = nil   // live location: no dot (owner 2026-11-13)
        } else {
            pin.contentMode = .scaleAspectFit
            // Palette, so the pin is a RED head on a light disc rather than one flat colour.
            pin.image = UIImage(systemName: "mappin.circle.fill", withConfiguration:
                UIImage.SymbolConfiguration(pointSize: 22)
                    .applying(UIImage.SymbolConfiguration(paletteColors: [.systemRed, tint])))
        }
        applyAvatar(l, map: plan.map)
        chevron.frame = plan.chevron
        chevron.image = UIImage(systemName: "chevron.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        chevron.tintColor = tint.withAlphaComponent(0.7)
        if let r = plan.button, let attr = plan.buttonAttr {
            button.isHidden = false; buttonLabel.isHidden = false
            button.frame = r
            button.layer.cornerRadius = r.height / 2
            button.backgroundColor = glass ? .clear : tint.withAlphaComponent(0.1)
            PlainGlass.set(glass ? .neutral : nil, on: button)
            buttonLabel.frame = r
            buttonLabel.attributedText = attr
        } else {
            button.isHidden = true; buttonLabel.isHidden = true
        }

        let key = MapSnapshotCache.key(lat: l.lat, lon: l.lon, size: plan.map.size, dark: dark)
        if let hit = MapSnapshotCache.cached(key) {
            renderedKey = key
            map.image = hit
            return
        }
        guard renderedKey != key else { return }   // already asked for this one
        renderedKey = key
        map.image = nil
        MapSnapshotCache.render(lat: l.lat, lon: l.lon, size: plan.map.size, dark: dark,
                                key: key) { [weak self] image in
            // The view may have been recycled onto another place while the snapshotter worked.
            guard let self, self.renderedKey == key, let image else { return }
            self.map.image = image
            self.map.alpha = 0
            UIView.animate(withDuration: 0.2) { self.map.alpha = 1 }
        }
    }

    func prepareForReuse() {
        renderedKey = nil
        map.image = nil
    }
}

// ── The OG card inside a text bubble ──

/// ⛔ A QUOTE STILL LOADING SHOWS SKELETONS, NOT WORDS (owner 2026-11-10: "fix this loading, give
/// skeletons, posts appear after, don't show loading text"). The builder hands the layout this
/// two-line stand-in so the card keeps the size of a short quote; the view draws grey bars over the
/// title and text rects instead of printing it.
enum QuoteSkeleton {
    static let title = "Channel post"
    static let desc = "Loading\nLoading"
    static func isLoading(_ p: BubbleBody.LinkPreview) -> Bool {
        p.url.hasPrefix("fariin-quote://") && p.title == title && p.desc == desc
    }
}

final class LinkPreviewBubbleView: UIView {
    private let backing = UIView()
    /// The loading quote's bars: photo, name, two lines of text (`QuoteSkeleton`).
    private let skeletonBars = (0..<4).map { _ in UIView() }
    private let hero = RowImageView(frame: .zero)
    /// A quoted album's pictures (owner 2026-11-08): the hero's rect and corners, clipped as one,
    /// with up to 4 tiles inside it (`LinkPreviewPlan.heroTiles`).
    private let albumBox = UIView()
    private let albumTiles = (0..<4).map { _ in RowImageView(frame: .zero) }
    /// A quoted video post's play glyph over its poster, and its length (2026-11-21).
    private var usesGlass = false
    private let videoPlay = UIImageView()
    private let videoPill = UIView()
    private let videoLength = UILabel()
    private let avatar = RowAvatarView()
    private let title = UILabel()
    private let subtitle = UILabel()
    private let host = UILabel()
    private let divider = UIView()
    private let button = UIView()
    private let buttonLabel = UILabel()
    // A call card's circle and glyph (inside the card) and its Join button (under the words, so
    // on this view itself — `backing` clips to the card).
    private let glyphCircle = UIView()
    private let glyphIcon = UIImageView()
    /// A quoted or linked poll post's bars, chart square and live line (owner 2026-11-14).
    private let quotedPoll = QuotedPollView()
    /// A quoted song or playlist's cover with its play glyph, and the line under its name
    /// (owner 2026-11-21, design "QA").
    private let musicCover = QuotedMusicCoverView()
    private let musicLine = UILabel()
    /// A channel quote of an article with words or photos added: the compact cover-colour card
    /// (owner 2026-12-01, mockup steps 16-17).
    private let articleCompact = ArticleCompactCardView()
    private let joinButton = UIView()
    private let joinLabel = UILabel()
    /// ⛔ A STORY CARD'S PICTURE IS THE STORY'S DOOR (owner, 2026-10-11: View Story "is open like
    /// pop", and the pull-down did not go back to the card). The reference app opens the story out
    /// of the card's own image and, at the close, finds that image again where it is now and lands
    /// on it, hiding it while the story is up. The picture registers under this key in the story
    /// scope, which is all `StoryDoor` needs to fly out of it, hide it, and land back on it.
    /// Empty for every other kind of card.
    private(set) var flightKey = ""
    private var visibilityToken: AnyCancellable?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // The published value, not a re-read of the property: see the note on `MediaBubbleView`'s
        // own sink for the one-step-behind blank that re-reading caused.
        visibilityToken = MediaSourceVisibility.shared.hiddenIdPublisher
            .removeDuplicates()
            .sink { [weak self] id in self?.applyVisibility(hiddenId: id) }
        glyphCircle.layer.cornerCurve = .circular
        glyphIcon.contentMode = .center
        joinButton.layer.cornerRadius = 10
        joinButton.layer.cornerCurve = .continuous
        joinLabel.textAlignment = .center
        addSubview(joinButton)
        addSubview(joinLabel)
        backing.layer.cornerRadius = 12
        backing.layer.cornerCurve = .continuous
        backing.clipsToBounds = true
        addSubview(backing)
        hero.contentMode = .scaleAspectFill
        backing.addSubview(hero)
        albumBox.layer.cornerRadius = 14
        albumBox.layer.cornerCurve = .continuous
        albumBox.clipsToBounds = true
        albumBox.isHidden = true
        for t in albumTiles {
            t.contentMode = .scaleAspectFill
            t.clipsToBounds = true
            albumBox.addSubview(t)
        }
        backing.addSubview(albumBox)
        videoPlay.contentMode = .scaleAspectFit
        videoPlay.layer.shadowColor = UIColor.black.cgColor
        videoPlay.layer.shadowOpacity = 0.4
        videoPlay.layer.shadowRadius = 3
        videoPlay.layer.shadowOffset = .zero
        videoPlay.isHidden = true
        videoPill.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        videoPill.isHidden = true
        videoLength.textAlignment = .center
        videoLength.isHidden = true
        backing.addSubview(videoPlay)
        backing.addSubview(videoPill)
        backing.addSubview(videoLength)
        backing.addSubview(avatar)
        for l in [title, subtitle, host] {
            l.numberOfLines = 2
            l.lineBreakMode = .byTruncatingTail
            backing.addSubview(l)
        }
        host.numberOfLines = 1
        backing.addSubview(divider)
        backing.addSubview(button)
        buttonLabel.textAlignment = .center
        backing.addSubview(buttonLabel)
        backing.addSubview(glyphCircle)
        glyphCircle.addSubview(glyphIcon)
        for b in skeletonBars {
            b.isHidden = true
            b.layer.cornerCurve = .continuous
            backing.addSubview(b)
        }
        quotedPoll.isHidden = true
        backing.addSubview(quotedPoll)
        musicCover.isHidden = true
        backing.addSubview(musicCover)
        musicLine.numberOfLines = 1
        musicLine.lineBreakMode = .byTruncatingTail
        musicLine.isHidden = true
        backing.addSubview(musicLine)
        articleCompact.isHidden = true
        backing.addSubview(articleCompact)
        // Last, so it lies over everything the card draws; it follows the card's size.
        pressDim.alpha = 0
        pressDim.isUserInteractionEnabled = false
        pressDim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backing.addSubview(pressDim)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The play glyph in the middle of a quoted video's poster and its length at the top left, as a
    /// video bubble wears them; hidden for any other card (`rect` nil).
    private func layoutVideoBadge(over rect: CGRect?, length: String?) {
        guard let rect, rect.width >= 24, rect.height >= 24 else {
            videoPlay.isHidden = true; videoPill.isHidden = true; videoLength.isHidden = true
            return
        }
        let side = min(44, (min(rect.width, rect.height) * 0.42).rounded())
        videoPlay.isHidden = false
        videoPlay.frame = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        MediaPlayGlyph.set(videoPlay, glass: usesGlass)
        videoPlay.layer.shadowPath = UIBezierPath(ovalIn: videoPlay.bounds.insetBy(dx: side * 0.04, dy: side * 0.04)).cgPath
        backing.bringSubviewToFront(videoPlay)
        if let length, !length.isEmpty, rect.width >= 60 {
            let attr = NSAttributedString(string: length, attributes: [
                .font: UIFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: UIColor.white])
            let w = ceil(attr.size().width) + 12
            let pill = CGRect(x: rect.minX + 6, y: rect.minY + 6, width: min(w, rect.width - 12), height: 18)
            videoPill.isHidden = false
            videoLength.isHidden = false
            videoPill.frame = pill
            MediaPlayGlyph.stylePill(videoPill, glass: usesGlass)
            videoPill.layer.cornerRadius = pill.height / 2
            videoLength.frame = pill
            videoLength.attributedText = attr
            backing.bringSubviewToFront(videoPill)
            backing.bringSubviewToFront(videoLength)
        } else {
            videoPill.isHidden = true
            videoLength.isHidden = true
        }
    }

    /// A loading quote: the photo, name and text hide and grey bars pulse in their places. `nil` puts
    /// the card back to normal (a reused cell, or the answer landed).
    private func applySkeleton(_ plan: LinkPreviewPlan?, tint: UIColor) {
        guard let plan else {
            for b in skeletonBars where !b.isHidden {
                b.isHidden = true
                b.layer.removeAnimation(forKey: "pulse")
            }
            return
        }
        title.isHidden = true
        subtitle.isHidden = true
        var rects: [(CGRect, CGFloat)] = []   // rect, corner radius
        if let a = plan.avatar, !avatar.isHidden {
            avatar.isHidden = true
            rects.append((a, a.width * 0.3))
        }
        let t = plan.title
        rects.append((CGRect(x: t.minX, y: t.midY - 6, width: max(60, t.width * 0.45), height: 12), 6))
        if let s = plan.subtitle {
            let line = s.height / 2
            rects.append((CGRect(x: s.minX, y: s.minY + line / 2 - 5, width: s.width * 0.9, height: 10), 5))
            rects.append((CGRect(x: s.minX, y: s.minY + line * 1.5 - 5, width: s.width * 0.55, height: 10), 5))
        }
        for (i, b) in skeletonBars.enumerated() {
            guard i < rects.count else { b.isHidden = true; b.layer.removeAnimation(forKey: "pulse"); continue }
            b.frame = rects[i].0
            b.layer.cornerRadius = rects[i].1
            b.backgroundColor = tint.withAlphaComponent(0.12)
            b.isHidden = false
            if b.layer.animation(forKey: "pulse") == nil, !UIAccessibility.isReduceMotionEnabled {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 1; a.toValue = 0.45
                a.duration = 0.8; a.autoreverses = true; a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                a.isRemovedOnCompletion = false   // audit A17: survives backgrounding, as the live ring
                b.layer.add(a, forKey: "pulse")
            }
        }
    }

    /// ⛔ THE CARD ANSWERS THE FINGER — owner 2026-10-15: "when I tap a link preview there is no
    /// animation, it does not feel tappable; add a small one like the reference". The reference
    /// tints the card the moment it is touched and lets the tint go when the finger lifts. Same here:
    /// a tint of the bubble's own accent over the card, on at once, fading out over 0.2s.
    private let pressDim = UIView()
    /// A quoted (or linked) channel post's card, `fariin-quote://` (set in `configure`).
    private(set) var isQuoteCard = false
    /// The quote card also goes down to 0.97 and springs back (owner 2026-11-29: tapping it "does
    /// not feel like a click"), on a real tap only (`setPressed`). Reduce Motion: the tint only.
    /// Only the card's own box (`backing`) scales; nothing reads its frame back for hit tests.
    private static let pressedScale = CGAffineTransform(scaleX: 0.97, y: 0.97)
    /// ⛔ THE ZOOM IS THE TAP'S, NOT THE FINGER'S (owner 2026-11-29, twice: a quick tap showed
    /// nothing, then a long press zoomed the card in and out on top of the hold menu's own zoom).
    /// The finger landing only tints. A real tap (`tapped`) plays the whole press: down over 0.08s,
    /// then the spring back, so it shows even when press and release arrive in the same frame. A
    /// touch the hold menu or a scroll takes over (`tapped == false`) just lets the tint go.
    func setPressed(_ on: Bool, tapped: Bool = false) {
        pressDim.frame = backing.bounds
        let scales = isQuoteCard && !UIAccessibility.isReduceMotionEnabled
        if on {
            pressDim.layer.removeAllAnimations()
            pressDim.alpha = 1
            return
        }
        guard tapped, scales else {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.pressDim.alpha = 0
            }
            return
        }
        backing.layer.removeAllAnimations()
        UIView.performWithoutAnimation { backing.transform = .identity }
        UIView.animate(withDuration: 0.08, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            self.pressDim.alpha = 1
            self.backing.transform = Self.pressedScale
        } completion: { _ in
            UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction]) {
                self.pressDim.alpha = 0
            }
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.6,
                           initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                self.backing.transform = .identity
            }
        }
    }

    func configure(_ p: BubbleBody.LinkPreview, plan: LinkPreviewPlan, tint: UIColor, cid: String,
                   rowId: String = "", glass: Bool = false) {
        usesGlass = glass
        var key = ""
        if case .story = p.shape, plan.hero != nil, !rowId.isEmpty {
            key = MediaOpenRects.key(.storyRow, Self.storySourceId(rowId))
        }
        setFlightKey(key)
        // The call card is rounder than a web preview (owner, 2026-10-07: "make the Kulan Call
        // corners rounded, Apple's rounded corners"): 16pt continuous, the glyph marks the kind.
        backing.layer.cornerRadius = plan.glyph != nil ? 16 : 12
        pressDim.backgroundColor = tint.withAlphaComponent(0.2)
        pressDim.layer.removeAllAnimations()
        pressDim.alpha = 0   // a recycled card never comes back pressed
        if let rect = plan.glyph {
            glyphCircle.isHidden = false
            glyphCircle.frame = rect
            glyphCircle.layer.cornerRadius = rect.width / 2
            glyphCircle.backgroundColor = tint.withAlphaComponent(0.16)
            glyphIcon.frame = glyphCircle.bounds
            glyphIcon.image = UIImage(systemName: "video.fill",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
            glyphIcon.tintColor = tint
        } else {
            glyphCircle.isHidden = true
        }
        if let rect = plan.join, let labelRect = plan.joinLabel, let attr = plan.joinAttr {
            joinButton.isHidden = false; joinLabel.isHidden = false
            joinButton.frame = rect
            joinButton.layer.cornerRadius = rect.height / 2   // a capsule, the way the system's own buttons round now (owner, 2026-10-07)
            // The contact card's button recipe: the bubble's own text colour, faint, so it reads on
            // the blue bubble, a chat colour and the incoming grey alike.
            joinButton.backgroundColor = glass ? .clear : tint.withAlphaComponent(0.12)
            PlainGlass.set(glass ? .neutral : nil, on: joinButton)
            joinLabel.frame = labelRect
            joinLabel.attributedText = attr
        } else {
            joinButton.isHidden = true; joinLabel.isHidden = true
        }

        // A recycled card never comes back pressed, and `frame` is only sound at identity.
        backing.layer.removeAnimation(forKey: "transform")
        backing.transform = .identity
        backing.frame = plan.card
        // A quoted channel post: a soft grey card (owner 2026-11-06: the outline alone "looks like a
        // line only, give it a colour", then "don't use blue"). The bubble's own text tint, faint.
        let quoteCard = p.url.hasPrefix("fariin-quote://")
        isQuoteCard = quoteCard
        backing.backgroundColor = tint.withAlphaComponent(quoteCard ? 0.08 : 0.10)
        // A quote card is as round as the bubble (owner 2026-11-06: "use exactly the rounded the bubble uses").
        if quoteCard { backing.layer.cornerRadius = 18 }
        backing.layer.borderWidth = 0
        backing.layer.borderColor = nil

        // owner 2026-10-18: a group card's photo as it travelled in the message is ENCRYPTED, which
        // the avatar pipeline cannot open; the hero view can. So it sits in the avatar's circle, over
        // the avatar's fallback. A live photo from `GroupLinkDoor` (no `imageEnc`) takes the avatar.
        var groupPhotoRect: CGRect?
        // A channel's card wears the channel's squircle (owner 2026-10-29); its line counts
        // followers, the same test the button's "View Channel" uses.
        let channelCard = GroupDirectory.isChannelLine(p.desc)
        switch p.shape {
        case .group, .groupUnavailable:
            if p.imageEnc != nil, p.imageUrl != nil { groupPhotoRect = plan.avatar }
        default: break
        }
        // A quoted album: its tiles take the single hero's place, in the same rect (owner 2026-11-08).
        let albumTileRects = (quoteCard && groupPhotoRect == nil && plan.hero != nil
                              && plan.heroTiles.count == p.imageUrls.count) ? plan.heroTiles : []
        if let box = plan.hero, !albumTileRects.isEmpty {
            albumBox.isHidden = false
            albumBox.frame = box
            for (i, t) in albumTiles.enumerated() {
                if i < albumTileRects.count {
                    t.isHidden = false
                    t.frame = albumTileRects[i].offsetBy(dx: -box.minX, dy: -box.minY)
                    t.configure(url: p.imageUrls[i], enc: nil, cid: cid, cornerRadius: 0)
                } else {
                    t.isHidden = true
                    t.reset()
                }
            }
        } else {
            albumBox.isHidden = true
            albumTiles.forEach { $0.reset() }
        }
        if let rect = groupPhotoRect {
            hero.isHidden = false
            hero.frame = rect
            hero.clipsToBounds = true
            // `configure` sets the radius (and a continuous curve) from its argument.
            hero.configure(url: p.imageUrl, enc: p.imageEnc, cid: cid, cornerRadius: channelCard ? 0 : rect.width / 2)
            hero.layer.cornerCurve = .circular
            if channelCard {
                let mask = CAShapeLayer()
                mask.path = AvatarShape.cgPath(in: CGRect(origin: .zero, size: rect.size))
                hero.layer.mask = mask
            } else {
                hero.layer.mask = nil
            }
            backing.insertSubview(hero, aboveSubview: avatar)   // over the fallback, under the words
        } else if let rect = plan.hero, albumTileRects.isEmpty {
            hero.isHidden = false
            hero.frame = rect
            hero.layer.mask = nil   // a reused cell may still carry a channel card's squircle
            // A story card's picture sits inside the card with its own corners; an article's runs
            // edge to edge and the card clips it.
            if quoteCard {
                // The post-link card's small picture (owner 2026-11-13, "B"): 9pt, as its mockup.
                hero.layer.cornerRadius = p.postLink ? 9 : 14   // rounder with the card (owner 2026-11-06)
                hero.layer.cornerCurve = .continuous
                hero.clipsToBounds = true
            } else if case .story = p.shape {
                hero.layer.cornerRadius = 8
                hero.layer.cornerCurve = .continuous
                hero.clipsToBounds = true
            } else {
                hero.layer.cornerRadius = 0
            }
            // `smallSync` in the SwiftUI card's terms: a preview picture is small and is read
            // synchronously off disk, so it is there on the first frame instead of a beat late.
            // ⛔ THE RADIUS GOES IN HERE: `configure` sets the layer's corner radius itself (0 by
            // default), so the rounding set above was undone and the quote's picture came out square
            // (owner 2026-11-06, "make the quote image rounded").
            hero.configure(url: p.imageUrl, enc: p.imageEnc, cid: cid, cornerRadius: hero.layer.cornerRadius)
        } else {
            hero.isHidden = true
            hero.reset()
        }
        layoutVideoBadge(over: quoteCard && p.quotedVideo && !p.postLink && albumTileRects.isEmpty
                         && groupPhotoRect == nil ? plan.hero : nil, length: p.videoDuration)

        if let rect = plan.avatar {
            avatar.isHidden = false
            avatar.frame = rect
            avatar.squircle = channelCard || quoteCard
            // No photo: a group's card shows the group glyph, a channel's the megaphone, never a person.
            switch p.shape {
            case .group, .groupUnavailable: avatar.placeholderSymbol = channelCard ? "megaphone.fill" : "person.2.fill"
            default: avatar.placeholderSymbol = quoteCard ? "megaphone.fill" : nil
            }
            // A quote card's photo is the CHANNEL's (`avatarUrl`); its `imageUrl` is the post's picture.
            avatar.configure(name: p.title, photoUrl: quoteCard ? p.avatarUrl : (groupPhotoRect == nil ? p.imageUrl : nil))
        } else {
            avatar.isHidden = true
        }

        title.frame = plan.title
        title.attributedText = plan.titleAttr
        title.isHidden = plan.titleAttr.length == 0

        if let rect = plan.subtitle, let attr = plan.subtitleAttr {
            subtitle.isHidden = false
            // A quoted post shows up to 8 lines, then "…"; beside its picture, 4 (owner 2026-11-07). The
            // layout measures the same.
            // Compact = the picture sits BESIDE the words (a photo post's quote); under them it is 8.
            let besideHero = plan.hero.map { $0.maxX <= rect.minX } ?? false
            subtitle.numberOfLines = quoteCard && !p.postLink ? (besideHero ? 4 : 8) : 2
            // A poll's question: 3 lines in the quote card, 2 in the link card (the layout's caps).
            if let pp = plan.poll { subtitle.numberOfLines = pp.linkCard ? 2 : 3 }
            if plan.music != nil { subtitle.numberOfLines = 1 }   // a song's or a playlist's name
            subtitle.frame = rect
            subtitle.attributedText = attr
        } else {
            subtitle.isHidden = true
        }

        applySkeleton(QuoteSkeleton.isLoading(p) ? plan : nil, tint: tint)

        if let pp = plan.poll, let qp = p.quotedPoll {
            quotedPoll.isHidden = false
            quotedPoll.frame = CGRect(origin: .zero, size: plan.card.size)
            quotedPoll.configure(pp, poll: qp, tint: tint)
        } else if !quotedPoll.isHidden {
            quotedPoll.isHidden = true
            quotedPoll.stop()
        }

        if let mp = plan.music, let qm = p.quotedMusic {
            musicCover.isHidden = false
            musicCover.frame = mp.cover
            musicCover.configure(imageUrl: p.imageUrl, track: qm.track, cid: cid, tint: tint)
            musicLine.isHidden = false
            musicLine.frame = mp.line
            musicLine.attributedText = mp.lineAttr
        } else if !musicCover.isHidden {
            musicCover.isHidden = true
            musicCover.reset()
            musicLine.isHidden = true
        }

        if let rect = plan.host, let attr = plan.hostAttr {
            host.isHidden = false
            host.frame = rect
            host.attributedText = attr
        } else {
            host.isHidden = true
        }

        if let rect = plan.divider {
            divider.isHidden = false
            divider.frame = rect
            divider.backgroundColor = tint.withAlphaComponent(0.12)
        } else {
            divider.isHidden = true
        }

        if let rect = plan.button, let labelRect = plan.buttonLabel, let attr = plan.buttonAttr {
            button.isHidden = false; buttonLabel.isHidden = false
            button.frame = rect
            buttonLabel.frame = labelRect
            buttonLabel.attributedText = attr
        } else {
            button.isHidden = true; buttonLabel.isHidden = true
        }
        if let cp = plan.articleCompact, let rect = plan.article, let a = p.quotedArticle {
            articleCompact.isHidden = false
            articleCompact.frame = rect
            articleCompact.configure(a, plan: cp, source: p.title, sourcePhoto: p.avatarUrl, cid: cid)
        } else if !articleCompact.isHidden {
            articleCompact.isHidden = true
            articleCompact.prepareForReuse()
        }
        applyVisibility(hiddenId: MediaSourceVisibility.shared.hiddenId)
    }

    /// The id the chat hands `StoryDoor.openLink(from:)` for the card in row `rowId`; the door adds
    /// the story scope itself.
    static func storySourceId(_ rowId: String) -> String { "storylink-\(rowId)" }

    /// A recycled cell lets go of the row it drew before, or a flight for that row would land on
    /// whatever message this cell now shows (`MediaOpenRects.releaseView`).
    private func setFlightKey(_ key: String) {
        guard key != flightKey else { return }
        if !flightKey.isEmpty { MediaOpenRects.releaseView(flightKey, ifItIs: hero) }
        flightKey = key
        if !key.isEmpty { register() }
    }

    /// The view, and the picture's own 8pt corner: without a registered radius the flight's cover
    /// and landing take the stories row's 24 (`StoryDoor.sourceRadius`) and land as the wrong shape.
    /// The rectangle beside it is only the radius' carrier; the flight asks the live view.
    private func register() {
        MediaOpenRects.captureView(flightKey, hero)
        MediaOpenRects.capture(flightKey, hero.convert(hero.bounds, to: nil), cornerRadius: 8)
    }

    private func applyVisibility(hiddenId: String?) {
        hero.alpha = (!flightKey.isEmpty && hiddenId == flightKey) ? 0 : 1
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Re-registered on every window change, as the stories row does: a cell scrolled away and
        // back is a different answer to "where is it".
        if window != nil, !flightKey.isEmpty { register() }
    }

    func prepareForReuse() {
        hero.reset()
        albumTiles.forEach { $0.reset() }
        quotedPoll.stop()
        musicCover.reset()
        articleCompact.prepareForReuse()
        setFlightKey("")
        hero.alpha = 1
        backing.layer.removeAnimation(forKey: "transform")
        backing.transform = .identity
    }
}

// ── A song or a playlist inside a quote card ──

/// The 52pt cover of a quoted song or playlist (owner 2026-11-21, design "QA"): the post's preview
/// picture rounded 12 with a white play glyph over a 30% dim, or a music note on a tinted square
/// when there is none. The glyph turns to pause while that song plays: the state is
/// `VoiceNotePlayer`'s, read live, never the model's (the music bubble's rule). Taps are the cell's
/// (`MessageRowView.hitsQuoteMusicPlay`); this view only draws.
final class QuotedMusicCoverView: UIView {
    private let note = UIImageView()
    private let cover = RowImageView(frame: .zero)
    private let dim = UIView()
    private let glyph = UIImageView()
    private var trackId = ""
    private var hasCover = false
    private var playable = false
    private var tint: UIColor = .label
    private var watch: AnyCancellable?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        note.contentMode = .center
        addSubview(note)
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.backgroundColor = .clear
        addSubview(cover)
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        addSubview(dim)
        glyph.contentMode = .center
        addSubview(glyph)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        for v in [note, cover, dim, glyph] { v.frame = bounds }
    }

    func configure(imageUrl: String?, track: MusicTrackRef?, cid: String, tint: UIColor) {
        self.tint = tint
        for v in [note, cover, dim, glyph] { v.frame = bounds }
        backgroundColor = tint.withAlphaComponent(0.14)
        note.image = UIImage(systemName: "music.note",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold))?
            .withRenderingMode(.alwaysTemplate)
        note.tintColor = tint.withAlphaComponent(0.6)
        // The post's picture, else the song's own art when its tags were read on this phone.
        let art = track.flatMap { MusicMetaStore.shared.cover($0.id) }
        if let imageUrl, !imageUrl.isEmpty {
            cover.isHidden = false
            cover.configure(url: imageUrl, enc: nil, cid: cid, cornerRadius: 12)
            hasCover = true
        } else if let art {
            cover.isHidden = false
            cover.configure(url: nil, enc: nil, cid: cid, cornerRadius: 12, placeholder: art)
            hasCover = true
        } else {
            cover.isHidden = true
            cover.reset()
            hasCover = false
        }
        playable = track != nil
        trackId = track?.id ?? ""
        if playable, watch == nil {
            watch = VoiceNotePlayer.shared.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.paint() }
        } else if !playable {
            watch = nil
        }
        paint()
    }

    func reset() {
        watch = nil
        trackId = ""
        playable = false
        cover.reset()
    }

    /// Play, or pause while this song plays (or is being fetched to play).
    private func paint() {
        let p = VoiceNotePlayer.shared
        let on = playable && !trackId.isEmpty && ((p.playing && p.messageId == trackId) || p.loadingId == trackId)
        // No cover and nothing playing: the note is the placeholder (a tap still plays).
        let showGlyph = playable && (hasCover || on)
        note.isHidden = hasCover || showGlyph
        dim.isHidden = !(hasCover && playable)
        glyph.isHidden = !showGlyph
        guard showGlyph else { return }
        glyph.image = UIImage(systemName: on ? "pause.fill" : "play.fill",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))?
            .withRenderingMode(.alwaysTemplate)
        glyph.tintColor = hasCover ? .white : tint
    }
}

// ── A poll inside a quote card or a post-link card ──

/// The poll a quoted (or linked) channel poll post carries (owner 2026-11-14, his picks "Mini poll
/// (live)" and "Link card"). The votes are the ORIGINAL post's, read live through the same shared
/// listeners the poll bubble uses (`PollService.listen`, channel path). Voting happens in the post
/// itself: a tap on the card opens it, as every quote card does.
final class QuotedPollView: UIView {
    private let glyphBox = UIView()
    private let glyphBars = (0..<3).map { _ in UIView() }
    private var tracks: [UIView] = []
    private var fills: [UIView] = []
    private var labels: [UILabel] = []
    private var percents: [UILabel] = []
    private let more = UILabel()
    private let footer = UILabel()

    private var plan: QuotedPollPlan?
    private var poll: BubbleBody.QuotedPoll?
    private var tint: UIColor = .label
    private var listener: ListenerRegistration?
    private var listeningKey: String?
    private var votes: [String: [Int]] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        glyphBox.layer.cornerRadius = 10
        glyphBox.layer.cornerCurve = .continuous
        addSubview(glyphBox)
        for b in glyphBars {
            b.layer.cornerCurve = .circular
            glyphBox.addSubview(b)
        }
        more.lineBreakMode = .byTruncatingTail
        addSubview(more)
        footer.lineBreakMode = .byTruncatingTail
        addSubview(footer)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { FirestoreHub.drop([listener]) }   // never remove() directly in a deinit: see ListenerBox

    func configure(_ plan: QuotedPollPlan, poll: BubbleBody.QuotedPoll, tint: UIColor) {
        self.plan = plan
        self.poll = poll
        self.tint = tint

        if let g = plan.glyph {
            glyphBox.isHidden = false
            glyphBox.frame = g
            glyphBox.backgroundColor = tint.withAlphaComponent(0.12)
            // Three upright rounded bars, short, tall, middle: our own drawing of a bar chart.
            let w: CGFloat = 5, gap: CGFloat = 4
            let heights: [CGFloat] = [11, 20, 15]
            let left = (g.width - (w * 3 + gap * 2)) / 2
            let base = g.height / 2 + 10
            for (i, b) in glyphBars.enumerated() {
                b.frame = CGRect(x: left + CGFloat(i) * (w + gap), y: base - heights[i], width: w, height: heights[i])
                b.layer.cornerRadius = w / 2
                b.backgroundColor = tint.withAlphaComponent(0.85)
            }
        } else {
            glyphBox.isHidden = true
        }

        while tracks.count < plan.bars.count {
            let t = UIView()
            t.layer.cornerCurve = .continuous
            t.clipsToBounds = true
            let f = UIView()
            t.addSubview(f)
            addSubview(t)
            let l = UILabel()
            l.lineBreakMode = .byTruncatingTail
            addSubview(l)
            let p = UILabel()
            p.textAlignment = .right
            addSubview(p)
            tracks.append(t); fills.append(f); labels.append(l); percents.append(p)
        }
        for i in tracks.indices {
            let on = i < plan.bars.count
            tracks[i].isHidden = !on; labels[i].isHidden = !on; percents[i].isHidden = !on
            guard on else { continue }
            let bar = plan.bars[i]
            tracks[i].frame = bar.track
            tracks[i].layer.cornerRadius = bar.track.height / 2
            tracks[i].backgroundColor = tint.withAlphaComponent(0.07)
            labels[i].frame = bar.label
            labels[i].attributedText = bar.labelAttr
            percents[i].frame = bar.percent
        }

        more.isHidden = plan.more == nil
        more.frame = plan.more ?? .zero
        more.attributedText = plan.moreAttr
        footer.frame = plan.footer

        let key = "\(poll.cid)|\(poll.mid)"
        if listeningKey != key {
            listener?.remove()
            listeningKey = key
            votes = [:]
            listener = PollService.listen(cid: poll.cid, messageId: poll.mid, channel: true) { [weak self] v in
                guard let self, self.listeningKey == key else { return }
                self.votes = v
                self.paint()
            }
        }
        paint()
    }

    private var isOpen: Bool {
        guard let ends = poll?.endsAt else { return true }
        return Date().timeIntervalSince1970 * 1000 < ends
    }

    /// The live part: fills, percentages and the footer words. Geometry is the plan's.
    private func paint() {
        guard let plan else { return }
        let voters = votes.count
        let mine = Set(votes[AuthService.shared.uid ?? ""] ?? [])
        let open = isOpen
        // Results show once I have voted or the poll is over, as in the poll bubble itself.
        let showResults = !mine.isEmpty || !open
        let count = "\(voters) vote\(voters == 1 ? "" : "s")"
        let words: String
        if plan.linkCard {
            let opts = "\(plan.optionCount) options"
            words = voters > 0 ? "\(opts) · \(count) · fariin.com" : "\(opts) · fariin.com"
        } else if !open {
            words = voters > 0 ? "Poll ended · \(count)" : "Poll ended"
        } else if mine.isEmpty {
            words = voters > 0 ? "\(count) · tap to vote" : "Tap to vote"
        } else {
            words = count
        }
        footer.attributedText = NSAttributedString(string: words, attributes: [
            .font: UIFont.systemFont(ofSize: 12), .foregroundColor: tint.withAlphaComponent(0.6)])

        let pFont = UIFont.systemFont(ofSize: 12, weight: .bold)
        for i in tracks.indices where i < plan.bars.count {
            let n = votes.values.filter { $0.contains(i) }.count
            let fraction = voters > 0 ? CGFloat(n) / CGFloat(voters) : 0
            let track = tracks[i].bounds
            if showResults {
                fills[i].isHidden = false
                fills[i].frame = CGRect(x: 0, y: 0, width: track.width * min(1, fraction), height: track.height)
                fills[i].backgroundColor = tint.withAlphaComponent(mine.contains(i) ? 0.28 : 0.12)
                percents[i].isHidden = false
                percents[i].attributedText = NSAttributedString(
                    string: "\(Int((fraction * 100).rounded()))%",
                    attributes: [.font: pFont, .foregroundColor: tint.withAlphaComponent(0.85)])
            } else {
                fills[i].isHidden = true
                percents[i].isHidden = true
            }
        }
    }

    func stop() {
        listener?.remove()
        listener = nil
        listeningKey = nil
        votes = [:]
    }
}

// ── A capsule with a glyph and a word ──

/// A view-once photo, a one-time voice note, or a message still being prepared.
final class PillBubbleView: UIView {
    private let glyph = UIImageView()
    private let label = UILabel()
    private var spinner: UIActivityIndicatorView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        glyph.contentMode = .center
        addSubview(glyph)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ plan: PillPlan, tint: UIColor) {
        label.frame = plan.label
        label.attributedText = plan.labelAttr
        if let sub = plan.subAttr {
            let l = subLabel ?? {
                let x = UILabel(); x.lineBreakMode = .byTruncatingTail; addSubview(x); subLabel = x; return x
            }()
            l.isHidden = false
            l.frame = plan.subLabel
            l.attributedText = sub
        } else {
            subLabel?.isHidden = true
        }
        if let ring = plan.onceRing {
            spinner?.stopAnimating()
            spinner?.isHidden = true
            glyph.isHidden = true
            drawOnceRing(ring, in: plan.glyph, color: plan.ringColor ?? tint)
            return
        }
        ringLayer?.isHidden = true
        ringOne?.isHidden = true
        if plan.busy {
            glyph.isHidden = true
            let v = spinner ?? {
                let v = UIActivityIndicatorView(style: .medium); addSubview(v); spinner = v; return v
            }()
            v.isHidden = false
            v.frame = plan.glyph
            v.color = tint
            v.startAnimating()
        } else {
            spinner?.stopAnimating()
            spinner?.isHidden = true
            glyph.isHidden = false
            glyph.frame = plan.glyph
            glyph.image = UIImage(systemName: plan.symbol,
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
            glyph.tintColor = tint.withAlphaComponent(plan.dimmed ? 0.6 : 1)
        }
    }

    // The view-once mark, the reference app's: a dashed circle, with a "1" in it until opened.
    private var ringLayer: CAShapeLayer?
    private var ringOne: UILabel?
    private var subLabel: UILabel?

    private func drawOnceRing(_ ring: BubbleBody.PillBody.OnceRing, in rect: CGRect, color: UIColor) {
        let shape = ringLayer ?? {
            let l = CAShapeLayer()
            l.fillColor = UIColor.clear.cgColor
            l.lineCap = .round
            layer.addSublayer(l)
            ringLayer = l
            return l
        }()
        let line: CGFloat = rect.width >= 32 ? 2.4 : 1.6   // the big card's ring is drawn heavier
        let circle = rect.insetBy(dx: line / 2 + 0.5, dy: line / 2 + 0.5)
        // Twelve even dashes round the circle, so the pattern closes on itself with no odd gap.
        let step = CGFloat.pi * circle.width / 12
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // a reused cell must not animate the old ring away
        shape.isHidden = false
        shape.frame = bounds
        shape.path = UIBezierPath(ovalIn: circle).cgPath
        shape.lineWidth = line
        shape.lineDashPattern = [NSNumber(value: Double(step * 0.6)), NSNumber(value: Double(step * 0.4))]
        shape.strokeColor = color.resolvedColor(with: traitCollection).cgColor
        CATransaction.commit()

        let one = ringOne ?? {
            let l = UILabel(); l.textAlignment = .center; addSubview(l); ringOne = l; return l
        }()
        one.isHidden = ring != .one
        one.frame = rect
        one.font = .systemFont(ofSize: max(9, rect.height * 0.47), weight: .bold)   // 14 in the 30pt ring
        one.textColor = color
        one.text = "1"
    }

    func prepareForReuse() { spinner?.stopAnimating() }
}

// ── A reply to somebody's story ──

/// The caption line and the big card that float ABOVE a story-reply bubble. It rides the reply
/// swipe with the bubble — swiping the card itself starts the reply too, which the SwiftUI version
/// had to be told twice before it did.
final class StoryReplyCardView: UIView {
    private let caption = UILabel()
    /// ⛔ THE STORY LINK CARD'S REGISTRATION, EXACTLY — owner 2026-10-13: "the reply preview's open
    /// and close animation must be the Story Link -> View Story one". Both open through
    /// `StoryDoor.open`, which looks the source up in the `.storyRow` scope. This card used to write
    /// its rectangle under the BARE key from `MessageRowView`, so the door found nothing: no cover
    /// lifted off the card, no landing back on it, and the card was never hidden while the story
    /// was out. Now it registers the way `LinkPreviewBubbleView` does: scoped key, the live view, its
    /// own 14pt corner, released on reuse, hidden while it is the flight's source.
    private(set) var flightKey = ""
    private var visibilityToken: AnyCancellable?
    private let bar = UIView()
    private let thumb = RowImageView(frame: .zero)
    private let unavailable = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        caption.lineBreakMode = .byTruncatingTail
        addSubview(caption)
        bar.layer.cornerRadius = 2.5
        addSubview(bar)
        thumb.layer.cornerRadius = 14
        thumb.layer.cornerCurve = .continuous
        thumb.layer.borderWidth = 1
        thumb.layer.borderColor = UIColor.label.withAlphaComponent(0.08).resolvedColor(with: traitCollection).cgColor
        // Audit 2026-11-26 (A14): the CGColor is fixed when made, so re-resolve it on a light/dark
        // switch or the hairline keeps the old style.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: StoryReplyCardView, _) in
            v.thumb.layer.borderColor = UIColor.label.withAlphaComponent(0.08).resolvedColor(with: v.traitCollection).cgColor
        }
        addSubview(thumb)
        unavailable.lineBreakMode = .byTruncatingTail
        addSubview(unavailable)
        visibilityToken = MediaSourceVisibility.shared.hiddenIdPublisher
            .removeDuplicates()
            .sink { [weak self] id in self?.applyVisibility(hiddenId: id) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ sr: StoryReplyChrome, plan: StoryReplyPlan, cid: String) {
        defer {
            setFlightKey(sr.opens && plan.thumb != nil ? MediaOpenRects.key(.storyRow, sr.anchorKey) : "")
            applyVisibility(hiddenId: MediaSourceVisibility.shared.hiddenId)
        }
        caption.frame = plan.caption
        caption.attributedText = plan.captionAttr

        if let barRect = plan.bar, let thumbRect = plan.thumb {
            bar.isHidden = false; thumb.isHidden = false
            bar.frame = barRect
            bar.backgroundColor = UIColor.label.withAlphaComponent(0.35)
            thumb.frame = thumbRect
            // A story thumbnail is NOT E2EE — it is baked plain into the reply so it shows in-window.
            // ⛔ NO CID, ON PURPOSE (owner 2026-10-27: the card stayed a grey box forever). With a
            // 1:1 cid and no `enc`, `MediaFetch.clearBytes` refuses the bytes as an unsealed 1:1
            // file, the job ends .failed and nothing is ever drawn. The story mention card passes
            // "" for the same reason.
            thumb.configure(url: sr.thumbUrl, enc: nil, cid: "", cornerRadius: 14)
        } else {
            bar.isHidden = true; thumb.isHidden = true; thumb.reset()
        }

        if let rect = plan.unavailable, let attr = plan.unavailableAttr {
            unavailable.isHidden = false
            unavailable.frame = rect
            unavailable.attributedText = attr
        } else {
            unavailable.isHidden = true
        }
    }

    func prepareForReuse() {
        thumb.reset()
        setFlightKey("")
        thumb.alpha = 1
    }

    private func setFlightKey(_ key: String) {
        if key != flightKey {
            if !flightKey.isEmpty { MediaOpenRects.releaseView(flightKey, ifItIs: thumb) }
            flightKey = key
        }
        // Re-registered on every configure too: the row may have moved under the same key.
        if !key.isEmpty { register() }
    }

    private func register() {
        guard window != nil, !thumb.isHidden else { return }
        MediaOpenRects.captureView(flightKey, thumb)
        MediaOpenRects.capture(flightKey, thumb.convert(thumb.bounds, to: nil), cornerRadius: 14)
    }

    private func applyVisibility(hiddenId: String?) {
        thumb.alpha = (!flightKey.isEmpty && hiddenId == flightKey) ? 0 : 1
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, !flightKey.isEmpty { register() }
    }
}

// ── A poll ──

/// ⛔ THE ONLY ROW IN THIS DIRECTORY THAT OWNS A SUBSCRIPTION, and it is careful about it.
///
/// Votes arrive from a Firestore listener and change constantly. They change NO geometry — the bar
/// fills inside a fixed track and the percentage sits in a fixed slot — so the row is planned once
/// and this view repaints in place. A poll never re-measures, which is why a vote landing cannot
/// move the conversation under the reader.
///
/// ⚠️ THE LISTENER IS KEYED AND TORN DOWN ON REUSE. A recycled cell that kept its old listener would
/// paint another poll's votes into this one, and forty scrolled-past polls would each still hold a
/// live query.
final class PollBubbleView: UIView {
    private let question = UILabel()
    private let subtitle = UILabel()
    private let total = UILabel()
    private let hairline = UIView()             // Thick bars only (owner 2026-10-21)
    private let timeLeft = UILabel()            // card look: "3 days left" / "Ended"
    private let quizLine = UILabel()            // card look: "You got it right" / "Not this time"
    private var rows: [PollOptionRow] = []

    private var listener: ListenerRegistration?
    private var listeningKey: String?
    private var votes: [String: [Int]] = [:]
    private var plan: PollPlan?
    private var body: BubbleBody.PollBody?
    private var tint: UIColor = .label
    private var cid: String = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        question.numberOfLines = 0
        question.lineBreakMode = .byWordWrapping
        addSubview(question)
        subtitle.lineBreakMode = .byTruncatingTail
        addSubview(subtitle)
        total.lineBreakMode = .byTruncatingTail
        addSubview(total)
        addSubview(hairline)
        addSubview(footerStack)
        timeLeft.textAlignment = .right
        timeLeft.lineBreakMode = .byTruncatingHead
        addSubview(timeLeft)
        quizLine.lineBreakMode = .byTruncatingTail
        addSubview(quizLine)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { FirestoreHub.drop([listener]) }   // never remove() directly in a deinit: see ListenerBox

    func configure(_ p: BubbleBody.PollBody, plan: PollPlan, tint: UIColor, cid: String) {
        self.plan = plan
        self.body = p
        self.tint = tint
        self.cid = cid

        question.frame = plan.question
        question.attributedText = plan.questionAttr
        subtitle.frame = plan.subtitle
        subtitle.attributedText = plan.subtitleAttr
        total.frame = plan.total
        hairline.isHidden = plan.hairline == nil
        hairline.frame = plan.hairline ?? .zero
        hairline.backgroundColor = tint.withAlphaComponent(0.22)
        timeLeft.isHidden = !plan.card
        timeLeft.frame = plan.timeLeft
        quizLine.isHidden = plan.quizLine == nil
        quizLine.frame = plan.quizLine ?? .zero

        while rows.count < plan.options.count {
            let r = PollOptionRow()
            addSubview(r)
            rows.append(r)
        }
        for (i, r) in rows.enumerated() {
            guard i < plan.options.count else { r.isHidden = true; continue }
            r.isHidden = false
            r.frame = bounds
            r.apply(plan.options[i], filledRows: plan.filledRows, trackRadius: plan.trackRadius,
                    ink: tint, check: plan.checkColor, card: plan.card, isMe: plan.isMe)
            r.setThumb(plan.card ? p.image(i) : nil, cid: cid)
        }

        let key = "\(cid)|\(p.messageId)"
        if listeningKey != key {
            listener?.remove()
            listeningKey = key
            votes = [:]
            listener = PollService.listen(cid: cid, messageId: p.messageId, channel: p.inChannel,
                                          anon: p.hideVoters) { [weak self] v in
                guard let self, self.listeningKey == key else { return }
                self.votes = v
                self.paintVotes()
            }
        }
        paintVotes()
    }

    /// 2026-10-19: votes are taken until the creator stops the poll or its end time passes (the
    /// rules refuse a late vote too).
    var isOpen: Bool {
        guard let body, !body.closed else { return false }
        if let ends = body.endsAt { return Date().timeIntervalSince1970 * 1000 < ends }
        return true
    }

    /// Vote counts → the bar fills and the percentages. Geometry is untouched.
    private func paintVotes() {
        guard let plan, let body else { return }
        if plan.card { paintCard(plan, body); return }
        let voters = votes.count
        let mine = Set(votes[AuthService.shared.uid ?? ""] ?? [])
        // The footer is the door to the results page (who voted, Stop Poll). owner 2026-10-21 redesign:
        // "N votes · View results", or "No votes yet"; semibold once there are votes.
        let count = "\(voters) vote\(voters == 1 ? "" : "s")"
        let words: String
        if isOpen {
            words = voters > 0 ? "\(count) · View results" : "No votes yet"
        } else {
            words = voters > 0 ? "Poll ended · \(count)" : "Poll ended"
        }
        total.attributedText = NSAttributedString(
            string: words,
            attributes: [.font: UIFont.systemFont(ofSize: 13, weight: voters > 0 ? .semibold : .regular),
                         .foregroundColor: tint.withAlphaComponent(0.85)])
        // Bars and percentages show once I have voted or the poll is over (owner 2026-10-21 mockups:
        // the rows are plain before voting). The results page is always one tap away in the footer.
        let showResults = !mine.isEmpty || !isOpen
        // A quiz shows right and wrong once I have answered, or once the poll is over.
        let reveal = !body.correct.isEmpty && showResults
        // VOTER FACES (owner 2026-10-21, his mockup): up to three of the people who chose each
        // answer beside its percentage, and up to three voters beside "N votes". Never on a poll
        // that hides who voted. Photos from the group's own member map.
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid }
        let showFaces = showResults && !body.hideVoters
        func faces(_ uids: [String]) -> [(String, String?)] {
            uids.sorted().prefix(3).map { (conv?.names[$0] ?? "", conv?.photos[$0]) }
        }
        for (i, r) in rows.enumerated() where i < plan.options.count {
            let chose = votes.filter { $0.value.contains(i) }.map(\.key)
            let count = chose.count
            let fraction = voters > 0 ? Double(count) / Double(voters) : 0
            let mark: PollOptionRow.QuizMark = !reveal ? .none
                : body.correct.contains(i) ? .right : (mine.contains(i) ? .wrong : .none)
            r.paint(fraction: fraction, chosen: mine.contains(i), multiple: body.multiple,
                    showResults: showResults, quiz: mark)
            r.setFaces(showFaces ? faces(chose) : [])
        }
        let footerFaces = (!body.hideVoters && voters > 0) ? faces(Array(votes.keys)) : []
        footerStack.set(footerFaces, side: 18)
        let textW = ceil(total.attributedText?.size().width ?? 0)
        footerStack.frame.origin = CGPoint(x: total.frame.minX + min(textW, total.frame.width) + 6,
                                           y: total.frame.midY - footerStack.frame.height / 2)
    }
    private let footerStack = PollFaceStack()

    /// The card look (owner 2026-11-14). The vote count moved up into the subtitle; the footer says
    /// whether votes are public and how long the poll has left.
    private func paintCard(_ plan: PollPlan, _ body: BubbleBody.PollBody) {
        let voters = votes.count
        let mine = Set(votes[AuthService.shared.uid ?? ""] ?? [])
        let open = isOpen
        let showResults = !mine.isEmpty || !open
        let quiz = !body.correct.isEmpty
        let reveal = quiz && showResults
        let secondary = tint.withAlphaComponent(plan.isMe ? 0.8 : 0.62)

        let count = "\(voters) vote\(voters == 1 ? "" : "s")"
        let sub: String
        if quiz {
            sub = "Quiz · \(voters) answer\(voters == 1 ? "" : "s")"
        } else if !showResults {
            sub = "\(count) · Vote to see results"
        } else {
            sub = "\(count) · " + (body.multiple ? "Multiple choice" : "Single choice")
        }
        subtitle.attributedText = NSAttributedString(string: sub, attributes: [
            .font: UIFont.systemFont(ofSize: 13), .foregroundColor: secondary])

        let foot: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12),
                                                   .foregroundColor: secondary]
        total.attributedText = NSAttributedString(
            string: body.hideVoters ? "Anonymous" : "Public votes", attributes: foot)
        footerStack.set([], side: 18)
        timeLeft.attributedText = Self.timeLeftWords(body, open: open).map {
            NSAttributedString(string: $0 + " ·", attributes: foot)
        }

        // Per option: how many chose it, and which fill colour it gets.
        let counts = (0..<plan.options.count).map { i in votes.values.filter { $0.contains(i) }.count }
        // The leading option I did not pick gets the soft purple (not in a quiz).
        var leading: Int?
        if !quiz {
            for i in counts.indices where !mine.contains(i) && counts[i] > 0 {
                if let l = leading, counts[i] <= counts[l] { continue }
                leading = i
            }
        }
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid }
        let showFaces = showResults && !body.hideVoters
        for (i, r) in rows.enumerated() where i < plan.options.count {
            let chose = votes.filter { $0.value.contains(i) }.map(\.key)
            let fraction = voters > 0 ? Double(counts[i]) / Double(voters) : 0
            let state: PollOptionRow.CardState
            if reveal {
                state = body.correct.contains(i) ? .right : (mine.contains(i) ? .wrong : .other)
            } else if mine.contains(i) {
                state = .mine
            } else {
                state = i == leading ? .leading : .other
            }
            let faces: [(String, String?)] = showFaces
                ? chose.sorted().prefix(3).map { (conv?.names[$0] ?? "", conv?.photos[$0]) } : []
            r.paintCard(fraction: fraction, state: state, multiple: body.multiple,
                        showResults: showResults, faces: faces, faceRing: plan.checkColor)
        }

        if plan.quizLine != nil {
            if reveal && !mine.isEmpty {
                let right = mine.isSubset(of: Set(body.correct))
                let color: UIColor = plan.isMe ? tint : (right ? PollCardColors.check : PollCardColors.wrong)
                quizLine.attributedText = NSAttributedString(
                    string: right ? "You got it right" : "Not this time",
                    attributes: [.font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                                 .foregroundColor: color])
            } else {
                quizLine.attributedText = nil
            }
        }
    }

    /// "3 days left", "5 h left", "20 min left", "Ended", or nil for a poll with no end.
    static func timeLeftWords(_ body: BubbleBody.PollBody, open: Bool) -> String? {
        if !open { return "Ended" }
        guard let ends = body.endsAt else { return nil }
        let left = ends / 1000 - Date().timeIntervalSince1970
        if left <= 0 { return "Ended" }
        let days = (left / 86_400).safeInt   // H-41: never traps on a far end
        if days >= 1 { return "\(days) day\(days == 1 ? "" : "s") left" }
        let hours = (left / 3_600).safeInt
        if hours >= 1 { return "\(hours) h left" }
        return "\(max(1, (left / 60).safeInt)) min left"
    }

    /// The footer ("N votes · Results ›"), for the tap that opens the results page. In the card look
    /// the count lives in the subtitle, so the subtitle opens it too.
    func hitsResults(_ point: CGPoint) -> Bool {
        if plan?.card == true, subtitle.frame.insetBy(dx: -8, dy: -6).contains(point) { return true }
        return total.frame.insetBy(dx: -8, dy: -8).contains(point)
    }

    /// Cast a vote on this option.
    ///
    /// ⚠️ THE WRITE IS BUILT HERE, not up in ThreadView, because a vote is a TOGGLE against what the
    /// voter can currently see — and the live selection only exists in this view's listener. Routing
    /// the tap upwards would have meant a second copy of the votes, one update behind.
    func castVote(option i: Int) {
        guard let body, isOpen else { return }
        // A light tap under the finger as the vote lands (owner 2026-10-21: "make the user feel it").
        Haptics.impact(.light)
        // A quiz takes one answer and keeps it: changing it after seeing right/wrong is cheating.
        if !body.correct.isEmpty, !(votes[AuthService.shared.uid ?? ""] ?? []).isEmpty { return }
        let me = AuthService.shared.uid ?? ""
        var mine = Set(votes[me] ?? [])
        if body.multiple {
            if mine.contains(i) { mine.remove(i) } else { mine.insert(i) }
        } else {
            // Single choice REPLACES, and tapping your own answer clears it.
            mine = mine == [i] ? [] : [i]
        }
        // Recorded here at once (audit 2026-10-20): two quick taps built from the listener's old
        // copy and kept only the second pick, and slipped past the quiz lock.
        votes[me] = mine.isEmpty ? nil : mine.sorted()
        paintVotes()
        PollService.setVote(cid: cid, messageId: body.messageId, options: mine.sorted())
    }

    /// Which option is at this point, for the tap that casts a vote.
    func optionIndex(at point: CGPoint) -> Int? {
        guard let plan else { return nil }
        // The plan's own tap rect: the whole filled row, or the row plus its bar (owner 2026-10-21).
        for (i, o) in plan.options.enumerated() where o.hit.contains(point) { return i }
        return nil
    }

    func prepareForReuse() {
        listener?.remove()
        listener = nil
        listeningKey = nil
        votes = [:]
    }
}

/// One option. owner 2026-10-21 redesign: the circle (or square) is drawn by hand so its stroke is
/// exactly 2pt, and a chosen option is a filled circle with a tick in the bubble's own colour.
/// The track is added FIRST, so in Filled rows the fill grows behind the words, not over them.
final class PollOptionRow: UIView {
    private let track = UIView()
    private let fill = UIView()
    private let glyph = UIView()                // the ring / square, or the filled mark
    private let mark = UIImageView()            // the tick (or a quiz cross) inside a filled mark
    private let label = UILabel()
    private let percent = UILabel()
    private var option: PollPlan.Option?
    private var filledRows = false
    private var ink: UIColor = .label
    private var check: UIColor = .systemBlue
    private var card = false
    private var isMe = false
    private let smallMark = UIImageView()       // card look: the tick or cross before the words
    /// 2026-11-14: the option's picture (card look only). A tap on it is a vote like the rest of
    /// the row: the view takes no touches.
    private let thumb = UIImageView()
    private var thumbURL: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 10
        thumb.layer.cornerCurve = .continuous
        thumb.isHidden = true
        smallMark.contentMode = .center
        track.clipsToBounds = true
        addSubview(track)
        track.addSubview(fill)
        addSubview(glyph)
        mark.contentMode = .center
        glyph.addSubview(mark)
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        addSubview(label)
        percent.textAlignment = .right
        addSubview(percent)
        addSubview(faceStack)
        addSubview(smallMark)
        addSubview(thumb)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows the option's picture, loaded through the same cache, shared download and decrypt as a
    /// chat photo. A reused row drops the old picture at once so it never shows another poll's.
    func setThumb(_ ref: PollImage?, cid: String) {
        guard let ref, let o = option, o.thumb != .zero else {
            thumbURL = nil; thumb.image = nil; thumb.isHidden = true; return
        }
        thumb.isHidden = false
        thumb.frame = o.thumb
        thumb.backgroundColor = ink.withAlphaComponent(0.12)
        guard thumbURL != ref.url else { return }
        thumbURL = ref.url
        if let mem = DiskImageCache.shared.memoryImage(ref.url) { thumb.image = mem; return }
        thumb.image = nil
        Task { @MainActor [weak self] in
            let img = await PollThumbs.load(ref, cid: cid)
            guard let self, self.thumbURL == ref.url else { return }
            self.thumb.image = img
        }
    }

    func apply(_ o: PollPlan.Option, filledRows: Bool, trackRadius: CGFloat, ink: UIColor, check: UIColor,
               card: Bool = false, isMe: Bool = false) {
        option = o
        self.card = card
        self.isMe = isMe
        smallMark.frame = o.mark
        smallMark.isHidden = !card
        glyph.isHidden = false
        if !card { track.layer.borderWidth = 0 }
        self.filledRows = filledRows
        self.ink = ink
        self.check = check
        glyph.frame = o.glyph
        mark.frame = glyph.bounds
        label.frame = o.label
        label.attributedText = o.labelAttr
        percent.frame = o.percent
        track.frame = o.track
        track.layer.cornerRadius = trackRadius
        track.layer.cornerCurve = .continuous
        // Thick bars: the fill has the bar's own rounded ends. Filled rows: a plain rectangle the
        // row's corners clip, so it reads as the row filling from the left.
        fill.layer.cornerRadius = filledRows ? 0 : trackRadius
        if card {
            // A full capsule, and the fill is a capsule of its own growing from the left.
            track.layer.cornerRadius = o.track.height / 2
            fill.layer.cornerRadius = o.track.height / 2
            fill.layer.cornerCurve = .continuous
        }
    }

    enum QuizMark { case none, right, wrong }
    /// Card look: what one option is once results show.
    enum CardState { case mine, leading, other, right, wrong }

    /// The card look (owner 2026-11-14). Before results: an empty ring (a square for multiple
    /// choice), the words, nothing else. With results: the fill, a tick on mine (or the quiz right
    /// answer), a cross on my wrong quiz pick, the faces, the percent.
    func paintCard(fraction: Double, state: CardState, multiple: Bool, showResults: Bool,
                   faces: [(String, String?)], faceRing: UIColor) {
        guard let o = option else { return }
        let tc = traitCollection
        typealias Pal = PollCardColors
        track.backgroundColor = isMe ? ink.withAlphaComponent(0.14) : Pal.track
        let ringed = showResults && (state == .mine || state == .right)
        track.layer.borderWidth = ringed ? 1.5 : 0
        track.layer.borderColor = (isMe ? ink.withAlphaComponent(0.9) : Pal.ring).resolvedColor(with: tc).cgColor

        // The empty ring before voting.
        glyph.isHidden = showResults
        mark.image = nil
        glyph.backgroundColor = .clear
        glyph.layer.borderWidth = 1.5
        glyph.layer.borderColor = (isMe ? ink.withAlphaComponent(0.7) : Pal.emptyRing).resolvedColor(with: tc).cgColor
        glyph.layer.cornerRadius = multiple ? o.glyph.width * 0.27 : o.glyph.width / 2
        glyph.layer.cornerCurve = .continuous

        let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        var marked = false
        if showResults {
            switch state {
            case .mine, .right:
                smallMark.image = UIImage(systemName: "checkmark", withConfiguration: cfg)
                smallMark.tintColor = isMe ? ink : Pal.check
                marked = true
            case .wrong:
                smallMark.image = UIImage(systemName: "xmark", withConfiguration: cfg)
                smallMark.tintColor = isMe ? ink : Pal.wrong
                marked = true
            case .leading, .other:
                break
            }
        }
        if !marked { smallMark.image = nil }
        smallMark.isHidden = !marked
        label.attributedText = o.labelAttr
        if showResults {
            // No tick: the words start where the tick would be (after the picture, if any).
            var f = o.labelResult
            if !marked {
                f.size.width += o.labelResult.minX - o.mark.minX
                f.origin.x = o.mark.minX
            }
            label.frame = f
            if o.thumb != .zero { thumb.frame = o.thumbResult }
        } else {
            label.frame = o.label
            if o.thumb != .zero { thumb.frame = o.thumb }
        }

        percent.isHidden = !showResults
        percent.attributedText = NSAttributedString(
            string: "\(Int((fraction * 100).rounded()))%",
            attributes: [.font: UIFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: ink])
        faceStack.set(showResults ? faces : [], side: 24, step: 16, border: 2, ringColor: faceRing)
        let textW = ceil(percent.attributedText?.size().width ?? 0)
        faceStack.frame.origin = CGPoint(x: percent.frame.maxX - textW - 8 - faceStack.frame.width,
                                         y: o.track.midY - 12)

        let fillColor: UIColor
        switch state {
        case .mine, .right: fillColor = isMe ? ink.withAlphaComponent(0.34) : Pal.mine
        case .leading: fillColor = isMe ? ink.withAlphaComponent(0.22) : Pal.leading
        case .other, .wrong: fillColor = isMe ? ink.withAlphaComponent(0.22) : Pal.other
        }
        fill.backgroundColor = fillColor
        let shown = showResults ? CGFloat(max(0, min(1, fraction))) : 0
        // The fill grows from the left as a vote lands.
        UIView.animate(withDuration: 0.25) {
            self.fill.frame = CGRect(x: 0, y: 0, width: o.track.width * shown, height: o.track.height)
        }
    }

    private let faceStack = PollFaceStack()

    /// The people who chose this answer, just left of its percentage (owner 2026-10-21).
    func setFaces(_ faces: [(String, String?)]) {
        let side: CGFloat = 20
        faceStack.set(faces, side: side)
        let textW = ceil(percent.attributedText?.size().width ?? percent.intrinsicContentSize.width)
        faceStack.frame.origin = CGPoint(x: percent.frame.maxX - textW - 6 - faceStack.frame.width,
                                         y: percent.frame.midY - side / 2)
    }

    func paint(fraction: Double, chosen: Bool, multiple: Bool, showResults: Bool, quiz: QuizMark = .none) {
        guard let o = option else { return }
        let side = o.glyph.width
        let squareRadius = side * 0.27
        glyph.layer.cornerRadius = multiple ? squareRadius : side / 2
        glyph.layer.cornerCurve = .continuous
        let markConfig = UIImage.SymbolConfiguration(pointSize: side * 0.5, weight: .bold)
        switch quiz {
        case .right:
            glyph.layer.borderWidth = 0
            glyph.backgroundColor = .systemGreen
            mark.image = UIImage(systemName: "checkmark", withConfiguration: markConfig)
            mark.tintColor = .white
        case .wrong:
            glyph.layer.borderWidth = 0
            glyph.backgroundColor = .systemRed
            mark.image = UIImage(systemName: "xmark", withConfiguration: markConfig)
            mark.tintColor = .white
        case .none:
            if chosen {
                glyph.layer.borderWidth = 0
                glyph.backgroundColor = ink
                mark.image = UIImage(systemName: "checkmark", withConfiguration: markConfig)
                mark.tintColor = check
            } else {
                glyph.backgroundColor = .clear
                glyph.layer.borderWidth = 2
                glyph.layer.borderColor = ink.withAlphaComponent(0.85).cgColor
                mark.image = nil
            }
        }
        // Filled rows: the chosen option's words go semibold (measured for it in the plan).
        label.attributedText = (filledRows && chosen) ? o.labelChosenAttr : o.labelAttr

        percent.isHidden = !showResults
        percent.attributedText = NSAttributedString(
            string: "\(Int((fraction * 100).rounded()))%",
            attributes: [.font: UIFont.systemFont(ofSize: 17, weight: .bold), .foregroundColor: ink])

        if filledRows {
            track.backgroundColor = ink.withAlphaComponent(showResults ? 0.10 : 0.14)
            fill.backgroundColor = ink.withAlphaComponent(chosen ? 0.32 : 0.20)
        } else {
            track.backgroundColor = ink.withAlphaComponent(0.22)
            fill.backgroundColor = chosen ? ink : ink.withAlphaComponent(0.70)
        }
        let shown = showResults ? CGFloat(max(0, min(1, fraction))) : 0
        // The one thing that animates in a poll: the fill growing as a vote lands.
        UIView.animate(withDuration: 0.25) {
            self.fill.frame = CGRect(x: 0, y: 0, width: o.track.width * shown, height: o.track.height)
        }
    }
}

/// A shared contact: the avatar row, then a full-width "message" button.
final class ContactBubbleView: UIView {
    private let accentLine = UIView()
    private let avatar = RowAvatarView()
    private let name = UILabel()
    private let chevron = UIImageView()
    private let button = UIView()
    private let buttonLabel = UILabel()
    private let divider = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        addSubview(accentLine)
        addSubview(avatar)
        name.lineBreakMode = .byTruncatingTail
        addSubview(name)
        chevron.contentMode = .scaleAspectFit
        addSubview(chevron)
        button.layer.cornerRadius = 10
        button.layer.cornerCurve = .continuous
        addSubview(button)
        buttonLabel.textAlignment = .center
        addSubview(buttonLabel)
        addSubview(divider)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ c: BubbleBody.ContactBody, plan: ContactPlan, tint: UIColor, flat: Bool = false) {
        layer.cornerRadius = flat ? 10 : 0
        clipsToBounds = flat
        backgroundColor = flat ? BubblePalette.accent.withAlphaComponent(0.08) : .clear
        accentLine.isHidden = !flat
        accentLine.backgroundColor = BubblePalette.accent
        accentLine.frame = CGRect(x: 0, y: 0, width: 3, height: bounds.height)
        accentLine.autoresizingMask = [.flexibleHeight]
        avatar.frame = plan.avatar
        avatar.configure(name: c.name, photoUrl: c.photo)
        name.frame = plan.name
        name.attributedText = plan.nameAttr
        chevron.frame = plan.chevron
        chevron.image = UIImage(systemName: "chevron.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        chevron.tintColor = tint.withAlphaComponent(0.7)

        if let rect = plan.button, let attr = plan.buttonAttr, let labelRect = plan.buttonLabel {
            button.isHidden = false; buttonLabel.isHidden = false; divider.isHidden = false
            button.frame = rect
            // Tinted from the bubble's own text colour, so it reads on a blue bubble, a custom chat
            // colour and the incoming grey without anyone picking three values.
            button.backgroundColor = flat ? .clear : tint.withAlphaComponent(0.12)
            buttonLabel.frame = labelRect
            buttonLabel.attributedText = attr
            let inset: CGFloat = flat ? 10 : 0
            divider.frame = CGRect(x: rect.minX + inset, y: rect.minY - (flat ? 0 : 5),
                                   width: max(0, rect.width - 2 * inset), height: BubbleMetrics.hairline)
            divider.backgroundColor = tint.withAlphaComponent(0.15)
        } else {
            button.isHidden = true; buttonLabel.isHidden = true; divider.isHidden = true
        }
    }
}

/// The card look's fixed colours on someone else's bubble (owner 2026-11-14 canvas, light / dark).
/// My own bubble uses its ink at an alpha instead.
enum PollCardColors {
    private static func dyn(_ light: UInt32, _ dark: UInt32) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? hex(dark) : hex(light) }
    }
    private static func hex(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    // ⛔ TRACK AND GREY FILL ARE SEE-THROUGH INK, not fixed greys (owner 2026-11-14, light mode:
    // the incoming bubble is itself #F2F3F5-ish, so the fixed track vanished and only the words
    // showed). A shade of black (light) / white (dark) reads on any bubble colour or wallpaper.
    static let track = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.08) : UIColor.black.withAlphaComponent(0.06) }
    // ⛔ "SOFT INK" (owner 2026-11-14 picked option 1 of three): the app's own colour, no green, no
    // purple. My pick = see-through white (dark) / black (light) with a ring and tick in the same
    // ink; every other option, the leading one included, = one grey.
    private static func ink(_ dark: CGFloat, _ light: CGFloat) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(dark) : UIColor.black.withAlphaComponent(light) }
    }
    static let mine = ink(0.28, 0.28)
    static let other = ink(0.12, 0.09)
    static let leading = other
    static let ring = ink(0.9, 0.9)
    static let check = UIColor.label
    static let wrong = dyn(0xC5221F, 0xFF7B72)
    static let emptyRing = dyn(0xA3A8B0, 0x6B7079)
}

/// Up to three small round faces, overlapping, each with a thin ring (owner 2026-10-21: voters on
/// a poll). Sized by `set`; the caller places it.
final class PollFaceStack: UIView {
    private var views: [RowAvatarView] = []
    /// A channel face's ring (`squircle`), one per face, kept in the faces' own stacking order.
    private var rings: [CAShapeLayer] = []
    override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false }
    required init?(coder: NSCoder) { fatalError() }

    /// `squircle`: the faces are CHANNELS (2026-11-21, owner: the quotes row drew channels round),
    /// in the channel's squircle (`AvatarShape`) with the ring drawn behind each one; people stay round.
    func set(_ faces: [(String, String?)], side: CGFloat, step: CGFloat? = nil,
             border: CGFloat = 1.5, ringColor: UIColor? = nil, squircle: Bool = false) {
        while views.count < faces.count {
            let v = RowAvatarView()
            v.clipsToBounds = true
            addSubview(v)
            views.append(v)
            let r = CAShapeLayer()
            r.isHidden = true
            layer.insertSublayer(r, at: 0)
            rings.append(r)
        }
        let step = step ?? side * 0.68
        // Card look: the ring is the card's own colour, so overlapping faces read as cut out of it.
        let ring = (ringColor ?? .systemBackground).resolvedColor(with: traitCollection).cgColor
        for (i, v) in views.enumerated() {
            guard i < faces.count else { v.isHidden = true; rings[i].isHidden = true; continue }
            v.isHidden = false
            v.frame = CGRect(x: CGFloat(i) * step, y: 0, width: side, height: side)
            v.squircle = squircle
            if squircle {
                // The mask would cut a layer border away: the ring is a squircle a border wider,
                // behind the face (`rings`, ordered with the faces below).
                v.layer.borderWidth = 0
                v.placeholderSymbol = "megaphone.fill"
                let grow = border / SquircleShape.scale
                rings[i].path = AvatarShape.cgPath(in: v.frame.insetBy(dx: -grow, dy: -grow))
                rings[i].fillColor = ring
                rings[i].isHidden = false
            } else {
                v.layer.borderWidth = border
                v.layer.borderColor = ring
                v.layer.cornerRadius = side / 2
                v.placeholderSymbol = nil
                rings[i].isHidden = true
            }
            v.configure(name: faces[i].0, photoUrl: faces[i].1)
            // The first face on top, as a stack reads.
            bringSubviewToFront(views[faces.count - 1 - i])
        }
        // Each channel ring right under its own face, so a face on top cuts into the one beneath.
        if squircle {
            for i in 0..<min(faces.count, views.count) { layer.insertSublayer(rings[i], below: views[i].layer) }
        }
        isHidden = faces.isEmpty
        frame.size = faces.isEmpty ? .zero
            : CGSize(width: side + CGFloat(faces.count - 1) * step, height: side)
    }
}
