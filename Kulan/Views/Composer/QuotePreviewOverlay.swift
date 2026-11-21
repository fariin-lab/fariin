import UIKit

/// ⛔ THE QUOTE PREVIEW (2026-11-21, approved design boards P1/P2). Tapping the quote bar above the
/// field opens the post exactly as it will be sent, drawn by the chat's own row (`MessageRowCell`,
/// as Tag Search draws posts), in a glass card that grows out of the bar, the way a context-menu
/// preview does. Not a sheet: it is a view in the chat's own window, so nothing takes first
/// responder and the keyboard, when it is up, stays up; the card sits in the space above it.
///
/// The eye (only for a post with a photo, video or album) hides the quoted text: the post's media
/// then goes as my own media with the channel's name on a chip (`quote.mediaOnly`). The ✕, Done
/// and a tap on the dimmed chat all close it and keep the choice.
@MainActor
final class QuotePreviewOverlay: UIView {
    struct Content {
        var card: QuoteCard
        var mediaOnly: Bool
        var text: String
        var authorId: String
        /// The name over the bubble: mine, or the channel's when I post in my channel.
        var authorName: String
        var hostCid: String
        var verifiedFor: (String) -> Bool = { _ in false }
    }

    /// The one on screen, so the chat can push typed words and the server's card into it.
    private(set) static weak var current: QuotePreviewOverlay?

    var onToggle: (Bool) -> Void = { _ in }
    var onClosed: () -> Void = {}

    private var content: Content
    private weak var source: UIView?

    private enum M {
        static let side: CGFloat = 16
        static let corner: CGFloat = 36
        static let pad: CGFloat = 14
        static let padBottom: CGFloat = 16
        static let topRow: CGFloat = 40
        static let gap: CGFloat = 14
        static let gutter: CGFloat = 46
        static let eye: CGFloat = 38
        static let done: CGFloat = 50
        static let doneInset: CGFloat = 24
        static let edge: CGFloat = 12
        static var chrome: CGFloat { pad + topRow + gap + gap + done + padBottom }
    }

    private let dim = UIView()
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let card: UIVisualEffectView = {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = true
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .uniformCorners(radius: .fixed(M.corner))
        v.clipsToBounds = true
        return v
    }()
    private let closeGlass = QuotePreviewOverlay.glassCircle()
    private let closeButton = UIButton(type: .system)
    private let note = UILabel()
    private let scroll = UIScrollView()
    private let row = MessageRowCell(frame: .zero)
    private let eyeGlass = QuotePreviewOverlay.glassCircle()
    private let eyeButton = UIButton(type: .system)
    private let done = UIButton(type: .system)
    /// Follows the keyboard's top (`keyboardLayoutGuide`); the card is laid out above it.
    private let keyboardSpacer = UIView()
    private var rowHeight: CGFloat = 0
    private var rowWidth: CGFloat = 0
    private var dismissing = false

    private static func glassCircle() -> UIVisualEffectView {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = true
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .capsule()
        return v
    }

    // MARK: - Present / dismiss

    /// Grows the card out of `source` (the quote bar) in `window`. Any card already up goes first.
    @discardableResult
    static func present(in window: UIWindow, from source: UIView, content: Content) -> QuotePreviewOverlay {
        current?.dismiss(animated: false)
        let v = QuotePreviewOverlay(content: content, source: source)
        v.frame = window.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(v)
        current = v
        v.setNeedsLayout()
        v.layoutIfNeeded()
        v.animateIn()
        return v
    }

    private init(content: Content, source: UIView) {
        self.content = content
        self.source = source
        super.init(frame: .zero)
        accessibilityViewIsModal = true

        dim.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        blur.alpha = 0
        blur.isUserInteractionEnabled = false
        addSubview(blur)
        addSubview(dim)
        let tap = UITapGestureRecognizer(target: self, action: #selector(closeTapped))
        dim.addGestureRecognizer(tap)

        keyboardSpacer.translatesAutoresizingMaskIntoConstraints = false
        keyboardSpacer.isUserInteractionEnabled = false
        keyboardSpacer.isHidden = true
        addSubview(keyboardSpacer)
        NSLayoutConstraint.activate([
            keyboardSpacer.topAnchor.constraint(equalTo: topAnchor),
            keyboardSpacer.leadingAnchor.constraint(equalTo: leadingAnchor),
            keyboardSpacer.widthAnchor.constraint(equalToConstant: 1),
            keyboardSpacer.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
        ])

        addSubview(card)

        let symbols = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: symbols), for: .normal)
        closeButton.tintColor = .label
        closeButton.accessibilityLabel = "Close"
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeGlass.contentView.addSubview(closeButton)
        card.contentView.addSubview(closeGlass)

        note.font = .systemFont(ofSize: 14)
        note.textColor = .secondaryLabel
        note.textAlignment = .center
        note.numberOfLines = 2
        note.adjustsFontSizeToFitWidth = true
        note.minimumScaleFactor = 0.85
        card.contentView.addSubview(note)

        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.backgroundColor = .clear
        row.isUserInteractionEnabled = false
        scroll.addSubview(row)
        card.contentView.addSubview(scroll)

        eyeButton.tintColor = .label
        eyeButton.addTarget(self, action: #selector(eyeTapped), for: .touchUpInside)
        eyeGlass.contentView.addSubview(eyeButton)
        card.contentView.addSubview(eyeGlass)

        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = .fariinAction
        cfg.baseForegroundColor = .onFariinAction
        cfg.cornerStyle = .capsule
        var title = AttributedString("Done")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        cfg.attributedTitle = title
        done.configuration = cfg
        done.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        card.contentView.addSubview(done)

        refreshChrome()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func animateIn() {
        let start = sourceTransform()
        card.transform = start
        card.alpha = 0
        dim.alpha = 0
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            self.dim.alpha = 1
            self.blur.alpha = 0.35
        }
        // The context-menu spring: out of the bar, a little overshoot, settled in about 0.42 s.
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.card.transform = .identity
            self.card.alpha = 1
        }
    }

    /// Closes the card back into the bar. The choice (hidden or not) is already the chat's.
    func dismiss(animated: Bool) {
        guard !dismissing else { return }
        dismissing = true
        if Self.current === self { Self.current = nil }
        let finish = { [weak self] in
            guard let self else { return }
            self.removeFromSuperview()
            self.onClosed()
        }
        guard animated, window != nil else { finish(); return }
        isUserInteractionEnabled = false
        let end = sourceTransform()
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: {
            self.card.transform = end
            self.card.alpha = 0
            self.dim.alpha = 0
            self.blur.alpha = 0
        }, completion: { _ in finish() })
    }

    /// The card's transform that puts it small, over the quote bar (its centre on the bar's).
    private func sourceTransform() -> CGAffineTransform {
        let to = card.center
        var from = CGPoint(x: bounds.midX, y: bounds.maxY - 80)
        if let s = source, s.window != nil { from = s.convert(CGPoint(x: s.bounds.midX, y: s.bounds.midY), to: self) }
        let scale: CGFloat = 0.2
        return CGAffineTransform(translationX: from.x - to.x, y: from.y - to.y).scaledBy(x: scale, y: scale)
    }

    // MARK: - Live content

    /// The words in the field, as typed (the chat pushes each change).
    func setText(_ text: String) {
        guard text != content.text else { return }
        content.text = text
        rebuildRow()
        setNeedsLayout()
    }

    /// The server's card for the quote landed (its picture, its final text).
    func setCard(_ card: QuoteCard) {
        guard card != content.card else { return }
        content.card = card
        refreshChrome()
        rebuildRow()
        setNeedsLayout()
    }

    private var hasMedia: Bool { ["photo", "video", "album"].contains(content.card.kind) }

    private func refreshChrome() {
        let name = content.card.heading
        if content.mediaOnly && hasMedia {
            let what = content.card.kind == "video" ? "the video" : (content.card.kind == "album" ? "the photos" : "the photo")
            note.text = "Your followers will see \(what) with \(name)'s name on it"
        } else {
            note.text = "Your followers will see the full post from \(name)"
        }
        eyeGlass.isHidden = !hasMedia
        let symbols = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        // The eye says what a tap does: slashed while the text shows (tap hides it), open while hidden.
        eyeButton.setImage(UIImage(systemName: content.mediaOnly ? "eye" : "eye.slash", withConfiguration: symbols), for: .normal)
        eyeButton.accessibilityLabel = content.mediaOnly ? "Show quote text" : "Hide quote text"
    }

    /// The post as it will be sent, through the chat's own builder and layout.
    private func rebuildRow() {
        guard rowWidth > 0 else { return }
        let dark = traitCollection.userInterfaceStyle == .dark
        let typed = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholder = typed.isEmpty
        var msg = Message(localText: placeholder ? "Your words appear here" : typed, authorId: content.authorId,
                          clientId: "quote-preview", replyTo: nil, sendState: .sending)
        msg.sendState = nil
        msg.quoteId = ""   // the card comes from `quoteFixed`; nothing is asked of the server
        msg.quoteMediaOnly = content.mediaOnly && hasMedia ? true : nil
        let name = content.authorName
        // A group's received row (left, the name inside): the look of a post, with no photo lane.
        var ctx = MessageRowContext(
            me: "", cid: "", isGroup: true, isChannel: false,
            channelTitle: "", channelVerified: false,
            channelReactionsOn: false, channelCanReact: false,
            dark: dark, selecting: false, wasSelecting: false, selectedIds: [],
            highlightId: nil, firstUnreadId: nil, chatColor: nil,
            onWallpaper: false, wallpaperBlur: nil,
            otherLastReadMillis: 0, iBlocked: false,
            searchTerm: "",
            nameFor: { _ in name }, avatarFor: { _ in nil },
            resolveOriginal: { _ in nil })
        ctx.quoteFixed = content.card
        ctx.channelVerifiedFor = content.verifiedFor
        guard var model = MessageRowModelBuilder.model(
            for: msg, at: 0, ctx: ctx, isFirstInCluster: true, isLastInCluster: true,
            dateHeader: nil, topSpacing: 0) else { return }
        if case .bubble(var b) = model.content {
            if var s = b.sender {
                s.nameOnly = true
                s.showsAvatar = false
                s.avatarUrl = nil
                b.sender = s
            }
            if placeholder {
                switch b.body {
                case .text(var t): t.placeholder = true; b.body = .text(t)
                case .media(var m): m.caption?.placeholder = true; b.body = .media(m)
                case .album(var a): a.caption?.placeholder = true; b.body = .album(a)
                default: break
                }
            }
            model.content = .bubble(b)
        }
        let plan = MessageRowLayout.plan(model, width: rowWidth)
        rowHeight = plan.height
        row.frame = CGRect(x: 0, y: 0, width: rowWidth, height: plan.height)
        row.configure(model, plan: plan, cid: content.hostCid)
        row.setOnScreen(true)
        scroll.contentSize = CGSize(width: rowWidth, height: plan.height)
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        dim.frame = bounds
        blur.frame = bounds
        layoutCard()
    }

    private func layoutCard() {
        let cardW = max(1, bounds.width - M.side * 2)
        let previewW = cardW - M.pad * 2
        let wantRowW = max(1, previewW - M.gutter)
        if wantRowW != rowWidth {
            rowWidth = wantRowW
            rebuildRow()
        }
        // Above the keyboard when it is up, above the home bar when not.
        let keyboardTop = keyboardSpacer.frame.maxY > 0 ? keyboardSpacer.frame.maxY : bounds.height - safeAreaInsets.bottom
        let bottom = min(keyboardTop, bounds.height - safeAreaInsets.bottom) - M.edge
        let top = safeAreaInsets.top + M.edge
        let room = max(80, bottom - top - M.chrome)
        let previewH = min(rowHeight, room)
        let cardH = M.chrome + previewH

        // Bounds and centre, never the frame: the card may be mid-spring (a transform).
        card.bounds = CGRect(x: 0, y: 0, width: cardW, height: cardH)
        card.center = CGPoint(x: bounds.midX, y: max(top, bottom - cardH) + cardH / 2)

        var y = M.pad
        closeGlass.frame = CGRect(x: M.pad, y: y, width: M.topRow, height: M.topRow)
        closeButton.frame = closeGlass.bounds
        let noteX = M.pad + M.topRow + 10
        note.frame = CGRect(x: noteX, y: y, width: max(1, cardW - noteX * 2), height: M.topRow)
        y += M.topRow + M.gap

        scroll.frame = CGRect(x: M.pad, y: y, width: previewW, height: previewH)
        scroll.isScrollEnabled = rowHeight > previewH + 0.5
        eyeGlass.frame = CGRect(x: M.pad + previewW - M.eye, y: y + 2, width: M.eye, height: M.eye)
        eyeButton.frame = eyeGlass.bounds
        y += previewH + M.gap

        done.frame = CGRect(x: M.pad + M.doneInset, y: y, width: max(1, cardW - (M.pad + M.doneInset) * 2), height: M.done)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle { rebuildRow() }
    }

    // MARK: - Actions

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func eyeTapped() {
        guard hasMedia else { return }
        content.mediaOnly.toggle()
        onToggle(content.mediaOnly)
        UISelectionFeedbackGenerator().selectionChanged()
        UIView.transition(with: scroll, duration: 0.22, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.refreshChrome()
            self.rebuildRow()
        }
        UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.layoutCard()
        }
    }
}
