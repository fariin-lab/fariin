import UIKit

/// The "Post hidden" panel that replaces a For you row after Not Interested (newsfeed SPEC 6.4,
/// ANIMATIONS 12). Asking phase: "Post hidden" / "Tell us more?" with Undo, then two choices:
///   "Don't show posts from <channel>"  -> `onHideChannel` (hide_channel; phase .channelHidden)
///   "Don't show posts like this"       -> `onHidePost`    (keeps the dislike only; phase .postHidden)
/// A choice plays the success haptic and switches to the done phase AT ONCE (the store's answer later
/// sets the same phase, which is then a no-op). Undo plays the selection tap and calls `onUndo`.
///
/// The panel is one height in both phases (`height(width:)`: 192 pt at the default text size, taller
/// with larger Dynamic Type, capped at 1.6x), so the list never re-lays it out when the phase changes;
/// it does re-measure on a text size change. L2 places it in the row slot of `NewsItem.hidden` and calls:
///   • `playLensIn()` right after the row swap (it waits the 0.08 s itself);
///   • `update(_:animated:)` when the store's state for this row changes;
///   • `playLeave(completion:)` at `NewsHiddenMotion.panelLeaveDelay(otherRows:)` after a choice.
/// The other steps of the flow (row fade, staggered channel fades, Undo return) are in `NewsHiddenMotion`.
final class NewsHiddenPanelView: UIView {
    private(set) var state: NewsHiddenState
    private let onHideChannel: () -> Void
    private let onHidePost: () -> Void
    private let onUndo: () -> Void

    /// Row height of the panel at the default text size, both phases (8 + card 176 + 8).
    static let panelHeight: CGFloat = 192
    /// Row height for the current text size (both phases).
    static func height(width: CGFloat) -> CGFloat { 16 + Metrics(scale: textScale()).cardHeight }

    /// Dynamic Type factor for the panel's text and rows, 1 at the default size, at most 1.6.
    static func textScale(_ traits: UITraitCollection? = nil) -> CGFloat {
        let m = UIFontMetrics(forTextStyle: .subheadline)
        let v = traits.map { m.scaledValue(for: 100, compatibleWith: $0) } ?? m.scaledValue(for: 100)
        return max(1, min(1.6, v / 100))
    }

    /// The card's vertical layout at a text scale; at 1 it is 14 + 20 + 2 + 18 + 10 + 44 + 8 + 44 + 16 = 176.
    fileprivate struct Metrics {
        let title: CGFloat, subtitle: CGFloat, choice: CGFloat
        init(scale s: CGFloat) {
            title = ceil(20 * s)
            subtitle = ceil(18 * s)
            choice = ceil(44 * s)
        }
        var subtitleY: CGFloat { 14 + title + 2 }
        var firstChoiceY: CGFloat { subtitleY + subtitle + 10 }
        var secondChoiceY: CGFloat { firstChoiceY + choice + 8 }
        var cardHeight: CGFloat { secondChoiceY + choice + 16 }
    }

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: size, weight: weight),
                                                             maximumPointSize: size * 1.6)
    }

    private let card = UIView()
    private let asking = UIView()
    private let doneView = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let undoButton = UIButton(type: .system)
    private let channelChoice = NewsHiddenChoiceButton(symbol: "eye.slash")
    private let postChoice = NewsHiddenChoiceButton(symbol: "hand.thumbsdown")
    private let checkmark = UIImageView()
    private let doneLabel = UILabel()
    /// The 6 pt blurred copies the panel lays over its card (lens-in) and over its asking half (a
    /// choice): iOS has no public blur filter for one view, so a blurred picture crossfades instead.
    private static let blurCoverTag = 0x4E_48_42
    static let blurRadius: CGFloat = 6

    init(state: NewsHiddenState, onHideChannel: @escaping () -> Void,
         onHidePost: @escaping () -> Void, onUndo: @escaping () -> Void) {
        self.state = state
        self.onHideChannel = onHideChannel
        self.onHidePost = onHidePost
        self.onUndo = onUndo
        super.init(frame: .zero)
        build()
        render(animated: false)
    }

    required init?(coder: NSCoder) { return nil }

    // MARK: Building

    private func build() {
        backgroundColor = .clear
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        addSubview(card)
        card.addSubview(asking)
        card.addSubview(doneView)

        titleLabel.text = "Post hidden"
        titleLabel.font = Self.font(15, .semibold)
        titleLabel.textColor = .label
        titleLabel.adjustsFontForContentSizeCategory = true
        asking.addSubview(titleLabel)

        subtitleLabel.text = "Tell us more?"
        subtitleLabel.font = Self.font(13, .regular)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        asking.addSubview(subtitleLabel)

        undoButton.setTitle("Undo", for: .normal)
        undoButton.titleLabel?.font = Self.font(15, .semibold)
        undoButton.titleLabel?.adjustsFontForContentSizeCategory = true
        undoButton.setTitleColor(.fariinAction, for: .normal)
        undoButton.contentHorizontalAlignment = .right
        undoButton.accessibilityLabel = "Undo, show the post again"
        undoButton.addAction(UIAction { [weak self] _ in self?.undoTapped() }, for: .touchUpInside)
        asking.addSubview(undoButton)

        channelChoice.setTitle("Don't show posts from \(state.post.channel.title)")
        channelChoice.addAction(UIAction { [weak self] _ in self?.choose(.channelHidden) }, for: .touchUpInside)
        asking.addSubview(channelChoice)

        postChoice.setTitle("Don't show posts like this")
        postChoice.addAction(UIAction { [weak self] _ in self?.choose(.postHidden) }, for: .touchUpInside)
        asking.addSubview(postChoice)

        let cfg = UIImage.SymbolConfiguration(pointSize: 28, weight: .regular)
        checkmark.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: cfg)
        checkmark.tintColor = .fariinAction
        checkmark.contentMode = .center
        doneView.addSubview(checkmark)

        doneLabel.font = Self.font(15, .semibold)
        doneLabel.adjustsFontForContentSizeCategory = true
        doneLabel.textColor = .label
        doneLabel.textAlignment = .center
        doneLabel.numberOfLines = 2
        doneLabel.lineBreakMode = .byTruncatingMiddle
        doneView.addSubview(doneLabel)
        doneView.isAccessibilityElement = true
        doneView.accessibilityTraits = .staticText

        // A text size change re-lays the rows out (the list re-measures `height(width:)` itself).
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (v: NewsHiddenPanelView, _: UITraitCollection) in
            v.setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        card.frame = CGRect(x: 16, y: 8, width: max(0, w - 32), height: max(0, bounds.height - 16))
        let cw = card.bounds.width
        asking.bounds = card.bounds
        asking.center = CGPoint(x: card.bounds.midX, y: card.bounds.midY)
        doneView.bounds = card.bounds
        doneView.center = CGPoint(x: card.bounds.midX, y: card.bounds.midY)

        let s = Self.textScale(traitCollection)
        let m = Metrics(scale: s)
        let undoW = ceil(80 * s)
        titleLabel.frame = CGRect(x: 16, y: 14, width: max(0, cw - 32 - undoW), height: m.title)
        undoButton.frame = CGRect(x: cw - 16 - undoW, y: 2, width: undoW, height: max(44, m.title + 24))
        subtitleLabel.frame = CGRect(x: 16, y: m.subtitleY, width: max(0, cw - 32), height: m.subtitle)
        channelChoice.frame = CGRect(x: 12, y: m.firstChoiceY, width: max(0, cw - 24), height: m.choice)
        postChoice.frame = CGRect(x: 12, y: m.secondChoiceY, width: max(0, cw - 24), height: m.choice)

        let ch = card.bounds.height
        let doneH = ceil(40 * s)
        checkmark.frame = CGRect(x: 0, y: ch / 2 - 34 - (doneH - 40) / 2, width: cw, height: 32)
        doneLabel.frame = CGRect(x: 24, y: ch / 2 + 4 - (doneH - 40) / 2, width: max(0, cw - 48), height: doneH)
    }

    // MARK: State

    /// The store's state for this row. A phase already shown (set at the tap) changes nothing.
    func update(_ newState: NewsHiddenState, animated: Bool) {
        let changed = newState.phase != state.phase || newState.post.channel.title != state.post.channel.title
        state = newState
        guard changed else { return }
        channelChoice.setTitle("Don't show posts from \(state.post.channel.title)")
        render(animated: animated)
    }

    private func choose(_ phase: NewsHiddenState.Phase) {
        guard state.phase == .asking else { return }
        Haptics.notify(.success)
        state.phase = phase
        render(animated: true)
        if phase == .channelHidden {
            // The store records the channel's title for the Hidden Channels page (hiddenChannelList).
            onHideChannel()
        } else {
            onHidePost()
        }
    }

    private func undoTapped() {
        guard state.phase == .asking else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        onUndo()
    }

    /// ANIMATIONS 12.8 - 12.10: the asking half leaves (0.4 smooth), the done half comes in from 0.92,
    /// the checkmark pops from 0.7 (spring 0.5, bounce 0.35). Reduce Motion: fades only.
    private func render(animated: Bool) {
        let isDone = state.phase != .asking
        switch state.phase {
        case .asking: doneLabel.text = nil
        case .channelHidden: doneLabel.text = "Posts from \(state.post.channel.title) hidden"
        case .postHidden: doneLabel.text = "We'll show fewer posts like this"
        }
        doneView.accessibilityLabel = doneLabel.text
        asking.isUserInteractionEnabled = !isDone
        asking.accessibilityElementsHidden = isDone
        doneView.accessibilityElementsHidden = !isDone
        asking.viewWithTag(Self.blurCoverTag)?.removeFromSuperview()
        guard animated else {
            asking.alpha = isDone ? 0 : 1
            doneView.alpha = isDone ? 1 : 0
            doneView.transform = .identity
            checkmark.transform = .identity
            return
        }
        let rm = NewsMotion.reduceMotion
        // 12.8: the asking half blurs 0 -> 6 as it fades (the blurred copy inside it comes up while
        // the half goes down; kept under Reduce Motion, a blur is not motion).
        let askingBlur = isDone ? blurCover(of: asking) : nil
        if let askingBlur {
            askingBlur.alpha = 0
            asking.addSubview(askingBlur)
        }
        if isDone {
            doneView.alpha = 0
            doneView.transform = rm ? .identity : CGAffineTransform(scaleX: 0.92, y: 0.92)
            checkmark.transform = rm ? .identity : CGAffineTransform(scaleX: 0.7, y: 0.7)
        }
        UIView.animate(springDuration: 0.4, bounce: 0, initialSpringVelocity: 0, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            self.asking.alpha = isDone ? 0 : 1
            askingBlur?.alpha = 1
            self.doneView.alpha = isDone ? 1 : 0
            self.doneView.transform = .identity
        }, completion: nil)
        if isDone && !rm {
            UIView.animate(springDuration: 0.5, bounce: 0.35, initialSpringVelocity: 0, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                self.checkmark.transform = .identity
            }, completion: nil)
        }
        if isDone { UIAccessibility.post(notification: .announcement, argument: doneLabel.text) }
    }

    // MARK: Motion attach points

    /// ANIMATIONS 12.4: 0.08 s after the rows change, opacity 0 -> 1 and scale 0.94 -> 1 on the lens
    /// spring (0.5 s, bounce 0.3). Reduce Motion: no scale. Call once, right after the swap.
    /// VoiceOver: the row that had focus is gone, so focus moves to "Post hidden" as the panel lands.
    func playLensIn() {
        let rm = NewsMotion.reduceMotion
        // 12.5: the card's content unblurs 6 -> 0 on a 0.5 s smooth spring (no bounce, so the blur
        // never goes past sharp), 0.08 s after the swap like the lens. The same under Reduce Motion.
        card.viewWithTag(Self.blurCoverTag)?.removeFromSuperview()
        // A cell just made has not sized the panel yet: its cell lays it out first.
        var host: UIView? = self
        while let v = host, !(v is UICollectionViewCell) { host = v.superview }
        (host ?? self).layoutIfNeeded()
        layoutIfNeeded()
        let cover = blurCover(of: card)
        if let cover {
            cover.alpha = 1
            card.addSubview(cover)
        }
        card.alpha = 0
        card.transform = rm ? .identity : CGAffineTransform(scaleX: 0.94, y: 0.94)
        UIView.animate(springDuration: 0.5, bounce: 0, initialSpringVelocity: 0,
                       delay: NewsHiddenMotion.lensDelay,
                       options: [.allowUserInteraction], animations: {
            cover?.alpha = 0
        }, completion: { _ in
            cover?.removeFromSuperview()
        })
        UIView.animate(springDuration: 0.5, bounce: rm ? 0 : 0.3, initialSpringVelocity: 0,
                       delay: NewsHiddenMotion.lensDelay,
                       options: [.allowUserInteraction], animations: {
            self.card.alpha = 1
            self.card.transform = .identity
        }, completion: { [weak self] _ in
            guard let self, self.window != nil, self.state.phase == .asking else { return }
            UIAccessibility.post(notification: .layoutChanged, argument: self.titleLabel)
        })
    }

    /// A 6 pt blurred picture of `view`, sized to it, tagged so the next use replaces it. Not an
    /// accessibility element and never touchable.
    private func blurCover(of view: UIView) -> UIImageView? {
        guard let img = NewsMorphRender.blurred(NewsMorphRender.image(of: view, scale: 1),
                                                radius: Self.blurRadius) else { return nil }
        let v = UIImageView(image: img)
        v.tag = Self.blurCoverTag
        v.frame = view.bounds
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        v.accessibilityElementsHidden = true
        return v
    }

    /// ANIMATIONS 12.12 / 12.13: the card fades from where it is NOW (its presented opacity and scale,
    /// even mid lens-in) over 0.16 s easeOut, then `completion` (the list removes the row on
    /// `NewsMotion.rows`).
    /// The card has faded out (`playLeave` ran: Undo, or the panel leaving). A panel like that is
    /// never shown again; the cell makes a fresh one (owner 2026-12-08: Not interested, Undo, Not
    /// interested again left an empty space where the faded panel was reused).
    var hasLeft: Bool { card.alpha < 0.01 && card.layer.animationKeys()?.isEmpty != false }

    func playLeave(completion: @escaping () -> Void) {
        let shown = card.layer.presentation()
        let alphaNow = CGFloat(shown?.opacity ?? Float(card.alpha))
        let transformNow = shown.map { CATransform3DGetAffineTransform($0.transform) } ?? card.transform
        card.layer.removeAllAnimations()
        card.alpha = alphaNow
        card.transform = transformNow
        UIView.animate(withDuration: NewsHiddenMotion.fadeDuration, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState]) {
            self.card.alpha = 0
        } completion: { _ in
            completion()
        }
    }
}

/// One of the panel's two choices: icon + 15 pt text on a quiet rounded plate, 44 tall. Press: alpha
/// 0.8, scale 0.97 on a 0.25 s spring with damping 0.7 (ANIMATIONS 12.6).
private final class NewsHiddenChoiceButton: UIControl {
    private let icon = UIImageView()
    private let title = UILabel()

    init(symbol: String) {
        super.init(frame: .zero)
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        icon.image = UIImage(systemName: symbol, withConfiguration: cfg)
        icon.tintColor = .label
        icon.contentMode = .center
        addSubview(icon)
        title.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .regular),
                                                                          maximumPointSize: 15 * 1.6)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .label
        title.lineBreakMode = .byTruncatingMiddle
        addSubview(title)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { return nil }

    func setTitle(_ text: String) {
        title.text = text
        accessibilityLabel = text
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = CGRect(x: 12, y: 0, width: 24, height: bounds.height)
        title.frame = CGRect(x: 44, y: 0, width: max(0, bounds.width - 44 - 12), height: bounds.height)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let on = isHighlighted
            // Reduce Motion: the dim only, no shrink.
            let shrink = on && !NewsMotion.reduceMotion
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.7, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = on ? 0.8 : 1
                self.transform = shrink ? CGAffineTransform(scaleX: 0.97, y: 0.97) : .identity
            }
        }
    }
}

/// The steps of the Not Interested flow around the panel (newsfeed SPEC 6.4, ANIMATIONS 12), for the
/// list (L2) to run on its rows. Times in seconds.
///
/// `fadeOut` and `undoReturn` take a view INSIDE the swipe controller's `content` wrapper (never the
/// wrapper itself: `NewsSwipeController` owns its transform and its close spring keeps ticking for
/// about 0.5 s after a Not Interested swipe, which would wipe the +12 pt rise).
///
/// The "<channel> hidden" toast with Undo (SPEC 6.4 step 4) is the STORE's toast (`NewsForYouStore.toast`,
/// set by `hideChannel(from:)` after the panel leaves). Draw only that one, with `NewsUndoToast.show`
/// and Undo -> `performToastAction`; this file shows no toast of its own (one hide, one toast).
@MainActor enum NewsHiddenMotion {
    /// 12.2: the post row's content fades 1 -> 0 over 0.16 s easeOut.
    static let fadeDuration: TimeInterval = 0.16
    /// 12.3: the panel replaces the row 0.16 s after Not Interested (rows ride `NewsMotion.rows`).
    static let swapDelay: TimeInterval = 0.16
    /// 12.4: the panel's lens-in starts 0.08 s after the swap.
    static let lensDelay: TimeInterval = 0.08
    /// 12.11: the channel's i-th other visible post starts fading at 0.45 + 0.12 i.
    static func channelRowFadeStart(index i: Int) -> TimeInterval { 0.45 + 0.12 * Double(i) }
    /// 12.12: the panel leaves at max(1.7, 0.45 + 0.12 n + 0.6) after a choice (n = other rows faded).
    static func panelLeaveDelay(otherRows n: Int) -> TimeInterval { max(1.7, 0.45 + 0.12 * Double(n) + 0.6) }
    /// 12.13: Undo -> the panel fades 0.16 s, the post returns 0.08 s later.
    static let undoReturnDelay: TimeInterval = 0.16 + 0.08
    /// 12.13: the returning post rises from +12 pt.
    static let undoRise: CGFloat = 12
    /// 12.13: the gap between the panel's fade ending and the post's rise.
    static let returnGap: TimeInterval = 0.08

    /// 12.2 on a row's inner content view: alpha to 0 over 0.16 s easeOut, then `completion`.
    /// `blurID` (the post's id; nil for a No Screenshots channel's row, never drawn outside the
    /// secure canvas, and for the floating avatar): the content also blurs 0 -> 6 pt as it fades, a
    /// blurred copy coming up inside it. The copy carries the lens cover's tag, so the list drops it
    /// when the cell is reused for another row (`playEntrance`) or the post comes back (Undo).
    static func fadeOut(_ view: UIView, blurID: String? = nil, completion: (() -> Void)? = nil) {
        var cover: UIImageView?
        if let blurID, view.alpha > 0.01,
           let img = NewsMorphRender.blurred(NewsMorphRender.image(of: view, scale: 1),
                                             radius: NewsHiddenPanelView.blurRadius) {
            view.viewWithTag(NewsRowEntrance.lensCoverTag)?.removeFromSuperview()
            let v = UIImageView(image: img)
            v.tag = NewsRowEntrance.lensCoverTag
            v.accessibilityIdentifier = "fade-" + blurID
            v.frame = view.bounds
            v.alpha = 0
            v.isUserInteractionEnabled = false
            v.isAccessibilityElement = false
            view.addSubview(v)
            cover = v
        }
        UIView.animate(withDuration: fadeDuration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            view.alpha = 0
            cover?.alpha = 1
        } completion: { _ in
            completion?()
        }
    }

    /// 12.13 on the restored row's content: opacity 0 -> 1 and up from +12 pt on `NewsMotion.appear`
    /// (smooth 0.45 s). Reduce Motion: fade only. The selection haptic is played by the panel's Undo.
    /// `delay`: the list passes `returnGap` (0.08 s after the panel's 0.16 s fade).
    static func undoReturn(_ view: UIView, delay: TimeInterval = 0) {
        // The blurred copy left by the fade-out (12.2) goes; the post returns sharp.
        if let cover = view.viewWithTag(NewsRowEntrance.lensCoverTag),
           cover.accessibilityIdentifier?.hasPrefix("fade-") == true {
            cover.removeFromSuperview()
        }
        let rm = NewsMotion.reduceMotion
        view.alpha = 0
        view.transform = rm ? .identity : CGAffineTransform(translationX: 0, y: undoRise)
        UIView.animate(springDuration: 0.45, bounce: 0, initialSpringVelocity: 0, delay: delay,
                       options: [.allowUserInteraction], animations: {
            view.alpha = 1
            view.transform = .identity
        }, completion: nil)
    }
}
