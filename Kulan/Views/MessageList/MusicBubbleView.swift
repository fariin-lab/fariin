import Combine
import UIKit

// ⛔ THE MUSIC ROW — owner 2026-11-21: a song plays in the chat, and several songs sent together are
// one playlist bubble that opens into its tracks.
//
// ⚠️ DELIBERATELY NOT THE VOICE NOTE'S LOOK. A voice note is a disc and a waveform; a song is a
// cover (or a music-note circle), its title over its artist, and a thin seek line with the times —
// the way the reference app tells the two apart. The voice bubble is untouched.
//
// Playback state is never in the model (the voice note's rule): this view subscribes to
// `VoiceNotePlayer`, which plays songs too, and to `MusicMetaStore`, which brings each song's tags
// and cover once its file is on the phone. The plan's rects never move when either changes.

/// Round (a song, a track) or rounded-square (a playlist's cover) play button: the cover when there
/// is one, under a white glyph (dimmed only while it plays, see `setDark`); else a filled circle
/// with the glyph in the opposite colour.
/// A ring around it fills while the file downloads.
final class MusicPlayButton: UIView {
    let cover = RowImageView(frame: .zero)
    private let dim = UIView()
    /// The small dark disc under the glyph on a bright cover.
    private let puck = UIView()
    private let glyph = UIImageView()
    private let ring = CAShapeLayer()
    var onTap: () -> Void = {}

    var usesGlass = false {
        didSet {
            guard usesGlass != oldValue else { return }
            PlainGlass.set(usesGlass ? .selected : nil, on: self)
            puck.backgroundColor = usesGlass ? .clear : UIColor.black.withAlphaComponent(0.3)
            PlainGlass.set(usesGlass ? .media : nil, on: puck)
            refresh()
        }
    }
    var square = false { didSet { setNeedsLayout() } }
    var tint: UIColor = .label { didSet { refresh() } }
    var hasCover = false { didSet { refresh() } }
    /// No cover: a faint wash of `tint` under a `tint` glyph instead of a solid `tint` fill. The
    /// playlist's square (owner 2026-11-21, design PL3): a solid fill in a sent bubble read as a plain
    /// white box.
    var soft = false { didSet { if soft != oldValue { refresh() } } }
    var symbol = "play.fill" { didSet { if symbol != oldValue { refresh() } } }
    var glyphSize: CGFloat = 17 { didSet { refresh(); setNeedsLayout() } }   // the disc is sized from it
    /// nil = no ring; a value = the fraction downloaded; `busy` with nil fraction = a turning arc.
    var fraction: Double? { didSet { refreshRing() } }
    var busy = false { didSet { if busy != oldValue { refreshRing() } } }
    /// Set only inside `resetRing()`, so clearing `busy`/`fraction` there skips the animated path.
    private var ringResetting = false
    /// The cover is dimmed (see `setDark`).
    private(set) var dark = false

    /// ⛔ THE COVER IS DARK ONLY WHILE IT PLAYS — owner 2026-11-22: "album photo always using low
    /// dark image". Dark while its song plays, or while a ring turns on it (a white ring on a bright
    /// picture is lost). Paused or stopped the cover is at full brightness, with the glyph on a small
    /// dark disc instead of a wash over the whole picture. The change fades in 0.2 s.
    func setDark(_ on: Bool, animated: Bool) {
        guard on != dark else { return }
        dark = on
        applyShade(animated: animated && window != nil)
    }

    private func applyShade(animated: Bool) {
        let wash: CGFloat = hasCover && dark ? 1 : 0
        let disc: CGFloat = hasCover && !dark ? 1 : 0
        // Already there (or fading there): a layout pass must not cut the fade short.
        guard dim.alpha != wash || puck.alpha != disc else { return }
        let apply = { self.dim.alpha = wash; self.puck.alpha = disc }
        if animated {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                           animations: apply)
        } else {
            dim.layer.removeAllAnimations()
            puck.layer.removeAllAnimations()
            apply()
        }
    }

    /// A recycled cell: ring hidden and busy/fraction cleared at once, with no fade-out carried
    /// over onto the next message's row.
    func resetRing() {
        ringResetting = true
        busy = false
        fraction = nil
        ringResetting = false
        hideRingNow()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        cover.backgroundColor = .clear
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.isUserInteractionEnabled = false
        // A cover that comes back from disk or the network fades in rather than landing in a frame.
        cover.fadesArrival = true
        addSubview(cover)
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.32)
        dim.isUserInteractionEnabled = false
        dim.alpha = 0
        addSubview(dim)
        puck.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        puck.isUserInteractionEnabled = false
        puck.alpha = 0
        addSubview(puck)
        glyph.contentMode = .center
        glyph.isUserInteractionEnabled = false
        addSubview(glyph)
        ring.fillColor = UIColor.clear.cgColor
        ring.lineWidth = 2.5
        ring.lineCap = .round
        ring.isHidden = true
        layer.addSublayer(ring)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        addGestureRecognizer(tap)
        // The disc is filled with `tint` resolved for the CURRENT appearance in draw(_:), so the glyph's
        // ink must be resolved for the same one. Resolved too early (before the view has its real traits)
        // the disc came out white in dark mode with a white glyph on it: an empty white circle.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: MusicPlayButton, _: UITraitCollection) in v.refresh() }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { refresh() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let r = square ? 8 : min(bounds.width, bounds.height) / 2
        for v in [cover, dim, glyph] { v.frame = bounds }
        cover.layer.cornerRadius = r
        cover.layer.cornerCurve = .continuous
        dim.layer.cornerRadius = r
        dim.layer.cornerCurve = .continuous
        let d = min(min(bounds.width, bounds.height) * 0.72, glyphSize * 2.2)
        puck.frame = CGRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)
        puck.layer.cornerRadius = d / 2
        ring.frame = bounds
        ring.path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY),
                                 radius: max(1, min(bounds.width, bounds.height) / 2 - 2),
                                 startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
        refresh()
    }

    private func refresh() {
        cover.isHidden = !hasCover
        applyShade(animated: false)
        let resolved = tint.resolvedColor(with: traitCollection)
        let ink: UIColor = hasCover ? .white : (usesGlass ? .systemBackground
            : (soft ? resolved : Self.contrasting(with: resolved)))
        glyph.image = UIImage(systemName: symbol,
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: glyphSize, weight: .semibold))?
            .withRenderingMode(.alwaysTemplate)
        glyph.tintColor = ink
        ring.strokeColor = ink.withAlphaComponent(0.9).cgColor
        setNeedsDisplay()
    }

    private func refreshRing() {
        guard !ringResetting else { return }
        // ⛔ NO ROUND RING ON A SQUARE COVER (owner 2026-11-22: "album badge is square and you are
        // using circle loading"). A playlist's square shows no ring; the bubble's clock says sending.
        let show = !square && (busy || fraction != nil)
        guard show else {
            // The file arrived: the ring fades out (0.2 s) instead of vanishing, then stops turning.
            // Off screen (a recycle), or already hidden or fading: at once / nothing to do.
            if ring.isHidden || ring.opacity == 0 { if ring.isHidden { ring.removeAnimation(forKey: "spin") }; return }
            guard window != nil else { hideRingNow(); return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, !(self.busy || self.fraction != nil) else { return }
                self.hideRingNow()
            }
            ring.opacity = 0   // a free-standing layer: this animates implicitly, on the 0.2 above
            CATransaction.commit()
            return
        }
        if ring.isHidden || ring.opacity != 1 {
            // Back on (or a fade-out cut short): fully visible at once.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.removeAnimation(forKey: "opacity")
            ring.opacity = 1
            ring.isHidden = false
            CATransaction.commit()
        }
        if let f = fraction {
            ring.removeAnimation(forKey: "spin")
            ring.transform = CATransform3DIdentity
            ring.strokeEnd = max(0.04, CGFloat(f))
        } else {
            ring.strokeEnd = 0.25
            if ring.animation(forKey: "spin") == nil {
                let a = CABasicAnimation(keyPath: "transform.rotation.z")
                a.fromValue = 0
                a.toValue = Double.pi * 2
                a.duration = 1
                a.repeatCount = .infinity
                a.isRemovedOnCompletion = false
                ring.add(a, forKey: "spin")
            }
        }
    }

    private func hideRingNow() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.removeAnimation(forKey: "opacity")
        ring.isHidden = true
        ring.opacity = 1
        CATransaction.commit()
        ring.removeAnimation(forKey: "spin")
    }

    override func draw(_ rect: CGRect) {
        guard !hasCover, !usesGlass, let ctx = UIGraphicsGetCurrentContext() else { return }
        let path = square
            ? UIBezierPath(roundedRect: bounds, cornerRadius: 8)
            : UIBezierPath(ovalIn: bounds)
        let fill = tint.resolvedColor(with: traitCollection)
        ctx.setFillColor((soft ? fill.withAlphaComponent(0.16) : fill).cgColor)
        ctx.addPath(path.cgPath)
        ctx.fillPath()
    }

    @objc private func tapped() { onTap() }

    static func contrasting(with colour: UIColor) -> UIColor {
        var white: CGFloat = 0, alpha: CGFloat = 0
        guard colour.getWhite(&white, alpha: &alpha) else { return .black }
        return white > 0.6 ? .black : .white
    }
}

extension MusicPlayButton: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// The thin seek line: tap a spot or drag along it. The waveform's gestures and its scrub flags, so
/// the chat's reply swipe and long press stand down while a finger is on it.
final class MusicSeekBar: UIView {
    var progress: Double = 0 { didSet { if progress != oldValue { setNeedsDisplay() } } }
    var playedColor: UIColor = .label { didSet { setNeedsDisplay() } }
    var restColor: UIColor = .secondaryLabel { didSet { setNeedsDisplay() } }
    var showsKnob = false { didSet { if showsKnob != oldValue { setNeedsDisplay() } } }
    var onSeek: (Double) -> Void = { _ in }
    var onScrub: (Bool) -> Void = { _ in }
    private var startPct: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.delegate = self
        addGestureRecognizer(tap)
        let pan = AxisLockedScrubRecognizer(target: self, action: #selector(handlePan))
        pan.delegate = self
        addGestureRecognizer(pan)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        let h: CGFloat = 3
        let line = CGRect(x: 0, y: bounds.midY - h / 2, width: bounds.width, height: h)
        ctx.setFillColor(restColor.cgColor)
        ctx.addPath(UIBezierPath(roundedRect: line, cornerRadius: h / 2).cgPath)
        ctx.fillPath()
        let p = CGFloat(max(0, min(1, progress)))
        if p > 0 {
            let done = CGRect(x: 0, y: line.minY, width: max(h, bounds.width * p), height: h)
            ctx.setFillColor(playedColor.cgColor)
            ctx.addPath(UIBezierPath(roundedRect: done, cornerRadius: h / 2).cgPath)
            ctx.fillPath()
        }
        if showsKnob {
            let k: CGFloat = 10
            let x = min(max(k / 2, bounds.width * p), bounds.width - k / 2)
            ctx.setFillColor(playedColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: x - k / 2, y: bounds.midY - k / 2, width: k, height: k))
        }
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        let w = max(1, bounds.width)
        onSeek(max(0, min(1, Double(g.location(in: self).x / w))))
    }

    @objc private func handlePan(_ g: AxisLockedScrubRecognizer) {
        let w = max(1, bounds.width)
        switch g.state {
        case .began:
            startPct = max(0, min(1, progress))
            VoiceScrubState.active = true
            onScrub(true)
            fallthrough
        case .changed:
            onSeek(max(0, min(1, startPct + Double(g.translation(in: self).x / w))))
        case .ended, .cancelled, .failed:
            VoiceScrubState.touchOnWaveform = false
            VoiceScrubState.active = false
            onScrub(false)
        default:
            break
        }
    }
}

extension MusicSeekBar: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// One track of an open playlist: a round cover with its play glyph and a small download badge,
/// the title over the artist, and a thin line under the words while it is the one playing.
final class MusicTrackRowView: UIView {
    let button = MusicPlayButton()
    let badge = UIImageView()
    let title = UILabel()
    let subtitle = UILabel()
    let line = MusicSeekBar()
    var onTap: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        button.glyphSize = 13
        button.isUserInteractionEnabled = false   // the whole row is the button
        addSubview(button)
        badge.contentMode = .scaleAspectFit
        addSubview(badge)
        title.lineBreakMode = .byTruncatingTail
        subtitle.lineBreakMode = .byTruncatingTail
        addSubview(title)
        addSubview(subtitle)
        line.isUserInteractionEnabled = false
        addSubview(line)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side: CGFloat = 40
        button.frame = CGRect(x: 0, y: (bounds.height - side) / 2, width: side, height: side)
        badge.frame = CGRect(x: button.frame.maxX - 14, y: button.frame.maxY - 14, width: 16, height: 16)
        let x = side + 10
        let w = max(1, bounds.width - x)
        let th = ceil(MessageRowLayout.musicTitleFont.lineHeight)
        let sh = ceil(MessageRowLayout.musicSubtitleFont.lineHeight)
        let top = (bounds.height - th - 2 - sh) / 2
        title.frame = CGRect(x: x, y: top, width: w, height: th)
        subtitle.frame = CGRect(x: x, y: top + th + 2, width: w, height: sh)
        line.frame = CGRect(x: x, y: bounds.height - 6, width: w, height: 6)
    }

    @objc private func tapped() { onTap() }
}

extension MusicTrackRowView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

final class MusicBubbleView: UIView {
    private let button = MusicPlayButton()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let seek = MusicSeekBar()
    private let timesLabel = UILabel()
    private let chevron = UIImageView()
    private let chevronDisc = UIView()
    private var rows: [MusicTrackRowView] = []
    /// The open playlist's tracks live in here: from the header's bottom to the last track's, and
    /// clipped. Opening or folding, its height eases with the bubble on the row's curve, so the
    /// tracks show top-down inside the growing bubble and never over the caption below them.
    private let rowsClip = UIView()

    private var body: BubbleBody.FileBody?
    private var music: BubbleBody.FileBody.Music?
    private var plan: MusicPlan?
    private var cid = ""
    private var tint: UIColor = .label
    private var bag = Set<AnyCancellable>()
    /// Download watchers, one per track url still to fetch.
    private var watching: [String: UUID] = [:]
    private var downloads: [String: MediaDownloadState] = [:]
    private var cached: [Bool] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(button)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isUserInteractionEnabled = false
        subtitleLabel.isUserInteractionEnabled = false
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        addSubview(seek)
        timesLabel.isUserInteractionEnabled = false
        addSubview(timesLabel)
        chevronDisc.layer.cornerRadius = 15
        chevronDisc.isUserInteractionEnabled = true
        addSubview(chevronDisc)
        chevron.contentMode = .center
        chevron.isUserInteractionEnabled = false
        chevronDisc.addSubview(chevron)
        rowsClip.clipsToBounds = true
        addSubview(rowsClip)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedChevron))
        chevronDisc.addGestureRecognizer(tap)

        button.onTap = { [weak self] in self?.tappedMain() }
        seek.onSeek = { [weak self] pct in
            guard let t = self?.music?.tracks.first else { return }
            VoiceNotePlayer.shared.seek(pct, id: t.id)
        }
        seek.onScrub = { on in VoiceNotePlayer.shared.setScrubbing(on) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ f: BubbleBody.FileBody, plan: MusicPlan, tint: UIColor, cid: String, glass: Bool = false) {
        guard let mu = f.music else { return }
        let sameMessage = music?.messageId == mu.messageId
        // The chevron opened or folded THIS playlist (not a recycle, not a first draw): the rows
        // fade in or out while the row view eases the bubble to its new size.
        let toggled = sameMessage && music?.expanded != mu.expanded && window != nil
            && !UIAccessibility.isReduceMotionEnabled
        let oldRowCount = self.plan?.rows.count ?? 0
        var shownBefore: [Int] = []
        var clipFrom: CGRect?
        if toggled {
            for (i, r) in rows.enumerated() where i < oldRowCount && !r.isHidden { shownBefore.append(i) }
            clipFrom = Self.shownFrame(rowsClip)
            dropFoldSnaps()
            foldOut(rows: shownBefore.filter { $0 >= plan.rows.count })
        }
        body = f
        music = mu
        self.plan = plan
        self.cid = cid
        self.tint = tint
        if !sameMessage { stopWatching() }

        button.frame = plan.button
        button.usesGlass = glass
        button.square = mu.isPlaylist
        button.soft = mu.isPlaylist
        button.glyphSize = mu.isPlaylist ? 18 : 17
        button.tint = tint
        titleLabel.frame = plan.title
        subtitleLabel.frame = plan.subtitle

        seek.isHidden = plan.bar == nil
        timesLabel.isHidden = plan.times == nil
        if let r = plan.bar { seek.frame = r }
        if let r = plan.times { timesLabel.frame = r }
        seek.playedColor = tint
        seek.restColor = tint.withAlphaComponent(0.28)

        chevronDisc.isHidden = plan.chevron == nil
        if let r = plan.chevron {
            chevronDisc.frame = r
            // ⛔ ONE GLYPH THAT TURNS (owner 2026-11-21: mid-move the chevron looked like an "L" or a
            // clock hand, two symbols swapping while one spun). Always the down chevron; open, it is
            // turned half round. Bounds and centre, never `frame`, under a transform.
            chevron.bounds = CGRect(origin: .zero, size: r.size)
            chevron.center = CGPoint(x: r.width / 2, y: r.height / 2)
            chevronDisc.backgroundColor = glass ? .clear : tint.withAlphaComponent(0.14)
            PlainGlass.set(glass ? .neutral : nil, on: chevronDisc)
            chevron.image = UIImage(systemName: "chevron.down",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))?
                .withRenderingMode(.alwaysTemplate)
            chevron.tintColor = tint
            chevron.transform = mu.expanded ? CGAffineTransform(rotationAngle: .pi) : .identity
        }

        // The track rows, reused across configures, inside their clip (clip coordinates).
        let clipTop = plan.button.maxY
        let clipBottom = max(clipTop, plan.rows.last?.maxY ?? clipTop)
        rowsClip.frame = CGRect(x: 0, y: clipTop, width: bounds.width, height: clipBottom - clipTop)
        while rows.count < plan.rows.count {
            let r = MusicTrackRowView()
            rowsClip.addSubview(r)
            rows.append(r)
        }
        for (i, r) in rows.enumerated() {
            r.isHidden = i >= plan.rows.count
            guard i < plan.rows.count else { continue }
            r.frame = plan.rows[i].offsetBy(dx: 0, dy: -clipTop)
            r.button.usesGlass = glass
            r.button.tint = tint
            r.line.playedColor = tint
            r.line.restColor = tint.withAlphaComponent(0.2)
            r.onTap = { [weak self] in self?.tappedTrack(i) }
        }
        if toggled {
            if let clipFrom { moveClip(from: clipFrom) }
            foldIn(rows: (0..<plan.rows.count).filter { !shownBefore.contains($0) })
            spinChevron(opening: mu.expanded)
        }

        // Covers: the main button is the sealed thumbnail the sender attached (the cover chosen in
        // the send sheet), else the first song's own picture once its tags are read. Each playlist
        // track its own picture, else that cover.
        configureCovers(sameMessage: sameMessage)
        for t in mu.tracks { MusicMetaStore.shared.ensure(t) }
        refreshCached()
        watchDownloads()
        subscribe()
        paint()
    }

    /// `animated`: called from the tag store's change on a bubble already on screen. A button whose
    /// cover appears or changes then cross-fades (0.2 s) instead of switching in one frame: the tint
    /// disc into the picture, or the sender's thumbnail into the song's own art. The swap itself is
    /// still one atomic change, so there is never an empty frame between the old picture and the new.
    private func configureCovers(sameMessage: Bool, animated: Bool = false) {
        guard let mu = music, let first = mu.tracks.first else { return }
        let store = MusicMetaStore.shared
        let buttons: [MusicPlayButton] = [button] + rows.prefix(mu.tracks.count).map { $0.button }
        let before: [(Bool, UIImage?)] = animated ? buttons.map { ($0.hasCover, $0.cover.image) } : []
        defer {
            if animated {
                for (b, old) in zip(buttons, before)
                where b.window != nil && (b.hasCover != old.0 || b.cover.image !== old.1) {
                    Self.crossfade(b)
                }
            }
        }
        let mainRadius: CGFloat = mu.isPlaylist ? 8 : plan.map { $0.button.width / 2 } ?? 23
        // A single song's preview picture is the cover the sender chose in the send sheet (owner
        // 2026-11-21), else its own picture, so it wins over the tags read after the download.
        if showListCover(on: button.cover, radius: mainRadius, keepShown: sameMessage) {
            button.hasCover = true
        } else if let img = store.cover(first.id) {
            // A playlist sent without a cover (none chosen, no picture in the first song).
            showOwn(img, on: button)
        } else {
            if !sameMessage { button.cover.reset() }
            button.hasCover = false
        }
        for (i, r) in rows.enumerated() where i < mu.tracks.count {
            if let img = store.cover(mu.tracks[i].id) {
                showOwn(img, on: r.button)
            } else if mu.isPlaylist, showListCover(on: r.button.cover, radius: 20, keepShown: sameMessage) {
                r.button.hasCover = true
            } else {
                r.button.cover.reset()
                r.button.hasCover = false
            }
        }
    }

    /// A song's own picture, decoded by `MusicMetaStore`. Set only when it changes, so a repaint does
    /// not reset a picture that is already there.
    private func showOwn(_ img: UIImage, on b: MusicPlayButton) {
        if b.cover.image !== img {
            b.cover.reset()
            b.cover.image = img
        }
        b.hasCover = true
    }

    /// The message's sealed preview picture (the playlist's cover): my own bytes while it is sending,
    /// else the uploaded file. false when the message has none.
    ///
    /// `keepShown`: the same message reconfigured (its upload just ended, so the cover moves from my
    /// own bytes to the uploaded url). The picture already on screen stays up as the placeholder
    /// until the url's copy lands, instead of blanking for the length of a disk read.
    private func showListCover(on v: RowImageView, radius: CGFloat, keepShown: Bool = false) -> Bool {
        guard let f = body else { return false }
        if let local = f.localPreview, v.showLocalBytes(local) { return true }
        if let u = f.previewUrl, !u.isEmpty {
            v.configure(url: u, enc: f.previewEnc, cid: cid, cornerRadius: radius,
                        placeholder: keepShown ? v.image : nil)
            return true
        }
        return false
    }

    /// One cross-fade of whatever changed in `v`'s layer tree this turn (a cover arriving, a label's
    /// text). Added after the change in the same transaction, so it runs from the last frame drawn.
    private static func crossfade(_ v: UIView, duration: CFTimeInterval = 0.2) {
        let t = CATransition()
        t.type = .fade
        t.duration = duration
        t.timingFunction = CAMediaTimingFunction(name: .easeOut)
        v.layer.add(t, forKey: "fariin.crossfade")
    }

    private func subscribe() {
        bag.removeAll()
        VoiceNotePlayer.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.paintIfChanged() }
            .store(in: &bag)
        MusicMetaStore.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let onScreen = self.window != nil
                let metaBefore = self.paintedMeta
                self.configureCovers(sameMessage: true, animated: onScreen)
                self.refreshCached()
                self.paint(animated: onScreen)
                if onScreen { self.fadeLabelsForNewMeta(since: metaBefore) }
            }
            .store(in: &bag)
    }

    private func refreshCached() {
        cached = (music?.tracks ?? []).map { MusicFiles.cachedFile($0) != nil }
    }

    private func watchDownloads() {
        guard let mu = music else { return }
        for (i, t) in mu.tracks.enumerated() where !t.url.isEmpty && watching[t.url] == nil {
            guard i >= cached.count || !cached[i] else { continue }
            let url = t.url
            watching[url] = MediaDownloads.shared.observe(url) { [weak self] state in
                guard let self else { return }
                self.downloads[url] = state
                if case .done = state { self.refreshCached(); if let m = self.music { m.tracks.forEach { MusicMetaStore.shared.ensure($0) } } }
                self.paint(animated: self.window != nil)
            }
        }
    }

    private func stopWatching() {
        for (url, id) in watching { MediaDownloads.shared.stopObserving(url, id) }
        watching = [:]
        downloads = [:]
    }

    // MARK: - Painting

    private struct PaintState: Equatable {
        var current: String
        var playing: Bool
        var loading: String
        var failed: String
        var progress: Double
        var duration: Double?
    }
    private var painted: PaintState?

    private func paintState() -> PaintState {
        let p = VoiceNotePlayer.shared
        let ids = music?.tracks.map(\.id) ?? []
        let current = ids.contains(p.messageId) ? p.messageId : ""
        return PaintState(current: current, playing: !current.isEmpty && p.isPlaying(current),
                          loading: ids.first(where: { p.isLoading($0) }) ?? "",
                          failed: ids.first(where: { p.loadFailed($0) }) ?? "",
                          progress: current.isEmpty ? (ids.first.map { p.progress(for: $0) } ?? 0) : p.progress(for: current),
                          duration: current.isEmpty ? nil : p.duration(for: current))
    }

    private func paintIfChanged() {
        guard paintState() != painted else { return }
        paint(animated: window != nil)
    }

    private var secondary: UIColor {
        // White belongs to the strong bubble; the soft one's ink is dark (2026-12-25).
        (music?.isMe ?? false) && tint == BubblePalette.myText ? UIColor.white.withAlphaComponent(0.78) : .secondaryLabel
    }

    private func attr(_ s: String, _ font: UIFont, _ color: UIColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    }

    private func sizeLabel(_ bytes: Int) -> String {
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return bytes > 0 ? "\(bytes) B" : ""
    }

    /// Which tracks had their tags read when `paint` last ran, by track. The tag store's sink compares
    /// against it to find the songs whose text has just changed from the file name to the real one.
    private var paintedMeta: [Bool] = []

    /// The title, artist and length of a song whose tags were just read cross-fade (0.2 s) from the
    /// file name and size, instead of all changing in one frame. Only the tracks that went from no
    /// tags to tags; the 20 Hz playback paints never come here.
    private func fadeLabelsForNewMeta(since old: [Bool]) {
        guard let mu = music else { return }
        for (i, has) in paintedMeta.enumerated() where has && !(i < old.count && old[i]) {
            if i == 0 && !mu.isPlaylist {
                for l in [titleLabel, subtitleLabel, timesLabel] where !l.isHidden { Self.crossfade(l) }
            }
            if i < rows.count, !rows[i].isHidden {
                Self.crossfade(rows[i].title)
                Self.crossfade(rows[i].subtitle)
            }
        }
    }

    /// `animated`: a player, download or tag change on a bubble that is on screen. Only what appears
    /// or goes (a track's download badge, its progress line) fades; `configure` never animates.
    private func paint(animated: Bool = false) {
        guard let f = body, let mu = music, let first = mu.tracks.first else { return }
        let st = paintState()
        painted = st
        let store = MusicMetaStore.shared
        paintedMeta = mu.tracks.map { store.meta($0.id) != nil }
        let uploading = f.uploading

        // The main button: a song's play button, or the playlist's cover.
        let mainId = st.current.isEmpty ? first.id : st.current
        let mainDownload = mu.tracks.first(where: { $0.id == mainId }).flatMap { downloads[$0.url] }
        // ⛔ AN OPEN PLAYLIST SHOWS A TRACK'S STATE ON THAT TRACK'S ROW ONLY (owner 2026-11-21,
        // screenshot: tapping a row's download ringed the cover at the top too, two buttons saying
        // the same thing). Open, the cover keeps its picture with a plain glyph: the "now playing"
        // bars while a song of it plays, else play. Folded, the cover stands for the playlist and
        // carries the ring and the pause of the song it is playing, as before.
        if mu.isPlaylist && mu.expanded {
            button.busy = uploading
            button.fraction = nil
            button.setDark(st.playing || (uploading && !button.square), animated: animated)
            if st.playing {
                button.symbol = "waveform"
            } else if button.hasCover || !st.current.isEmpty || st.progress > 0 {
                button.symbol = "play.fill"
            } else {
                button.symbol = "music.note.list"
            }
        } else {
            button.busy = uploading || st.loading == mainId
            button.fraction = (st.loading == mainId) ? mainDownload?.fraction : nil
            button.setDark(st.playing || (!button.square && (button.busy || button.fraction != nil)), animated: animated)
            if !st.failed.isEmpty, st.failed == mainId, !button.busy {
                button.symbol = "exclamationmark.triangle"
            } else if st.playing {
                button.symbol = "pause.fill"
            } else if !st.current.isEmpty || st.progress > 0 || button.hasCover {
                button.symbol = "play.fill"
            } else {
                button.symbol = mu.isPlaylist ? "music.note.list" : "music.note"
            }
        }

        if mu.isPlaylist {
            titleLabel.attributedText = attr(mu.title.isEmpty ? "Playlist" : mu.title,
                                             MessageRowLayout.musicTitleFont, tint)
            subtitleLabel.attributedText = attr("Playlist · \(mu.tracks.count) songs",
                                                MessageRowLayout.musicSubtitleFont, secondary)
        } else {
            let meta = store.meta(first.id)
            titleLabel.attributedText = attr(first.title ?? meta?.title ?? first.plainTitle, MessageRowLayout.musicTitleFont, tint)
            let artist = first.artist ?? meta?.artist ?? (meta != nil ? "Unknown artist" : sizeLabel(first.fileSize))
            subtitleLabel.attributedText = attr(artist, MessageRowLayout.musicSubtitleFont, secondary)
            let total = st.duration ?? meta.map(\.duration).flatMap { $0 > 0 ? $0 : nil }
            seek.progress = st.progress
            seek.showsKnob = !st.current.isEmpty || st.progress > 0
            let times: String
            if let total {
                times = (!st.current.isEmpty || st.progress > 0)
                    ? "\(MusicFiles.clock(total * st.progress)) / \(MusicFiles.clock(total))"
                    : MusicFiles.clock(total)
            } else {
                times = ""
            }
            timesLabel.attributedText = attr(times, UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular), secondary)
        }

        // The open playlist's tracks.
        for (i, r) in rows.enumerated() where !r.isHidden && i < mu.tracks.count {
            let t = mu.tracks[i]
            let meta = store.meta(t.id)
            let isCurrent = st.current == t.id
            r.title.attributedText = attr(t.title ?? meta?.title ?? t.plainTitle, MessageRowLayout.musicTitleFont,
                                          isCurrent ? tint : tint.withAlphaComponent(0.95))
            let sub: String
            if isCurrent, let total = st.duration {
                sub = "\(MusicFiles.clock(total * st.progress)) / \(MusicFiles.clock(total))"
            } else {
                sub = t.artist ?? meta?.artist ?? (meta != nil ? "Unknown artist" : sizeLabel(t.fileSize))
            }
            r.subtitle.attributedText = attr(sub, MessageRowLayout.musicSubtitleFont, secondary)
            let loading = st.loading == t.id
            r.button.busy = uploading || loading
            r.button.fraction = loading ? downloads[t.url]?.fraction : nil
            r.button.setDark((isCurrent && st.playing) || r.button.busy || r.button.fraction != nil,
                             animated: animated)
            if st.failed == t.id, !loading {
                r.button.symbol = "exclamationmark.triangle"
            } else if isCurrent && st.playing {
                r.button.symbol = "pause.fill"
            } else if isCurrent || r.button.hasCover {
                r.button.symbol = "play.fill"
            } else {
                r.button.symbol = "music.note"
            }
            let here = i < cached.count && cached[i]
            r.badge.setShownFading(!(here || loading || uploading || t.url.isEmpty), animated: animated)
            r.badge.image = UIImage(systemName: "arrow.down.circle.fill")
            r.badge.tintColor = tint
            // The arrow is cut out of the filled circle; the opposite colour behind it shows it.
            r.badge.backgroundColor = MusicPlayButton.contrasting(with: tint.resolvedColor(with: traitCollection))
            r.badge.layer.cornerRadius = 8
            r.badge.clipsToBounds = true
            r.line.setShownFading(isCurrent, animated: animated)
            r.line.progress = isCurrent ? st.progress : 0
        }
    }

    // MARK: - Taps

    /// The song's button, or the playlist's cover: play or pause whatever of this message is loaded,
    /// else start from the first track.
    private func tappedMain() {
        guard let f = body, let mu = music, !f.uploading else { return }
        let p = VoiceNotePlayer.shared
        if let i = mu.tracks.firstIndex(where: { $0.id == p.messageId }) {
            play(i)
        } else {
            play(0)
        }
    }

    private func tappedTrack(_ i: Int) {
        guard let f = body, !f.uploading else { return }
        play(i)
    }

    private func play(_ i: Int) {
        guard let mu = music, mu.tracks.indices.contains(i) else { return }
        let t = mu.tracks[i]
        let playable = { (x: MusicTrackRef) in !x.url.isEmpty || MusicFiles.cachedFile(x) != nil }
        guard playable(t) else { return }
        let next = Array(mu.tracks.dropFirst(i + 1)).filter(playable)
        VoiceNotePlayer.shared.toggleMusic(t, next: next, cid: cid, isMe: mu.isMe)
    }

    @objc private func tappedChevron() {
        guard let mu = music else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        MusicPlaylistUI.toggle(mu.messageId)
    }

    // MARK: - Open / fold motion
    //
    // The row view eases the bubble (and this view's bounds) from the old size to the new one on the
    // list's curve, and the list slides the posts around it. Here: the tracks' clip (`rowsClip`)
    // eases its height on the same curve, so the tracks are uncovered top-down inside the growing
    // bubble and covered again bottom-up as it shrinks, always above the caption, which rides the
    // bubble's bottom (owner 2026-11-21: the tracks were drawn over the caption). Opening, each new
    // track also fades in and drops a few points into place, a beat after the one above it;
    // folding, pictures of the tracks fade and lift inside the closing clip. Keys start with
    // "reaction" so a recycle drops them with the rest of the row's motion
    // (`MessageRowView.dropReactionAnimations`).

    /// Pictures of folded rows still fading out, so a recycle or the next toggle can take them away.
    private var foldSnaps: [UIView] = []

    /// Where the clip is drawn: mid-move, the frame in flight, so a second tap starts from there.
    private static func shownFrame(_ v: UIView) -> CGRect {
        guard v.layer.animation(forKey: "reaction.music.clip.size") != nil,
              let p = v.layer.presentation() else { return v.frame }
        return p.frame
    }

    /// The clip's top stays under the header; its height eases from `old` to the new one.
    private func moveClip(from old: CGRect) {
        let new = rowsClip.frame
        guard abs(old.height - new.height) > 0.5 || abs(old.minY - new.minY) > 0.5 else { return }
        let size = CABasicAnimation(keyPath: "bounds.size")
        size.fromValue = NSValue(cgSize: old.size)
        size.duration = MessageRowView.reactionDuration
        size.timingFunction = MessageRowView.reactionCurve
        rowsClip.layer.add(size, forKey: "reaction.music.clip.size")
        let pos = CABasicAnimation(keyPath: "position")
        pos.fromValue = NSValue(cgPoint: CGPoint(x: old.midX, y: old.midY))
        pos.duration = MessageRowView.reactionDuration
        pos.timingFunction = MessageRowView.reactionCurve
        rowsClip.layer.add(pos, forKey: "reaction.music.clip.position")
    }

    private func dropFoldSnaps() {
        let snaps = foldSnaps
        foldSnaps.removeAll()
        snaps.forEach { $0.removeFromSuperview() }
    }

    private func foldIn(rows fresh: [Int]) {
        let now = CACurrentMediaTime()
        for (n, i) in fresh.enumerated() where i < rows.count {
            let l = rows[i].layer
            let start = now + 0.035 * Double(min(n, 6))
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = Float(0)
            fade.toValue = Float(1)
            fade.duration = 0.25
            fade.beginTime = start
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            l.add(fade, forKey: "reaction.music.fade")
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = CGFloat(-8)
            slide.toValue = CGFloat(0)
            slide.duration = MessageRowView.reactionDuration
            slide.beginTime = start
            slide.fillMode = .backwards
            slide.timingFunction = MessageRowView.reactionCurve
            l.add(slide, forKey: "reaction.music.slide")
        }
    }

    /// The tracks a fold takes away leave as pictures inside the clip, where they were drawn: they
    /// fade and lift a little while the clip closes over them from the bottom.
    private func foldOut(rows gone: [Int]) {
        for i in gone where i < rows.count {
            let r = rows[i]
            guard !r.isHidden, let snap = r.snapshotView(afterScreenUpdates: false) else { continue }
            snap.frame = r.frame
            snap.isUserInteractionEnabled = false
            rowsClip.addSubview(snap)
            foldSnaps.append(snap)
            let lift = CABasicAnimation(keyPath: "transform.translation.y")
            lift.fromValue = CGFloat(0)
            lift.toValue = CGFloat(-8)
            lift.duration = MessageRowView.reactionDuration
            lift.timingFunction = MessageRowView.reactionCurve
            lift.fillMode = .forwards
            lift.isRemovedOnCompletion = false
            snap.layer.add(lift, forKey: "reaction.music.lift")
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
                snap.alpha = 0
            } completion: { [weak self] _ in
                snap.removeFromSuperview()
                self?.foldSnaps.removeAll { $0 === snap }
            }
        }
    }

    /// ONE chevron turning half round on a spring with no bounce (owner 2026-11-21), down to up when
    /// opening and back the same way when folding. The model transform is already the end state
    /// (`configure`); a second tap mid-turn starts from the angle on screen.
    private func spinChevron(opening: Bool) {
        let key = "reaction.music.chevron"
        var from: CGFloat = opening ? 0 : .pi
        if chevron.layer.animation(forKey: key) != nil,
           let n = chevron.layer.presentation()?.value(forKeyPath: "transform.rotation.z") as? NSNumber {
            var v = CGFloat(n.doubleValue)
            if v < -0.01 { v += 2 * .pi }   // a half turn reads back as -pi as well as pi
            from = min(max(v, 0), .pi)
        }
        let a = CASpringAnimation(perceptualDuration: 0.35, bounce: 0)
        a.keyPath = "transform.rotation.z"
        a.fromValue = from
        a.toValue = opening ? CGFloat.pi : CGFloat(0)
        a.duration = a.settlingDuration
        chevron.layer.add(a, forKey: key)
    }

    // MARK: - Touch ownership

    /// Only the controls take a finger, and each one stamps the voice controls' clock so the chat's
    /// double-tap reaction and its keyboard dismiss leave the tap alone (`VoiceBubbleView.controlTouch`).
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        var controls: [UIView] = [button, seek, chevronDisc]
        controls.append(contentsOf: rows.filter { !$0.isHidden }.map { $0 as UIView })
        for v in controls where !v.isHidden {
            let local = convert(point, to: v)
            // The seek line is thin; its touch rect is the plan's 18pt band, already its frame.
            if v.bounds.contains(local) {
                if event != nil { VoiceBubbleView.controlTouch.last = Date() }
                return v.hitTest(local, with: event) ?? v
            }
        }
        return nil
    }

    func prepareForReuse() {
        bag.removeAll()
        stopWatching()
        body = nil
        music = nil
        painted = nil
        button.cover.reset()
        button.hasCover = false
        button.resetRing()
        seek.progress = 0
        for r in rows { r.button.cover.reset(); r.button.hasCover = false; r.button.resetRing() }
        // An open or fold still moving belongs to the message that made it.
        dropFoldSnaps()
        rowsClip.layer.removeAllAnimations()
        chevron.layer.removeAllAnimations()
    }
}

extension UIView {
    /// Shows or hides a small piece of a bubble (a badge, a line, a dot). Animated: a 0.2 s alpha
    /// fade, hidden only once the fade ends, so it never vanishes in one frame. Not animated (cell
    /// configure, off screen): at once, with any fade in flight dropped and the alpha restored.
    /// "Shown" is the model state, so a 20 Hz repaint asking for what is already under way does
    /// nothing.
    func setShownFading(_ on: Bool, animated: Bool, duration: TimeInterval = 0.2) {
        guard animated, window != nil else {
            if isHidden == !on && alpha == 1 { return }   // already exactly that
            layer.removeAnimation(forKey: "opacity")
            alpha = 1
            isHidden = !on
            return
        }
        guard on != (!isHidden && alpha > 0.01) else { return }
        if on, isHidden {
            alpha = 0
            isHidden = false
        }
        UIView.animate(withDuration: duration, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = on ? 1 : 0
        } completion: { _ in
            // Not brought back meanwhile: hide it, and leave the alpha ready for the next show.
            guard self.alpha < 0.01 else { return }
            self.isHidden = true
            self.alpha = 1
        }
    }
}
