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

    static let height: CGFloat = 50
    static let defaultDuration: TimeInterval = 5

    /// Shows a toast over `host` (the list's view), above its bottom safe area (the tab bar).
    @discardableResult
    static func show(in host: UIView, text: String, undoTitle: String = "Undo",
                     duration: TimeInterval = defaultDuration,
                     onUndo: (() -> Void)? = nil, onExpire: (() -> Void)? = nil) -> NewsUndoToast {
        current?.finish(expired: true, animated: false)
        let t = NewsUndoToast(text: text, undoTitle: onUndo == nil ? nil : undoTitle, onUndo: onUndo, onExpire: onExpire)
        current = t
        t.present(in: host, duration: duration)
        return t
    }

    /// Takes the current toast away (its `onExpire` runs).
    static func dismissCurrent(animated: Bool = true) {
        current?.finish(expired: true, animated: animated)
    }

    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let label = UILabel()
    private let undoButton = UIButton(type: .system)
    private var onUndo: (() -> Void)?
    private var onExpire: (() -> Void)?
    private var done = false
    private var generation = 0

    private init(text: String, undoTitle: String?, onUndo: (() -> Void)?, onExpire: (() -> Void)?) {
        self.onUndo = onUndo
        self.onExpire = onExpire
        super.init(frame: .zero)
        glass.layer.cornerRadius = Self.height / 2
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        addSubview(glass)

        label.text = text
        label.font = .systemFont(ofSize: 15, weight: .regular)
        label.textColor = .label
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingMiddle
        glass.contentView.addSubview(label)

        if let undoTitle {
            undoButton.setTitle(undoTitle, for: .normal)
            undoButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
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
        generation += 1
        let g = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard let self, self.generation == g else { return }
            self.finish(expired: true, animated: true)
        }
    }

    private func layoutIn(_ host: UIView) {
        let side: CGFloat = 16
        let w = max(0, host.bounds.width - side * 2)
        let y = host.bounds.height - host.safeAreaInsets.bottom - 8 - Self.height
        frame = CGRect(x: side, y: y, width: w, height: Self.height)
        autoresizingMask = [.flexibleTopMargin, .flexibleWidth]
        glass.frame = bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let undoW: CGFloat = undoButton.superview == nil ? 0 : 72
        undoButton.frame = CGRect(x: w - undoW - 4, y: 0, width: undoW, height: Self.height)
        undoButton.autoresizingMask = [.flexibleLeftMargin]
        label.frame = CGRect(x: 20, y: 0, width: max(0, w - 20 - undoW - 8), height: Self.height)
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
