import UIKit

/// A short glass toast at the bottom of the News list, with an optional Undo (newsfeed SPEC 6.4 step 4:
/// "<channel> hidden" + Undo for 5 s; also "Sent" after Share). One at a time: a newer toast replaces
/// the older one at once and runs the older one's `onExpire` (the reference commits a pending action
/// when a newer toast shows).
///
/// In: alpha 0 -> 1 and up from +12 pt on the system spring (0.5 s). Out: 0.2 s fade. No haptic of its
/// own. Reduce Motion: fade only.
@MainActor final class NewsUndoToast: UIView {
    private static weak var current: NewsUndoToast?

    static let height: CGFloat = 40
    static let defaultDuration: TimeInterval = 5

    /// Shows a toast over `host` (the list's view), above its bottom safe area (the tab bar). A scroll
    /// view host (the collection view itself) is never used: the toast goes on the first ancestor that
    /// does not scroll (else the window), so it stays on screen whatever the content offset.
    /// `symbol` is the action's icon (ANIMATIONS 18.1), drawn before the text.
    /// With VoiceOver running the toast stays at least 10 s, so Undo can be reached.
    ///
    /// For you's channel-hidden toast: draw the STORE's toast (`NewsForYouStore.toast`, set by
    /// `hideChannel`), never a second one: `show(in:text: t.text, onUndo: { store.performToastAction(t) })`.
    @discardableResult
    static func show(in host: UIView, text: String, symbol: String? = nil, undoTitle: String = "Undo",
                     duration: TimeInterval = defaultDuration, lift: CGFloat = 0,
                     onUndo: (() -> Void)? = nil, onExpire: (() -> Void)? = nil) -> NewsUndoToast {
        current?.finish(expired: true, animated: false)
        let t = NewsUndoToast(text: text, symbol: symbol, undoTitle: onUndo == nil ? nil : undoTitle,
                              onUndo: onUndo, onExpire: onExpire)
        current = t
        t.lift = lift
        let shown = UIAccessibility.isVoiceOverRunning ? max(duration, 10) : duration
        t.present(in: stableHost(for: host), duration: shown)
        return t
    }

    /// `host`, or the first ancestor that is not a scroll view (a scroll view's subviews live in content
    /// coordinates and would scroll away), or its window.
    static func stableHost(for host: UIView) -> UIView {
        var v: UIView? = host
        while let cur = v {
            if !(cur is UIScrollView) { return cur }
            v = cur.superview
        }
        return host.window ?? host
    }

    /// While true the toast's clock stands still (the page's search cover sits over the list and its
    /// toast, so Undo can be neither seen nor tapped). Let go, the toast gets its whole time again.
    private static var held = false

    static func setHeld(_ h: Bool) {
        guard h != held else { return }
        held = h
        guard let t = current, !t.done else { return }
        if h { t.generation += 1 } else { t.startClock() }
    }

    /// Takes the current toast away (its `onExpire` runs).
    static func dismissCurrent(animated: Bool = true) {
        current?.finish(expired: true, animated: animated)
    }

    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let label = UILabel()
    private let icon = UIImageView()
    private let undoButton = UIButton(type: .system)
    private var onUndo: (() -> Void)?
    private var onExpire: (() -> Void)?
    private var done = false
    private var generation = 0
    private var shownFor: TimeInterval = 0
    /// Extra room above the bottom safe area (a channel's bar sits there).
    private var lift: CGFloat = 0
    /// 40 pt at the default text size, taller with Dynamic Type (review fix).
    private var barHeight: CGFloat { max(Self.height, ceil(label.font.lineHeight) + 20) }

    private init(text: String, symbol: String?, undoTitle: String?, onUndo: (() -> Void)?, onExpire: (() -> Void)?) {
        self.onUndo = onUndo
        self.onExpire = onExpire
        super.init(frame: .zero)
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        addSubview(glass)

        if let symbol {
            let cfg = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
            icon.image = UIImage(systemName: symbol, withConfiguration: cfg)
            icon.tintColor = .label
            icon.contentMode = .center
            icon.isAccessibilityElement = false
            glass.contentView.addSubview(icon)
        }

        label.text = text
        label.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .regular))
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingMiddle
        glass.contentView.addSubview(label)

        if let undoTitle {
            undoButton.setTitle(undoTitle, for: .normal)
            undoButton.titleLabel?.font = UIFontMetrics(forTextStyle: .subheadline)
                .scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
            undoButton.titleLabel?.adjustsFontForContentSizeCategory = true
            undoButton.setTitleColor(.fariinAction, for: .normal)
            undoButton.addAction(UIAction { [weak self] _ in self?.undoTapped() }, for: .touchUpInside)
            glass.contentView.addSubview(undoButton)
        }
        isAccessibilityElement = false
        accessibilityViewIsModal = false
    }

    required init?(coder: NSCoder) { return nil }

    private func present(in host: UIView, duration: TimeInterval) {
        host.addSubview(self)
        layoutIn(host)
        UIAccessibility.post(notification: .announcement, argument: label.text)
        alpha = 0
        let rm = NewsMotion.reduceMotion
        transform = rm ? .identity : CGAffineTransform(translationX: 0, y: 12)
        UIView.animate(withDuration: NewsMotion.systemSpringDuration, delay: 0,
                       options: [NewsMotion.systemSpringOptions, .allowUserInteraction]) {
            self.alpha = 1
            self.transform = .identity
        }
        shownFor = duration
        if !Self.held { startClock() }
    }

    private func startClock() {
        generation += 1
        let g = generation
        let duration = shownFor
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard let self, self.generation == g else { return }
            self.finish(expired: true, animated: true)
        }
    }

    private func layoutIn(_ host: UIView) {
        // Owner 2026-12-03 (build 1304, "that card make it small"): a small pill sized to its words,
        // centred, not a bar across the screen.
        let side: CGFloat = 16
        let maxW = max(0, host.bounds.width - side * 2)
        let h = barHeight
        let undoRoom: CGFloat = undoButton.superview == nil ? 0 : 72
        let iconRoom: CGFloat = icon.superview == nil ? 0 : 28 + 6
        let textW = ceil(label.intrinsicContentSize.width)
        let w = min(maxW, (iconRoom > 0 ? 16 : 20) + iconRoom + textW + 20 + undoRoom)
        let y = host.bounds.height - host.safeAreaInsets.bottom - 8 - lift - h
        frame = CGRect(x: ((host.bounds.width - w) / 2).rounded(), y: y, width: w, height: h)
        glass.layer.cornerRadius = h / 2
        autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin]
        glass.frame = bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let undoW: CGFloat = undoButton.superview == nil ? 0 : 72
        undoButton.frame = CGRect(x: w - undoW - 4, y: 0, width: undoW, height: h)
        undoButton.autoresizingMask = [.flexibleLeftMargin]
        let iconW: CGFloat = icon.superview == nil ? 0 : 28
        icon.frame = CGRect(x: 16, y: 0, width: iconW, height: h)
        let textX: CGFloat = iconW > 0 ? 16 + iconW + 6 : 20
        label.frame = CGRect(x: textX, y: 0, width: max(0, w - textX - undoW - 8), height: h)
        label.autoresizingMask = [.flexibleWidth]
    }

    private func undoTapped() {
        guard !done else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        let u = onUndo
        onExpire = nil
        finish(expired: false, animated: true)
        u?()
    }

    private func finish(expired: Bool, animated: Bool) {
        guard !done else { return }
        done = true
        if Self.current === self { Self.current = nil }
        let e = expired ? onExpire : nil
        onUndo = nil
        onExpire = nil
        if animated {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.alpha = 0
            } completion: { _ in
                self.removeFromSuperview()
            }
        } else {
            removeFromSuperview()
        }
        e?()
    }
}
