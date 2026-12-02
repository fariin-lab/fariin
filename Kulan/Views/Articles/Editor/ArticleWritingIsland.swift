import UIKit

// THE EDITOR'S CHROME (SPEC.md 11.3, owner override 2026-12-01, wins over 4.3.3 / 4.3.4).
// Top: a round glass X (save and close; long press for Preview, Outline, Article info, Delete),
// "Article" with the save status under it, and one glass capsule with undo and redo.
// Bottom, riding the keyboard: a round glass "Aa" | a glass capsule of five (+, list, quote, link,
// emoji keyboard) | a round accent Publish arrow. "Aa" opens the style tray above the row.

// MARK: - Top bar

final class ArticleEditorTopBar: UIView {
    var onClose: (() -> Void)?
    var onStatusTap: (() -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    /// The long-press menu of the X (Preview, Outline, Article info, Delete draft / Discard changes).
    var closeMenuProvider: (() -> [UIMenuElement])? { didSet { closeButton.menu = makeCloseMenu() } }

    private let closeGlass = ArticleEditorUI.glass()
    private let closeButton: UIButton
    private let titleLabel = UILabel()
    private let statusButton = UIButton(type: .system)
    private let undoGlass = ArticleEditorUI.glass()
    private let undoButton: UIButton
    private let redoButton: UIButton
    private var accent: UIColor = ArticleColor.fariinAccent
    private var ink: UIColor = .label
    private var canUndo = false
    private var canRedo = false
    private var statusTappable = false

    override init(frame: CGRect) {
        closeButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_close", system: "xmark", size: 17, weight: .semibold),
                                                 label: "Save and close", action: nil)
        undoButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_undo", system: "arrow.uturn.backward", size: 20),
                                                label: "Undo", action: nil)
        redoButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_redo", system: "arrow.uturn.forward", size: 20),
                                                label: "Redo", action: nil)
        super.init(frame: frame)
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)
        closeButton.showsMenuAsPrimaryAction = false
        closeButton.accessibilityHint = "Touch and hold for more"
        closeGlass.contentView.addSubview(closeButton)
        addSubview(closeGlass)

        titleLabel.text = "Article"
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits = .header
        addSubview(titleLabel)

        statusButton.titleLabel?.font = .systemFont(ofSize: 12)
        statusButton.titleLabel?.lineBreakMode = .byTruncatingTail
        statusButton.contentHorizontalAlignment = .center
        statusButton.addAction(UIAction { [weak self] _ in
            guard let self, self.statusTappable else { return }
            self.onStatusTap?()
        }, for: .primaryActionTriggered)
        statusButton.alpha = 0
        addSubview(statusButton)

        undoButton.addAction(UIAction { [weak self] _ in
            guard let self, self.canUndo else { return }
            self.onUndo?()
        }, for: .primaryActionTriggered)
        redoButton.addAction(UIAction { [weak self] _ in
            guard let self, self.canRedo else { return }
            self.onRedo?()
        }, for: .primaryActionTriggered)
        undoGlass.contentView.addSubview(undoButton)
        undoGlass.contentView.addSubview(redoButton)
        addSubview(undoGlass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeCloseMenu() -> UIMenu? {
        guard closeMenuProvider != nil else { return nil }
        return UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.closeMenuProvider?() ?? [])
        }])
    }

    func apply(theme: ArticleTheme) {
        accent = theme.accent
        ink = theme.palette.text
        titleLabel.textColor = theme.palette.text
        closeButton.tintColor = theme.palette.text
        paintUndo()
    }

    /// Off = the page's text colour at 30% (what tertiaryLabel is to label), on = the text colour.
    /// The buttons stay enabled and refuse the tap themselves: a disabled UIButton dims its glyph
    /// again on top of any colour, which made the off state nearly invisible.
    func setUndo(canUndo: Bool, canRedo: Bool) {
        self.canUndo = canUndo
        self.canRedo = canRedo
        paintUndo()
    }

    private func paintUndo() {
        undoButton.tintColor = canUndo ? ink : ink.withAlphaComponent(0.3)
        redoButton.tintColor = canRedo ? ink : ink.withAlphaComponent(0.3)
        undoButton.accessibilityTraits = canUndo ? .button : [.button, .notEnabled]
        redoButton.accessibilityTraits = canRedo ? .button : [.button, .notEnabled]
    }

    /// nil = "Saved" (nothing shown). `isError` = accent and tappable ("Can't save. Tap to retry").
    func setStatus(_ text: String?, isError: Bool, secondary: UIColor) {
        statusTappable = isError
        let shown = text != nil
        if let text {
            statusButton.setTitle(text, for: .normal)
            statusButton.setTitleColor(isError ? accent : secondary, for: .normal)
        }
        UIView.animate(withDuration: 0.2) { self.statusButton.alpha = shown ? 1 : 0 }
        statusButton.accessibilityLabel = text
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h: CGFloat = 44
        closeGlass.frame = CGRect(x: 16, y: 0, width: h, height: h)
        closeButton.frame = closeGlass.bounds
        let undoW: CGFloat = 88
        undoGlass.frame = CGRect(x: bounds.width - 16 - undoW, y: 0, width: undoW, height: h)
        undoButton.frame = CGRect(x: 0, y: 0, width: undoW / 2, height: h)
        redoButton.frame = CGRect(x: undoW / 2, y: 0, width: undoW / 2, height: h)
        let centreW = bounds.width - 2 * (16 + undoW + 8)
        titleLabel.frame = CGRect(x: (bounds.width - centreW) / 2, y: 3, width: centreW, height: 22)
        statusButton.frame = CGRect(x: (bounds.width - centreW) / 2, y: 24, width: centreW, height: 18)
    }
}

// MARK: - Bottom row

final class ArticleWritingIsland: UIView {
    struct State: Equatable {
        var publishActive = false
        var aaOpen = false
        var listOn = false
        var quoteOn = false
        var linkOn = false
        var emojiOn = false
        var keyboardShown = true
        var isUpdate = false
    }

    var onAa: (() -> Void)?
    var onList: (() -> Void)?
    var onQuote: (() -> Void)?
    var onLink: (() -> Void)?
    var onEmoji: (() -> Void)?
    var onPublish: (() -> Void)?
    var plusMenuProvider: (() -> [UIMenuElement])? {
        didSet {
            plusButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
                done(self?.plusMenuProvider?() ?? [])
            }])
        }
    }

    static let height: CGFloat = 44

    private let aaGlass = ArticleEditorUI.glass()
    private let aaButton: UIButton
    private let capsule = ArticleEditorUI.glass()
    private let plusButton: UIButton
    private let listButton: UIButton
    private let quoteButton: UIButton
    private let linkButton: UIButton
    private let emojiButton: UIButton
    private let publishButton: UIButton
    private let publishFill = UIView()
    private var accent: UIColor = ArticleColor.fariinAccent
    private var ink: UIColor = .label
    private(set) var state = State()

    override init(frame: CGRect) {
        // The letters "Aa" in New York Bold 17, as drawn in the owner's picture (11.3), not a glyph.
        var aaCfg = UIButton.Configuration.plain()
        aaCfg.contentInsets = .zero
        let aaBase = UIFont.systemFont(ofSize: 17, weight: .bold)
        var aaTitle = AttributedString("Aa")
        aaTitle.font = aaBase.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: 17) } ?? aaBase
        aaCfg.attributedTitle = aaTitle
        aaButton = UIButton(configuration: aaCfg)
        aaButton.accessibilityLabel = "Text style"
        plusButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_composer_plus", system: "plus", size: 20),
                                                label: "Insert", action: nil)
        listButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_list_bullet", system: "list.bullet", size: 20),
                                                label: "List", action: nil)
        quoteButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_quote", system: "text.quote", size: 20),
                                                 label: "Quote", action: nil)
        linkButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_link", system: "link", size: 20),
                                                label: "Link", action: nil)
        emojiButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_sticker", system: "face.smiling", size: 20),
                                                 label: "Emoji keyboard", action: nil)
        publishButton = ArticleEditorUI.iconButton(UIImage(systemName: "arrow.up",
                                                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .bold)),
                                                   label: "Publish", color: .white, action: nil)
        super.init(frame: frame)
        aaButton.addAction(UIAction { [weak self] _ in self?.onAa?() }, for: .primaryActionTriggered)
        aaGlass.contentView.addSubview(aaButton)
        addSubview(aaGlass)

        plusButton.showsMenuAsPrimaryAction = true
        listButton.addAction(UIAction { [weak self] _ in self?.onList?() }, for: .primaryActionTriggered)
        quoteButton.addAction(UIAction { [weak self] _ in self?.onQuote?() }, for: .primaryActionTriggered)
        linkButton.addAction(UIAction { [weak self] _ in self?.onLink?() }, for: .primaryActionTriggered)
        emojiButton.addAction(UIAction { [weak self] _ in self?.onEmoji?() }, for: .primaryActionTriggered)
        for b in [plusButton, listButton, quoteButton, linkButton, emojiButton] { capsule.contentView.addSubview(b) }
        addSubview(capsule)

        publishFill.layer.cornerRadius = Self.height / 2
        publishFill.isUserInteractionEnabled = false
        addSubview(publishFill)
        publishButton.addAction(UIAction { [weak self] _ in self?.onPublish?() }, for: .primaryActionTriggered)
        addSubview(publishButton)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 6)
        apply(State())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var publishButtonFrame: CGRect { publishButton.frame }

    func apply(theme: ArticleTheme) {
        accent = theme.accent
        ink = theme.palette.text
        apply(state)
    }

    func apply(_ s: State) {
        state = s
        for b in [aaButton, plusButton, emojiButton] { b.tintColor = ink }
        mark(aaButton, on: s.aaOpen)
        mark(listButton, on: s.listOn)
        mark(quoteButton, on: s.quoteOn)
        mark(linkButton, on: s.linkOn)
        let emojiImage = s.emojiOn || !s.keyboardShown
            ? ArticleEditorUI.icon("ic_keyboard", system: "keyboard", size: 20)
            : ArticleEditorUI.icon("ic_sticker", system: "face.smiling", size: 20)
        emojiButton.configuration?.image = emojiImage
        emojiButton.accessibilityLabel = s.keyboardShown ? (s.emojiOn ? "Letters keyboard" : "Emoji keyboard") : "Show keyboard"
        publishFill.backgroundColor = s.publishActive ? accent : UIColor.systemGray3
        publishButton.accessibilityLabel = s.isUpdate ? "Update" : "Publish"
        publishButton.accessibilityTraits = s.publishActive ? .button : [.button, .notEnabled]
    }

    private func mark(_ b: UIButton, on: Bool) {
        b.tintColor = on ? accent : ink
        b.accessibilityValue = on ? "on" : nil
        b.isSelected = false
    }

    /// One shake (inactive Publish), 3 swings of 8 pt.
    func shakePublish() {
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -8, 8, -8, 8, -4, 0]
        a.duration = 0.3
        publishButton.layer.add(a, forKey: "shake")
        publishFill.layer.add(a, forKey: "shake")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = Self.height
        aaGlass.frame = CGRect(x: 0, y: 0, width: h, height: h)
        aaButton.frame = aaGlass.bounds
        publishFill.frame = CGRect(x: bounds.width - h, y: 0, width: h, height: h)
        publishButton.frame = publishFill.frame
        let capX = h + 8
        let capW = bounds.width - 2 * capX
        capsule.frame = CGRect(x: capX, y: 0, width: capW, height: h)
        let items = [plusButton, listButton, quoteButton, linkButton, emojiButton]
        let w = capW / CGFloat(items.count)
        for (i, b) in items.enumerated() { b.frame = CGRect(x: CGFloat(i) * w, y: 0, width: w, height: h) }
    }
}

// MARK: - Aa tray

/// The text style tray above the row: block styles (drawn in their own look) and inline marks.
/// With a selection the marks row comes first (11.3: "Aa then opens directly on the inline marks").
final class ArticleStyleTray: UIView {
    enum Style: CaseIterable {
        case text, heading, subheading, quote, bullet, numbered
        var title: String {
            switch self {
            case .text: return "Text"
            case .heading: return "Heading"
            case .subheading: return "Subheading"
            case .quote: return "Quote"
            case .bullet: return "\u{2022} List"
            case .numbered: return "1. List"
            }
        }
    }

    enum Mark: CaseIterable {
        case bold, italic, underline, strike, code, link
        var spanKind: ArticleSpan.Kind {
            switch self {
            case .bold: return .bold
            case .italic: return .italic
            case .underline: return .underline
            case .strike: return .strike
            case .code: return .code
            case .link: return .link
            }
        }
        var label: String {
            switch self {
            case .bold: return "Bold"
            case .italic: return "Italic"
            case .underline: return "Underline"
            case .strike: return "Strikethrough"
            case .code: return "Code"
            case .link: return "Link"
            }
        }
        var image: UIImage? {
            switch self {
            case .bold: return ArticleEditorUI.icon("ic_bold", system: "bold", size: 17)
            case .italic: return ArticleEditorUI.icon("ic_italic", system: "italic", size: 17)
            case .underline: return ArticleEditorUI.icon("ic_underline", system: "underline", size: 17)
            case .strike: return ArticleEditorUI.icon("ic_strike", system: "strikethrough", size: 17)
            case .code: return ArticleEditorUI.icon("ic_code_inline", system: "chevron.left.forwardslash.chevron.right", size: 15)
            case .link: return ArticleEditorUI.icon("ic_link", system: "link", size: 17)
            }
        }
    }

    struct State: Equatable {
        var style: Style? = .text
        var activeMarks: Set<ArticleSpan.Kind> = []
        var marksEnabled = true
        var linkEnabled = true
        var isList = false
        var hasSelection = false
    }

    var onStyle: ((Style) -> Void)?
    var onMark: ((Mark) -> Void)?
    var onIndent: ((Int) -> Void)?
    var onClear: (() -> Void)?

    static let rowHeight: CGFloat = 52
    static let height: CGFloat = 2 * rowHeight + 8

    private let glass = ArticleEditorUI.glass(capsule: false)
    private let styleScroll = UIScrollView()
    private var styleChips: [(Style, UIButton)] = []
    private var markButtons: [(Mark, UIButton)] = []
    private var outdentButton: UIButton!
    private var indentButton: UIButton!
    private var clearButton: UIButton!
    private let markRow = UIView()
    private var theme: ArticleTheme?
    private(set) var state = State()

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.cornerConfiguration = .uniformCorners(radius: .fixed(26))
        addSubview(glass)
        styleScroll.showsHorizontalScrollIndicator = false
        styleScroll.alwaysBounceHorizontal = true
        glass.contentView.addSubview(styleScroll)
        glass.contentView.addSubview(markRow)
        for s in Style.allCases {
            var cfg = UIButton.Configuration.plain()
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
            cfg.background.cornerRadius = 17
            let b = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in self?.onStyle?(s) })
            b.accessibilityLabel = s.title
            styleScroll.addSubview(b)
            styleChips.append((s, b))
        }
        for m in Mark.allCases {
            let b = ArticleEditorUI.iconButton(m.image, label: m.label) { [weak self] in self?.onMark?(m) }
            markRow.addSubview(b)
            markButtons.append((m, b))
        }
        outdentButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_outdent", system: "decrease.indent", size: 17),
                                                   label: "Outdent") { [weak self] in self?.onIndent?(-1) }
        indentButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_indent", system: "increase.indent", size: 17),
                                                  label: "Indent") { [weak self] in self?.onIndent?(1) }
        clearButton = ArticleEditorUI.iconButton(ArticleEditorUI.icon("ic_clear_format", system: "eraser", size: 17),
                                                 label: "Clear formatting") { [weak self] in self?.onClear?() }
        for b in [outdentButton!, indentButton!, clearButton!] { markRow.addSubview(b) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(theme: ArticleTheme) {
        self.theme = theme
        for (s, b) in styleChips {
            var cfg = b.configuration ?? .plain()
            var t = AttributedString(s.title)
            t.font = chipFont(s, theme: theme)
            cfg.attributedTitle = t
            cfg.baseForegroundColor = theme.palette.text
            b.configuration = cfg
        }
        apply(state)
    }

    private func chipFont(_ s: Style, theme: ArticleTheme) -> UIFont {
        switch s {
        case .heading: return ArticleFonts.make(size: 17, weight: .bold, serif: false, italic: false)
        case .subheading: return ArticleFonts.make(size: 15, weight: .semibold, serif: false, italic: false)
        case .quote: return ArticleFonts.make(size: 15, weight: .regular, serif: true, italic: true)
        default: return .systemFont(ofSize: 15)
        }
    }

    func apply(_ s: State) {
        state = s
        guard let theme else { return }
        for (style, b) in styleChips {
            let on = style == s.style
            var cfg = b.configuration ?? .plain()
            cfg.background.strokeColor = on ? theme.accent : .clear
            cfg.background.strokeWidth = on ? 1.5 : 0
            b.configuration = cfg
            b.accessibilityValue = on ? "selected" : nil
        }
        for (m, b) in markButtons {
            let on = s.activeMarks.contains(m.spanKind)
            let enabled = m == .link ? s.linkEnabled : s.marksEnabled
            var cfg = b.configuration ?? .plain()
            cfg.background.backgroundColor = on ? theme.accent : .clear
            cfg.background.cornerRadius = 18
            cfg.baseForegroundColor = on ? .white : theme.palette.text
            b.configuration = cfg
            // Not applicable: 30% and "dimmed", never hidden (4.3.4).
            b.alpha = enabled ? 1 : 0.3
            b.accessibilityValue = on ? "on" : "off"
            b.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        }
        outdentButton.alpha = s.isList ? 1 : 0.3
        indentButton.alpha = s.isList ? 1 : 0.3
        outdentButton.tintColor = theme.palette.text
        indentButton.tintColor = theme.palette.text
        clearButton.tintColor = theme.palette.text
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        let r = Self.rowHeight
        let marksFirst = state.hasSelection
        styleScroll.frame = CGRect(x: 0, y: marksFirst ? r + 4 : 4, width: bounds.width, height: r)
        markRow.frame = CGRect(x: 0, y: marksFirst ? 4 : r + 4, width: bounds.width, height: r)
        var x: CGFloat = 8
        for (_, b) in styleChips {
            let w = b.intrinsicContentSize.width
            b.frame = CGRect(x: x, y: (r - 34) / 2, width: w, height: 34)
            x += w + 6
        }
        styleScroll.contentSize = CGSize(width: x + 2, height: r)
        let items: [UIButton] = markButtons.map(\.1) + [outdentButton, indentButton, clearButton]
        let w = (bounds.width - 16) / CGFloat(items.count)
        for (i, b) in items.enumerated() {
            b.frame = CGRect(x: 8 + CGFloat(i) * w + (w - 36) / 2, y: (r - 36) / 2, width: 36, height: 36)
        }
    }
}

// MARK: - Tip, limit chip, link pill

/// A small glass tip (inactive Publish: "Add a title first"), a toast-like chip ("4,812 left").
final class ArticleGlassChip: UIView {
    private let glass = ArticleEditorUI.glass()
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textAlignment = .center
        label.numberOfLines = 2
        glass.contentView.addSubview(label)
        addSubview(glass)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let s = label.sizeThatFits(CGSize(width: size.width - 28, height: 100))
        return CGSize(width: min(size.width, s.width + 28), height: max(30, s.height + 12))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        label.frame = bounds.insetBy(dx: 14, dy: 4)
    }
}

/// The pill shown when the caret sits in a link: host + Edit + Open (4.3.5).
final class ArticleLinkPill: UIView {
    var onEdit: (() -> Void)?
    var onOpen: (() -> Void)?
    private let hostLabel = UILabel()
    private var glass: UIVisualEffectView!

    override init(frame: CGRect) {
        super.init(frame: frame)
        hostLabel.font = .systemFont(ofSize: 13)
        hostLabel.textColor = .secondaryLabel
        hostLabel.lineBreakMode = .byTruncatingMiddle
        let hostWrap = UIView()
        hostLabel.translatesAutoresizingMaskIntoConstraints = false
        hostWrap.addSubview(hostLabel)
        NSLayoutConstraint.activate([
            hostLabel.leadingAnchor.constraint(equalTo: hostWrap.leadingAnchor, constant: 12),
            hostLabel.trailingAnchor.constraint(equalTo: hostWrap.trailingAnchor, constant: -4),
            hostLabel.centerYAnchor.constraint(equalTo: hostWrap.centerYAnchor),
            hostLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
        ])
        glass = ArticleEditorUI.pill([
            UIButton(),
            ArticleEditorUI.textButton("Edit", size: 14, weight: .semibold) { [weak self] in self?.onEdit?() },
            ArticleEditorUI.textButton("Open", size: 14, weight: .semibold) { [weak self] in self?.onOpen?() },
        ])
        if let row = glass.contentView.subviews.first as? UIStackView, let placeholder = row.arrangedSubviews.first {
            row.removeArrangedSubview(placeholder)
            placeholder.removeFromSuperview()
            row.insertArrangedSubview(hostWrap, at: 0)
        }
        addSubview(glass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(host: String, accent: UIColor) {
        hostLabel.text = host
        for case let b as UIButton in (glass.contentView.subviews.first as? UIStackView)?.arrangedSubviews ?? [] {
            b.configuration?.baseForegroundColor = accent
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let s = glass.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return CGSize(width: min(size.width, s.width), height: 36)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
    }
}
