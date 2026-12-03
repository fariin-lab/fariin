import UIKit

// THE READER'S FLOATING CHROME (SPEC.md 4.2.3, 11.1). Nothing here is a bar:
//   • a round glass X over the cover, always there while the hero is on screen;
//   • the glass capsule (back | avatar in its reading ring + channel name, then the title | Aa | more)
//     pinned at the BOTTOM above the home indicator (owner 2026-12-03, it covered the text at the top);
//     it fades in once the hero has scrolled away, slides down out of the way while reading down and
//     comes back on a small scroll up;
//   • the reading ring left alone as a 34 pt glass circle (bottom left) while the capsule is away;
//   • the "4 min left" pill at the bottom while scrolling, the "Updated by the channel" pill, the
//     "Picking up where you left off" pill and a short toast ("Link copied").
// The controller owns the numbers (scroll, progress); this view only places and animates.

@MainActor protocol ArticleReaderChromeDelegate: AnyObject {
    func chromeClose()
    func chromeScrollToTop()
    func chromeShowContents()
    func chromeShowSettings(from source: UIView)
    func chromeMoreMenu() -> UIMenu
    func chromeShowNewVersion()
    func chromeStartOver()
}

/// Our icon when the asset exists (I16 draws them), else the system glyph of the same meaning.
enum ArticleIcons {
    static func image(_ asset: String, system: String, size: CGFloat = 17, weight: UIImage.SymbolWeight = .semibold) -> UIImage? {
        if let own = UIImage(named: asset) { return own.withRenderingMode(.alwaysTemplate) }
        return UIImage(systemName: system, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))
    }
}

/// The channel's photo inside the reading ring. The ring fills clockwise in the accent.
final class ArticleRingView: UIView {
    let avatar = UIImageView()
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()
    private let avatarSize: CGFloat
    private let ringWidth: CGFloat
    private let gap: CGFloat

    var progress: CGFloat = 0 {
        didSet {
            let p = min(max(progress, 0), 1)
            guard abs(p - oldValue) > 0.0005 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fill.strokeEnd = p
            CATransaction.commit()
        }
    }

    var accent: UIColor = ArticleColor.fariinAccent {
        didSet { fill.strokeColor = accent.cgColor }
    }

    var trackColor: UIColor = UIColor.label.withAlphaComponent(0.12) {
        didSet { track.strokeColor = trackColor.cgColor }
    }

    init(avatarSize: CGFloat, ringWidth: CGFloat = 2, gap: CGFloat = 3) {
        self.avatarSize = avatarSize
        self.ringWidth = ringWidth
        self.gap = gap
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for l in [track, fill] {
            l.fillColor = UIColor.clear.cgColor
            l.lineWidth = ringWidth
            l.lineCap = .round
            layer.addSublayer(l)
        }
        track.strokeColor = trackColor.cgColor
        fill.strokeColor = accent.cgColor
        fill.strokeEnd = 0
        avatar.contentMode = .scaleAspectFill
        avatar.clipsToBounds = true
        avatar.layer.cornerCurve = .continuous
        avatar.backgroundColor = UIColor.secondarySystemFill
        addSubview(avatar)
    }

    required init?(coder: NSCoder) { fatalError() }

    var side: CGFloat { avatarSize + 2 * (gap + ringWidth) }

    override var intrinsicContentSize: CGSize { CGSize(width: side, height: side) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        avatar.frame = CGRect(x: c.x - avatarSize / 2, y: c.y - avatarSize / 2, width: avatarSize, height: avatarSize)
        // A channel's photo is a squircle (owner 2026-10-29).
        avatar.layer.cornerRadius = avatarSize * 0.3
        let r = avatarSize / 2 + gap + ringWidth / 2
        let path = UIBezierPath(arcCenter: c, radius: r, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true)
        track.path = path.cgPath
        fill.path = path.cgPath
    }
}

final class ArticleReaderChrome: UIView {
    weak var delegate: ArticleReaderChromeDelegate?

    // MARK: Views

    let closeButton = ArticleReaderChrome.circleButton()
    private let capsule = ArticleReaderChrome.glass()
    private let backButton = UIButton(type: .system)
    let ring = ArticleRingView(avatarSize: 28)
    private let nameLabel = UILabel()
    private let titleLabel = UILabel()
    private let centerHit = UIView()
    let aaButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)
    private let floatingRing = ArticleReaderChrome.glass()
    /// Owner 2026-12-03: the ••• stays on screen while the capsule is tucked (Edit lives there).
    private let floatingMore = ArticleReaderChrome.glass()
    private let floatingMoreButton = UIButton(type: .system)
    let smallRing = ArticleRingView(avatarSize: 22, ringWidth: 2, gap: 2)
    private let minutesPill = ArticleReaderChrome.glass(interactive: false)
    private let minutesLabel = UILabel()
    private let updatePill = ArticleReaderChrome.glass()
    private let updateButton = UIButton(type: .system)
    private let resumePill = ArticleReaderChrome.glass()
    private let resumeLabel = UILabel()
    private let startOverButton = UIButton(type: .system)
    private let toast = ArticleReaderChrome.glass(interactive: false)
    private let toastLabel = UILabel()

    // MARK: State the controller sets

    /// 0 = the hero is on screen (X only), 1 = the hero has scrolled away (capsule).
    private(set) var reveal: CGFloat = 0
    /// The capsule slid away while reading down.
    private(set) var tucked = false
    /// 0 = the channel name in the capsule, 1 = the article title.
    private var titleProgress: CGFloat = 0
    private var minutesHideWork: DispatchWorkItem?
    private var toastHideWork: DispatchWorkItem?
    private var resumeHideWork: DispatchWorkItem?
    private var updateShown = false
    private var contentsAvailable = false

    private static let capsuleHeight: CGFloat = 44
    private static let sideInset: CGFloat = 16
    private static let topGap: CGFloat = 8
    /// Inside the sheet (owner 2026-12-02) there is no status bar above the reader: the top safe
    /// inset is 0 and the bar would sit 8 pt under the sheet's rounded corner, where the corner
    /// clips the round X. A little more room there; under a status bar, 8 pt as before.
    private static let sheetTopGap: CGFloat = 14

    /// Where the X and the capsule start, from the top of the reader. The controller measures its
    /// reveal and its scroll-to-heading line from the same edge, so it asks here.
    static func barTop(safeTop: CGFloat) -> CGFloat {
        safeTop + (safeTop < 1 ? sheetTopGap : topGap)
    }

    /// The bottom of the X.
    static func barBottom(safeTop: CGFloat) -> CGFloat { barTop(safeTop: safeTop) + capsuleHeight }

    /// Gap under the bottom capsule: above the home indicator, or a little more with no indicator.
    private static let bottomGap: CGFloat = 8
    private static let bareBottomGap: CGFloat = 16

    /// Where the bottom capsule starts, from the bottom of the reader.
    static func capsuleBottomOffset(safeBottom: CGFloat) -> CGFloat {
        // Owner 2026-12-03: the bar is system-positioned UI, so it sits down in the bottom safe area
        // (just above the home indicator, the way the system's own bottom bars do), not floating
        // above it with the article showing underneath.
        // Only an iPhone's home-indicator inset (34) has room for that. A smaller one (iPads at 20,
        // the sheet in Split View, Slide Over or Stage Manager) puts the bar ON the indicator, so
        // there it sits above the whole inset (bughunt-1203 M2).
        if safeBottom < 1 { return bareBottomGap }
        if safeBottom >= 30 { return max(bottomGap, safeBottom - 14) }
        return safeBottom + bottomGap
    }

    /// The room the bottom capsule takes, measured up from the bottom edge (safe area included), so
    /// the end of the article can scroll clear of it.
    static func bottomClearance(safeBottom: CGFloat) -> CGFloat {
        capsuleBottomOffset(safeBottom: safeBottom) + capsuleHeight
    }

    // MARK: Building

    static func glass(interactive: Bool = true) -> UIVisualEffectView {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = interactive
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .capsule()
        return v
    }

    /// A 44 pt round glass button holding one glyph.
    static func circleButton() -> UIButton {
        var config = UIButton.Configuration.glass()
        config.cornerStyle = .capsule
        config.contentInsets = .zero
        let b = UIButton(configuration: config)
        return b
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        closeButton.configuration?.image = ArticleIcons.image("ic_close", system: "xmark", size: 16, weight: .bold)
        closeButton.accessibilityLabel = "Close"
        closeButton.addAction(UIAction { [weak self] _ in self?.delegate?.chromeClose() }, for: .primaryActionTriggered)
        addSubview(closeButton)

        // The capsule.
        capsule.alpha = 0
        addSubview(capsule)
        let c = capsule.contentView
        backButton.setImage(ArticleIcons.image("ic_back", system: "chevron.left", size: 17, weight: .semibold), for: .normal)
        backButton.accessibilityLabel = "Back"
        backButton.addAction(UIAction { [weak self] _ in self?.delegate?.chromeClose() }, for: .primaryActionTriggered)
        c.addSubview(backButton)
        c.addSubview(ring)
        for l in [nameLabel, titleLabel] {
            l.font = .systemFont(ofSize: 15, weight: .semibold)
            l.lineBreakMode = .byTruncatingTail
            l.isUserInteractionEnabled = false
            c.addSubview(l)
        }
        titleLabel.alpha = 0
        // The middle of the capsule: tap = back to the top; long-press = Contents (3+ headings).
        centerHit.backgroundColor = .clear
        centerHit.isAccessibilityElement = true
        centerHit.accessibilityTraits = .button
        centerHit.accessibilityLabel = "Scroll to top"
        centerHit.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(centerTapped)))
        centerHit.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(centerHeld(_:))))
        c.addSubview(centerHit)
        aaButton.setImage(ArticleIcons.image("ic_text_style", system: "textformat.size", size: 17, weight: .semibold), for: .normal)
        aaButton.accessibilityLabel = "Text settings"
        aaButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.delegate?.chromeShowSettings(from: self.aaButton)
        }, for: .primaryActionTriggered)
        c.addSubview(aaButton)
        moreButton.setImage(ArticleIcons.image("ic_more", system: "ellipsis", size: 17, weight: .semibold), for: .normal)
        moreButton.accessibilityLabel = "More"
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.delegate?.chromeMoreMenu().children ?? [])
        }])
        c.addSubview(moreButton)

        // The ring alone, while the capsule is tucked away.
        floatingRing.alpha = 0
        floatingRing.contentView.addSubview(smallRing)
        floatingRing.isAccessibilityElement = true
        floatingRing.accessibilityTraits = .button
        floatingRing.accessibilityLabel = "Show controls"
        floatingRing.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(ringTapped)))
        addSubview(floatingRing)

        // The ••• alone, on the right, while the capsule is tucked away: same menu.
        floatingMore.alpha = 0
        floatingMoreButton.setImage(ArticleIcons.image("ic_more", system: "ellipsis", size: 17, weight: .semibold), for: .normal)
        floatingMoreButton.tintColor = .label
        floatingMoreButton.accessibilityLabel = "More"
        floatingMoreButton.showsMenuAsPrimaryAction = true
        floatingMoreButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.delegate?.chromeMoreMenu().children ?? [])
        }])
        floatingMore.contentView.addSubview(floatingMoreButton)
        addSubview(floatingMore)

        // "4 min left".
        minutesPill.alpha = 0
        minutesPill.isUserInteractionEnabled = false
        minutesPill.accessibilityElementsHidden = true
        minutesLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        minutesLabel.textAlignment = .center
        minutesPill.contentView.addSubview(minutesLabel)
        addSubview(minutesPill)

        // "Updated by the channel. Show new version".
        updatePill.alpha = 0
        updatePill.isHidden = true
        updateButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        updateButton.setTitle("Updated by the channel. Show new version", for: .normal)
        updateButton.titleLabel?.lineBreakMode = .byTruncatingTail
        updateButton.addAction(UIAction { [weak self] _ in self?.delegate?.chromeShowNewVersion() }, for: .primaryActionTriggered)
        updatePill.contentView.addSubview(updateButton)
        addSubview(updatePill)

        // "Picking up where you left off" + Start over.
        resumePill.alpha = 0
        resumePill.isHidden = true
        resumeLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        resumeLabel.text = "Picking up where you left off"
        resumePill.contentView.addSubview(resumeLabel)
        startOverButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        startOverButton.setTitle("Start over", for: .normal)
        startOverButton.addAction(UIAction { [weak self] _ in
            self?.hideResume()
            self?.delegate?.chromeStartOver()
        }, for: .primaryActionTriggered)
        resumePill.contentView.addSubview(startOverButton)
        addSubview(resumePill)

        toast.alpha = 0
        toast.isUserInteractionEnabled = false
        toastLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        toastLabel.textAlignment = .center
        toastLabel.numberOfLines = 2
        toast.contentView.addSubview(toastLabel)
        addSubview(toast)
    }

    required init?(coder: NSCoder) { fatalError() }

    // Touches between the floating pieces go to the article underneath.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    // MARK: Content

    func setChannel(name: String, accent: UIColor) {
        nameLabel.text = name
        ring.accent = accent
        smallRing.accent = accent
        aaButton.tintColor = .label
        moreButton.tintColor = .label
        backButton.tintColor = .label
        updateButton.tintColor = accent
        startOverButton.tintColor = accent
        setNeedsLayout()
    }

    func setTitle(_ title: String) {
        titleLabel.text = title
        setNeedsLayout()
    }

    func setAvatar(_ image: UIImage?) {
        ring.avatar.image = image
        smallRing.avatar.image = image
    }

    func setContentsAvailable(_ on: Bool) {
        contentsAvailable = on
        centerHit.accessibilityHint = on ? "Hold to see the contents" : nil
    }

    func setProgress(_ p: CGFloat) {
        ring.progress = p
        smallRing.progress = p
    }

    /// The hero's share of the screen: 0 while it is up, 1 once it has scrolled away (over 80 pt).
    /// `titleProgress`: the channel name gives way to the title over the next 120 pt.
    func setReveal(_ r: CGFloat, titleProgress t: CGFloat) {
        let r = min(max(r, 0), 1)
        let t = min(max(t, 0), 1)
        guard abs(r - reveal) > 0.001 || abs(t - titleProgress) > 0.001 else { return }
        reveal = r
        titleProgress = t
        applyVisibility(animated: false)
    }

    /// Slides the capsule away (reading down) or brings it back.
    func setTucked(_ on: Bool, animated: Bool = true) {
        guard on != tucked else { return }
        tucked = on
        applyVisibility(animated: animated)
    }

    /// The capsule's row is empty (tucked, or not revealed yet): the minutes pill drops into it.
    private var rowFree = true

    private func applyVisibility(animated: Bool) {
        let free = tucked || reveal < 0.5
        let relayout = free != rowFree
        rowFree = free
        let apply = {
            if relayout {
                self.setNeedsLayout()
                self.layoutIfNeeded()
            }
            let shown = self.reveal * (self.tucked ? 0 : 1)
            self.capsule.alpha = shown
            self.capsule.transform = self.tucked ? CGAffineTransform(translationX: 0, y: 20) : .identity
            self.closeButton.alpha = 1 - self.reveal
            self.closeButton.isUserInteractionEnabled = self.reveal < 0.5
            self.capsule.isUserInteractionEnabled = shown > 0.5
            self.floatingRing.alpha = self.tucked ? self.reveal : 0
            self.floatingRing.isUserInteractionEnabled = self.tucked && self.reveal > 0.5
            self.floatingMore.alpha = self.floatingRing.alpha
            self.floatingMore.isUserInteractionEnabled = self.floatingRing.isUserInteractionEnabled
            self.nameLabel.alpha = 1 - self.titleProgress
            self.titleLabel.alpha = self.titleProgress
        }
        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(springDuration: 0.35, bounce: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
        } else if animated {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
        } else {
            apply()
        }
    }

    // MARK: Pills

    /// "4 min left" / "Finished" while scrolling; fades 1.2 s after the scroll stops.
    func showMinutes(_ text: String) {
        guard !UIAccessibility.isVoiceOverRunning else { return }
        if minutesLabel.text != text {
            minutesLabel.text = text
            setNeedsLayout()
            layoutIfNeeded()
        }
        minutesHideWork?.cancel()
        if minutesPill.alpha < 1 {
            minutesPill.transform = minutesPill.alpha == 0 ? CGAffineTransform(translationX: 0, y: 6) : minutesPill.transform
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.minutesPill.alpha = 1
                self.minutesPill.transform = .identity
            }
        }
    }

    /// "Quoted part · 4 min left" after the reader opened on a quote (SPEC 11.7): the same pill, held
    /// for `seconds` with no scroll. A scroll after it shows the plain minutes again.
    func showHeld(_ text: String, seconds: TimeInterval) {
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: text)
            return
        }
        showMinutes(text)
        minutesHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideMinutes() }
        minutesHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func scrollStopped() {
        minutesHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideMinutes() }
        minutesHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func hideMinutes() {
        minutesHideWork?.cancel()
        guard minutesPill.alpha > 0 else { return }
        UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.minutesPill.alpha = 0
        }
    }

    func setUpdateShown(_ on: Bool) {
        guard on != updateShown else { return }
        updateShown = on
        if on { updatePill.isHidden = false }
        setNeedsLayout()
        layoutIfNeeded()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) {
            self.updatePill.alpha = on ? 1 : 0
        } completion: { _ in
            if !self.updateShown { self.updatePill.isHidden = true }
        }
    }

    /// Shown for 1.5 s after reopening an article left part-read more than an hour ago.
    func showResume() {
        resumePill.isHidden = false
        setNeedsLayout()
        layoutIfNeeded()
        UIView.animate(withDuration: 0.2) { self.resumePill.alpha = 1 }
        resumeHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideResume() }
        resumeHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func hideResume() {
        resumeHideWork?.cancel()
        UIView.animate(withDuration: 0.3, animations: { self.resumePill.alpha = 0 }) { _ in
            if self.resumePill.alpha == 0 { self.resumePill.isHidden = true }
        }
    }

    func showToast(_ text: String) {
        toastLabel.text = text
        setNeedsLayout()
        layoutIfNeeded()
        UIAccessibility.post(notification: .announcement, argument: text)
        UIView.animate(withDuration: 0.2) { self.toast.alpha = 1 }
        toastHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.3) { self?.toast.alpha = 0 }
        }
        toastHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    // MARK: Actions

    @objc private func centerTapped() { delegate?.chromeScrollToTop() }

    @objc private func centerHeld(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, contentsAvailable else { return }
        Haptics.impact(.light)
        delegate?.chromeShowContents()
    }

    @objc private func ringTapped() { setTucked(false) }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let safe = safeAreaInsets
        let w = bounds.width
        let top = Self.barTop(safeTop: safe.top)
        let h = Self.capsuleHeight
        let left = safe.left + Self.sideInset
        let right = w - safe.right - Self.sideInset

        closeButton.frame = CGRect(x: right - 44, y: top, width: 44, height: 44)

        // The capsule sits at the bottom; the X stays top right over the hero.
        let capsuleY = bounds.height - Self.capsuleBottomOffset(safeBottom: safe.bottom) - h
        // bounds + center, not frame: the capsule carries a slide transform while tucked.
        capsule.bounds = CGRect(x: 0, y: 0, width: max(0, right - left), height: h)
        capsule.center = CGPoint(x: left + max(0, right - left) / 2, y: capsuleY + h / 2)
        let cw = capsule.bounds.width
        backButton.frame = CGRect(x: 0, y: 0, width: 44, height: h)
        let ringSide = ring.side
        ring.frame = CGRect(x: 44, y: (h - ringSide) / 2, width: ringSide, height: ringSide)
        moreButton.frame = CGRect(x: cw - 44, y: 0, width: 44, height: h)
        aaButton.frame = CGRect(x: cw - 88, y: 0, width: 44, height: h)
        let labelX = ring.frame.maxX + 8
        let labelW = max(0, aaButton.frame.minX - 4 - labelX)
        nameLabel.frame = CGRect(x: labelX, y: 0, width: labelW, height: h)
        titleLabel.frame = nameLabel.frame
        centerHit.frame = CGRect(x: ring.frame.minX, y: 0, width: max(0, aaButton.frame.minX - ring.frame.minX), height: h)

        floatingRing.frame = CGRect(x: left, y: capsuleY + (h - 34) / 2, width: 34, height: 34)
        floatingMore.frame = CGRect(x: right - 34, y: capsuleY + (h - 34) / 2, width: 34, height: 34)
        floatingMoreButton.frame = floatingMore.bounds
        let sr = smallRing.side
        smallRing.frame = CGRect(x: (34 - sr) / 2, y: (34 - sr) / 2, width: sr, height: sr)

        // The bottom pills stand 10 pt above the capsule's row.
        let pillBase = capsuleY - 10
        let mw = ceil(minutesLabel.intrinsicContentSize.width) + 28
        minutesPill.bounds = CGRect(x: 0, y: 0, width: mw, height: 32)
        // While the capsule is away the pill sits in its row (next to the lone ring), not up in the text.
        minutesPill.center = CGPoint(x: w / 2, y: rowFree ? capsuleY + h / 2 : pillBase - 16)
        minutesLabel.frame = minutesPill.bounds

        let maxPill = min(w - 2 * Self.sideInset - safe.left - safe.right, 420)
        let uw = min(maxPill, ceil(updateButton.intrinsicContentSize.width) + 32)
        updatePill.frame = CGRect(x: (w - uw) / 2, y: top + h + 10, width: uw, height: 36)
        updateButton.frame = updatePill.bounds.insetBy(dx: 12, dy: 0)

        let rl = ceil(resumeLabel.intrinsicContentSize.width)
        let rb = ceil(startOverButton.intrinsicContentSize.width)
        let rw = min(maxPill, rl + rb + 16 + 14 + 14)
        resumePill.frame = CGRect(x: (w - rw) / 2, y: pillBase - 36 - 44, width: rw, height: 36)
        resumeLabel.frame = CGRect(x: 14, y: 0, width: max(0, rw - rb - 14 - 14 - 16), height: 36)
        startOverButton.frame = CGRect(x: rw - 14 - rb, y: 0, width: rb, height: 36)

        let tw = min(maxPill, ceil(toastLabel.intrinsicContentSize.width) + 32)
        toast.frame = CGRect(x: (w - tw) / 2, y: pillBase - 44 - 48, width: tw, height: 40)
        toastLabel.frame = toast.bounds.insetBy(dx: 12, dy: 0)
    }
}
