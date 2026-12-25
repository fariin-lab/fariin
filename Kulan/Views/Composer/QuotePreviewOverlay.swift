import UIKit

/// ⛔ THE QUOTE PREVIEW (2026-11-21, approved design boards P1/P2). Tapping the quote bar above the
/// field opens the post exactly as it will be sent, drawn by the chat's own row (`MessageRowCell`,
/// as Tag Search draws posts), in a glass card that grows out of the bar, the way a context-menu
/// preview does. Not a sheet: a never-key window of its own over the chat's (`KeyboardCover`), the
/// card resting at the bottom.
///
/// ⛔ THE KEYS GO DOWN WHILE IT IS OPEN (TF 1251 device). On iOS 26 nothing of ours draws over the
/// keys: a view inside the system window that draws them and a window at 10_000_001 both came out
/// under them. So the chat puts the keys down as the card grows out of the bar, and a close by the
/// person (Done, ✕, the dim) brings them back (`onRestoreKeyboard`) while the card shrinks into the
/// bar where the bar has settled above the risen keys.
///
/// ⛔ IT USED TO BE A VIEW IN THE CHAT'S WINDOW, laid out in the strip above the keyboard (owner
/// 2026-11-21 screenshot: the card squeezed above the keys).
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
    /// Set by the chat when the keys were up as the card opened (it put them down for it): a close
    /// by the person calls it first, to bring them back, and the card waits for the bar to settle.
    var onRestoreKeyboard: (() -> Void)?

    private var content: Content
    private weak var source: UIView?

    private enum M {
        static let side: CGFloat = 16
        static let corner: CGFloat = 36
        static let pad: CGFloat = 14
        static let padBottom: CGFloat = 16
        static let topRow: CGFloat = 40
        static let gap: CGFloat = 14
        static let eye: CGFloat = 38
        /// Between the post's right edge and the eye.
        static let eyeGap: CGFloat = 10
        /// The right gap `MessageRowLayout` leaves beside a channel (`wide`) post, inside the row's
        /// own margins (`columnW - 44`). The eye column takes its place here.
        static let wideLane: CGFloat = 44
        static let done: CGFloat = 50
        static let doneInset: CGFloat = 24
        static let edge: CGFloat = 12
        /// Under the card on a phone with no home-indicator strip (the composer pill is 8pt up there).
        static let flatBottom: CGFloat = 6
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
    /// The window we made, above the keyboard's. Held (a deliberate cycle: its root view holds us)
    /// until teardown in `removeFromSuperview`; nil when we fell back to the app's window.
    private var hostWindow: UIWindow?
    /// The chat window's safe area, kept in case our window reports none of its own yet.
    private var appInsets: UIEdgeInsets = .zero
    private var rowHeight: CGFloat = 0
    private var rowWidth: CGFloat = 0
    /// The card's inner width (the scroll's), the bubble plus the eye column.
    private var previewWidth: CGFloat = 0
    private var dismissing = false
    /// A close that brought the keys back, waiting for the bar to move up with them before the
    /// card shrinks into it (`shrinkIntoBar`).
    private var waitingForBar = false

    private static func glassCircle() -> UIVisualEffectView {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = true
        let v = UIVisualEffectView(effect: g)
        v.cornerConfiguration = .capsule()
        return v
    }

    // MARK: - Present / dismiss

    /// Grows the card out of `source` (the quote bar), over `window` (the chat's), in a window of its
    /// own. The chat has put the keys down first. Any card already up goes first.
    @discardableResult
    static func present(in window: UIWindow, from source: UIView, content: Content) -> QuotePreviewOverlay {
        current?.dismiss(animated: false)
        let v = QuotePreviewOverlay(content: content, source: source)
        v.appInsets = window.safeAreaInsets
        let host: UIView
        if let own = makeWindowAboveKeyboard(over: window) {
            v.hostWindow = own
            host = own.rootViewController?.view ?? own
        } else {
            host = window   // no scene to put a window in: inside the chat's window
        }
        v.frame = host.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(v)
        current = v
        v.setNeedsLayout()
        v.layoutIfNeeded()
        v.animateIn()
        UIAccessibility.post(notification: .screenChanged, argument: v.closeButton)
        return v
    }

    /// A window one level above the highest one on screen, laid over the chat's window edge to
    /// edge. The level is measured, as `CMOverlay` and the send effects do.
    ///
    /// ⛔ NEVER KEY (`CMNonKeyWindow`, `isHidden = false`, not `makeKeyAndVisible`): a key window
    /// would hold the responder chain, and the field could not take the keys back on close.
    private static func makeWindowAboveKeyboard(over app: UIWindow) -> UIWindow? {
        guard let scene = app.windowScene else { return nil }
        let level = KeyboardCover.levelAboveKeyboard(over: app)
        let own = CMNonKeyWindow(windowScene: scene)
        own.frame = app.frame
        own.backgroundColor = .clear
        own.isOpaque = false
        // The Appearance setting lives on the app's window, not the system: the new window copies
        // it so the card and the post are drawn in the chat's own Light/Dark.
        own.overrideUserInterfaceStyle = app.traitCollection.userInterfaceStyle
        own.rootViewController = CMOverlayHost()
        own.windowLevel = level
        own.isHidden = false
        own.rootViewController?.view.frame = own.bounds
        own.layoutIfNeeded()   // safe area known before the card is placed and sprung
        return own
    }

    /// ⛔ THE WINDOW GOES WHEN THE VIEW GOES. A window left behind at this level would sit
    /// invisibly over the keyboard and swallow every touch meant for the keys.
    override func removeFromSuperview() {
        super.removeFromSuperview()
        if waitingForBar {
            waitingForBar = false
            NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillShowNotification, object: nil)
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(shrinkIntoBar), object: nil)
        }
        guard let own = hostWindow else { return }
        hostWindow = nil          // break the cycle first: its root view held us, we held it
        own.isHidden = true
        own.rootViewController = nil
        own.windowScene = nil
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
        // A close already waiting for the keys to come back: anything that closes now (the chat
        // going away, a send) does not wait, the card goes at once.
        if waitingForBar { removeFromSuperview(); onClosed(); return }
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
        // The bar is in the chat's window and we are in our own: the bar's centre goes through the
        // screen. Read at the moment of the move, so a bar that moved with the keys is found there.
        if let s = source, s.window != nil, window != nil {
            let mid = CGRect(x: s.bounds.midX, y: s.bounds.midY, width: 0, height: 0)
            let r = KeyboardCover.convert(mid, of: s, to: self)
            from = CGPoint(x: r.midX, y: r.midY)
        }
        let scale: CGFloat = 0.2
        return CGAffineTransform(translationX: from.x - to.x, y: from.y - to.y).scaledBy(x: scale, y: scale)
    }

    // MARK: - Live content

    /// The words in the field, as typed (the chat pushes each change).
    func setText(_ text: String) {
        guard text != content.text else { return }
        content.text = text
        let oldHeight = rowHeight
        rebuildRow()
        // A new line (or one fewer) springs the card to its height; a keystroke on the same line
        // stays a plain layout pass, so typing costs nothing extra.
        guard window != nil, !dismissing, rowHeight != oldHeight else { setNeedsLayout(); return }
        UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.layoutCard()
        }
    }

    /// The server's card for the quote landed (its picture, its final text).
    func setCard(_ card: QuoteCard) {
        guard card != content.card else { return }
        let hadMedia = hasMedia
        content.card = card
        guard window != nil, !dismissing else {
            refreshChrome()
            rebuildRow()
            setNeedsLayout()
            return
        }
        // While the card is open: the same moves the eye toggle makes — the post and the note
        // cross-fade, the card springs to its new height, and the eye fades in or out (alpha, as the
        // card itself comes in) instead of popping.
        UIView.transition(with: scroll, duration: 0.22, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.rebuildRow()
        }
        UIView.transition(with: note, duration: 0.22, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.refreshChrome()
        }
        if hasMedia != hadMedia {
            eyeGlass.isHidden = false   // `refreshChrome` hid it at once when the media went
            if hasMedia { eyeGlass.alpha = 0 }
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.eyeGlass.alpha = self.hasMedia ? 1 : 0
            } completion: { _ in
                if !self.hasMedia { self.eyeGlass.isHidden = true; self.eyeGlass.alpha = 1 }
            }
        }
        UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.layoutCard()
        }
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
        // The owner's own icon (2026-11-21), the same in both states; the state is the button's
        // look: plain glass with a label-coloured icon while the text shows, filled with the action
        // colour (white icon) while it is hidden.
        let hidden = content.mediaOnly
        let glass = UIGlassEffect(style: .regular)
        glass.isInteractive = true
        if hidden { glass.tintColor = .fariinAction }
        eyeGlass.effect = glass
        eyeButton.setImage(UIImage(named: "ic_quote_hide")?.withRenderingMode(.alwaysTemplate), for: .normal)
        eyeButton.tintColor = hidden ? .onFariinAction : .label
        eyeButton.accessibilityLabel = hidden ? "Show quote text" : "Hide quote text"
        eyeButton.accessibilityTraits = hidden ? [.button, .selected] : .button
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
        ctx.plain = WallpaperStore.shared.isPlain(content.hostCid)
        ctx.quoteFixed = content.card
        ctx.channelVerifiedFor = content.verifiedFor
        guard var model = MessageRowModelBuilder.model(
            for: msg, at: 0, ctx: ctx, isFirstInCluster: true, isLastInCluster: true,
            dateHeader: nil, topSpacing: 0) else { return }
        if case .bubble(var b) = model.content {
            // Laid out as a channel post (`wide`): the full column less its right lane, which the
            // eye takes here (`layoutCard`). Nothing to swipe or share in a preview.
            b.wide = true
            b.canSwipeToReply = false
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
        // The row's own leading margin hangs off the scroll's left edge, so the bubble starts at the
        // card's inner padding; its trailing margin and lane run under the eye (empty there).
        let margin = ctx.plain ? PlainMetrics.margin : BubbleMetrics.rowMargin
        row.frame = CGRect(x: -margin, y: 0, width: rowWidth, height: plan.height)
        row.configure(model, plan: plan, cid: content.hostCid)
        row.setOnScreen(true)
        scroll.contentSize = CGSize(width: previewWidth, height: plan.height)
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
        let previewW = max(1, cardW - M.pad * 2)
        // The bubble runs from the inner padding to the eye column (eye + its gap). A channel post's
        // cap is the row's column less `wideLane`, so the row is made just wide enough for that cap
        // to land on the bubble's width (`rebuildRow` hangs its margins off both edges).
        let bubbleW = max(1, previewW - M.eye - M.eyeGap)
        let wantRowW = WallpaperStore.shared.isPlain(content.hostCid)
            ? bubbleW + 2 * PlainMetrics.margin
            : bubbleW + BubbleMetrics.rowMargin * 2 + M.wideLane
        previewWidth = previewW
        if wantRowW != rowWidth {
            rowWidth = wantRowW
            rebuildRow()
        }
        // The whole screen, keyboard or not: the card is over the keys (owner 2026-11-21, it was
        // squeezed into the strip above the keyboard), and it rests at the BOTTOM, right over the bar
        // it grew from (owner 2026-11-21: centred, it left an empty band
        // under it with the composer showing through). Too tall for the room: the post scrolls inside.
        // ⛔ DOWN OVER THE COMPOSER (owner 2026-11-22: "put up to bottom composer, use safe area").
        // At rest the composer pill sinks 5pt into the home-indicator strip (`composerRestDip`), so a
        // card ending `M.edge` above the safe area left the field, + and send showing under it. The
        // card now goes into that strip and keeps the same gap to the screen's bottom as to its sides.
        // A home-button phone has no strip and its pill sits 8pt off the bottom: the card goes lower.
        let topInset = max(safeAreaInsets.top, appInsets.top)
        let bottomInset = max(safeAreaInsets.bottom, appInsets.bottom)
        let top = topInset + M.edge
        let bottom = bounds.height - (bottomInset > 0 ? M.side : M.flatBottom)
        let room = max(80, bottom - top - M.chrome)
        let previewH = min(rowHeight, room)
        let cardH = M.chrome + previewH

        // Bounds and centre, never the frame: the card may be mid-spring (a transform).
        card.bounds = CGRect(x: 0, y: 0, width: cardW, height: cardH)
        card.center = CGPoint(x: bounds.midX, y: bottom - cardH / 2)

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

    /// Done, the ✕ or a tap on the dim. When the keys were up as the card opened, they come back
    /// first; the dim fades at once, and the card shrinks once the bar has moved up with the keys
    /// (`keysWillShow`), so it lands where the bar ends, not where it was.
    @objc private func closeTapped() {
        guard let restore = onRestoreKeyboard, !dismissing, window != nil else { dismiss(animated: true); return }
        onRestoreKeyboard = nil
        dismissing = true
        if Self.current === self { Self.current = nil }
        isUserInteractionEnabled = false
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.dim.alpha = 0
            self.blur.alpha = 0
        }
        waitingForBar = true
        NotificationCenter.default.addObserver(self, selector: #selector(keysWillShow(_:)),
                                               name: UIResponder.keyboardWillShowNotification, object: nil)
        restore()
        // No keys coming (a hardware keyboard, the field gone): into the bar where it is.
        perform(#selector(shrinkIntoBar), with: nil, afterDelay: 0.15)
    }

    /// The keys are on their way up. The composer hangs from the keyboard's layout guide, which
    /// UIKit moves in this same turn of the run loop: one turn later the bar's frame is its settled
    /// one (the model frame; only the drawing is still animating).
    @objc private func keysWillShow(_ note: Notification) {
        guard waitingForBar else { return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(shrinkIntoBar), object: nil)
        perform(#selector(shrinkIntoBar), with: nil, afterDelay: 0)
    }

    /// The card back into the bar, read where the bar is NOW, on the keys' own pace.
    @objc private func shrinkIntoBar() {
        guard waitingForBar else { return }
        waitingForBar = false
        NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillShowNotification, object: nil)
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(shrinkIntoBar), object: nil)
        let finish = { [weak self] in
            guard let self else { return }
            self.removeFromSuperview()
            self.onClosed()
        }
        guard window != nil else { finish(); return }
        let end = sourceTransform()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: {
            self.card.transform = end
            self.card.alpha = 0
        }, completion: { _ in finish() })
    }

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
