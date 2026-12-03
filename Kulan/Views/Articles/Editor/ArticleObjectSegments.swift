import UIKit
import Combine

// THE NON-TEXT PARTS OF THE EDITOR PAGE (SPEC.md 4.3.3, 4.3.6, 11.3): the title field, the cover,
// pictures, dividers and the quiet row for a block this build does not know. Each object can be
// selected (2 pt accent ring + a small glass pill of actions under it), moved and removed; the editor
// controller does the model work through the callbacks.

// MARK: - Small shared UI pieces

@MainActor enum ArticleEditorUI {
    /// The app's interactive glass, as the composer's pills use it.
    static func glass(capsule: Bool = true, tint: UIColor? = nil) -> UIVisualEffectView {
        let g = UIGlassEffect(style: .regular)
        g.isInteractive = true
        if let tint { g.tintColor = tint }
        let v = UIVisualEffectView(effect: g)
        if capsule { v.cornerConfiguration = .capsule() }
        return v
    }

    /// Our own `ic_*` drawing when the asset exists, else the system glyph of the same meaning.
    /// Own drawings show on their full 24 pt canvas, padding included (the iOS toolbar icon size,
    /// as everywhere else in the app); `size` and `weight` are the system glyph's point size only.
    /// Most ic_* files ARE that 24 x 24 canvas and are used as they are. A file exported at another
    /// size (ic_sticker and ic_camera are 64 x 64) has its whole canvas drawn into 24 x 24, so it
    /// matches its neighbours instead of spilling out of the capsule (the buttons use zero insets).
    nonisolated static func icon(_ asset: String, system: String, size: CGFloat = 20,
                                 weight: UIImage.SymbolWeight = .medium) -> UIImage? {
        if let own = UIImage(named: asset) {
            let canvas: CGFloat = 24
            let src = own.size
            guard src.width > 0, src.height > 0,
                  abs(src.width - canvas) > 0.5 || abs(src.height - canvas) > 0.5 else {
                return own.withRenderingMode(.alwaysTemplate)
            }
            let box = CGSize(width: canvas, height: canvas)
            let scale = min(box.width / src.width, box.height / src.height)
            let fit = CGSize(width: src.width * scale, height: src.height * scale)
            let rect = CGRect(x: (box.width - fit.width) / 2, y: (box.height - fit.height) / 2,
                              width: fit.width, height: fit.height)
            let drawn = UIGraphicsImageRenderer(size: box).image { _ in own.draw(in: rect) }
            return drawn.withRenderingMode(.alwaysTemplate)
        }
        return UIImage(systemName: system, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))
    }

    static func textButton(_ title: String, size: CGFloat = 15, weight: UIFont.Weight = .medium,
                           color: UIColor = .label, action: @escaping () -> Void) -> UIButton {
        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = color
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        var attr = AttributedString(title)
        attr.font = UIFont.systemFont(ofSize: size, weight: weight)
        cfg.attributedTitle = attr
        let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in action() })
        b.accessibilityLabel = title
        return b
    }

    /// `color` nil = the button's `tintColor` draws the glyph (the chrome sets it per theme).
    static func iconButton(_ image: UIImage?, label: String, color: UIColor? = nil, action: (() -> Void)?) -> UIButton {
        var cfg = UIButton.Configuration.plain()
        cfg.image = image
        if let color { cfg.baseForegroundColor = color }
        cfg.contentInsets = .zero
        let b: UIButton
        if let action {
            b = UIButton(configuration: cfg, primaryAction: UIAction { _ in action() })
        } else {
            b = UIButton(configuration: cfg)
        }
        b.accessibilityLabel = label
        return b
    }

    /// A glass capsule holding text buttons side by side (the picture's action pill).
    static func pill(_ buttons: [UIButton]) -> UIVisualEffectView {
        let glass = glass()
        let row = UIStackView(arrangedSubviews: buttons)
        row.axis = .horizontal
        row.spacing = 0
        row.alignment = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])
        return glass
    }

    /// The crop of an aspect-filled picture inside `frame`, moved toward the focus point (0...1).
    nonisolated static func focusFrame(imageSize: CGSize, in frame: CGSize, focus: CGPoint) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, frame.width > 0, frame.height > 0 else {
            return CGRect(origin: .zero, size: frame)
        }
        let scale = max(frame.width / imageSize.width, frame.height / imageSize.height)
        let w = imageSize.width * scale, h = imageSize.height * scale
        let fx = min(max(focus.x, 0), 1), fy = min(max(focus.y, 0), 1)
        return CGRect(x: -(w - frame.width) * fx, y: -(h - frame.height) * fy, width: w, height: h)
    }
}

// MARK: - A row of the page

/// One arranged view of the page's stack. Text rows sit in the text column (layout margins set by
/// the controller); object rows span the page and inset their own content by `columnInset`.
final class ArticleSegmentRow: UIView {
    enum Kind { case cover, title, text, object }
    let kind: Kind
    let key: String
    let content: UIView

    init(kind: Kind, key: String, content: UIView) {
        self.kind = kind
        self.key = key
        self.content = content
        super.init(frame: .zero)
        insetsLayoutMarginsFromSafeArea = false
        preservesSuperviewLayoutMargins = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let bleeds = kind == .cover || kind == .object
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: bleeds ? leadingAnchor : layoutMarginsGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: bleeds ? trailingAnchor : layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Title

/// The title field: New York Bold 30/36, one line of text that wraps, "Title" placeholder at 30%.
final class ArticleTitleView: UITextView {
    weak var undoHost: ArticleTextSegmentHost?
    private let placeholder = UILabel()
    let counter = UILabel()

    init() {
        super.init(frame: .zero, textContainer: nil)
        isScrollEnabled = false
        textContainerInset = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 30)
        textContainer.lineFragmentPadding = 0
        backgroundColor = .clear
        dataDetectorTypes = []
        returnKeyType = .next
        placeholder.text = "Title"
        placeholder.isUserInteractionEnabled = false
        addSubview(placeholder)
        counter.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        counter.isHidden = true
        addSubview(counter)
        accessibilityLabel = "Title"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var undoManager: UndoManager? { undoHost?.editorUndoManager ?? super.undoManager }

    private var counterColor: UIColor = .secondaryLabel

    func apply(theme: ArticleTheme) {
        let attrs = ArticleStyler(theme: theme, mode: .editor).lineAttributes(.title)
        tintColor = theme.accent
        placeholder.font = theme.font(.title)
        placeholder.textColor = theme.color(.title).withAlphaComponent(0.3)
        counterColor = theme.palette.secondary
        let current = text ?? ""
        let sel = selectedRange
        replaceAll(NSAttributedString(string: current, attributes: attrs))
        typingAttributes = attrs
        if sel.location + sel.length <= (current as NSString).length { selectedRange = sel }
        refresh()
    }

    func setTitle(_ title: String, theme: ArticleTheme) {
        guard title != text else { return }
        let attrs = ArticleStyler(theme: theme, mode: .editor).lineAttributes(.title)
        replaceAll(NSAttributedString(string: title, attributes: attrs))
        typingAttributes = attrs
        refresh()
    }

    /// Through the text storage: `attributedText =` would clear the editor's shared undo manager.
    private func replaceAll(_ text: NSAttributedString) {
        textStorage.beginEditing()
        textStorage.setAttributedString(text)
        textStorage.endEditing()
        let n = text.length
        if selectedRange.location + selectedRange.length > n { selectedRange = NSRange(location: n, length: 0) }
        invalidateIntrinsicContentSize()
    }

    /// Placeholder and the counter: shown from 100 scalars, red at the limit (4.3.3).
    func refresh() {
        let n = (text ?? "").unicodeScalars.count
        placeholder.isHidden = n > 0
        let left = ArticleLimits.titleMax - n
        counter.isHidden = n < 100
        counter.text = "\(max(0, left))"
        counter.textColor = left <= 0 ? .systemRed : counterColor
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholder.sizeToFit()
        placeholder.frame.origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
        counter.sizeToFit()
        counter.frame.origin = CGPoint(x: bounds.width - counter.bounds.width, y: bounds.height - counter.bounds.height - 4)
    }
}

// MARK: - Upload badge (ring or Retry)

/// The 28 pt glass ring while a picture uploads; a glass "Retry" pill when it failed.
final class ArticleUploadBadge: UIView {
    enum State { case done, uploading, failed }
    var onRetry: (() -> Void)?
    /// The `UploadProgress` id of this picture's upload ("article-<key>"): the ring fills with the
    /// bytes sent; the spinner shows until the first bytes go (slot and link still being asked).
    var progressId: String? { didSet { if progressId != oldValue { showProgress() } } }
    private let ring = ArticleEditorUI.glass()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let arc = CAShapeLayer()
    private var progressWatch: AnyCancellable?
    private lazy var retry: UIVisualEffectView = ArticleEditorUI.pill([
        ArticleEditorUI.textButton("Retry", size: 14, weight: .semibold) { [weak self] in self?.onRetry?() },
    ])

    var state: State = .done { didSet { update() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        ring.contentView.addSubview(spinner)
        arc.fillColor = UIColor.clear.cgColor
        arc.strokeColor = UIColor.label.cgColor
        arc.lineWidth = 2
        arc.lineCap = .round
        arc.strokeEnd = 0
        arc.isHidden = true
        ring.contentView.layer.addSublayer(arc)
        addSubview(ring)
        addSubview(retry)
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func update() {
        ring.isHidden = state != .uploading
        retry.isHidden = state != .failed
        isUserInteractionEnabled = state == .failed
        accessibilityLabel = state == .uploading ? "Uploading" : (state == .failed ? "Upload failed. Retry" : nil)
        if state == .uploading {
            if progressWatch == nil {
                // objectWillChange fires before the write: the hop to the next main turn reads the new value.
                progressWatch = UploadProgress.shared.objectWillChange
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.showProgress() }
            }
        } else {
            progressWatch = nil
        }
        showProgress()
        setNeedsLayout()
    }

    /// Spinner until bytes move, then a thin ring that fills.
    private func showProgress() {
        let f = state == .uploading ? (UploadProgress.shared.fraction(progressId) ?? 0) : 0
        let filling = state == .uploading && f > 0
        arc.isHidden = !filling
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.strokeEnd = CGFloat(f)
        CATransaction.commit()
        if state == .uploading, !filling { spinner.startAnimating() } else { spinner.stopAnimating() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ring.frame = CGRect(x: bounds.width - 28, y: 0, width: 28, height: 28)
        spinner.center = CGPoint(x: 14, y: 14)
        spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        arc.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        arc.path = UIBezierPath(arcCenter: CGPoint(x: 14, y: 14), radius: 8, startAngle: -.pi / 2,
                                endAngle: .pi * 1.5, clockwise: true).cgPath
        arc.strokeColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
        let w: CGFloat = 84
        retry.frame = CGRect(x: bounds.width - w, y: 0, width: w, height: 34)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        state == .failed && retry.frame.contains(point)
    }
}

// MARK: - Object base

/// A selectable object of the body: picture, divider, unknown block. `columnInset` = the text
/// column's side margin; selected = ring + the action pill under it.
class ArticleObjectView: UIView, UIGestureRecognizerDelegate {
    let blockId: String
    var theme: ArticleTheme { didSet { themeChanged() } }
    var columnInset: CGFloat = ArticleTheme.sideMargin { didSet { if columnInset != oldValue { relayout() } } }
    var onTap: (() -> Void)?
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    var onRemove: (() -> Void)?

    var isSelectedObject = false {
        didSet {
            guard isSelectedObject != oldValue else { return }
            pill?.isHidden = !isSelectedObject
            ringChanged()
            relayout()
            if isSelectedObject { UIAccessibility.post(notification: .layoutChanged, argument: pill) }
        }
    }

    /// The glass pill of actions under the object (made by the subclass).
    var pill: UIView?
    static let pillHeight: CGFloat = 36
    static let pillGap: CGFloat = 10

    init(blockId: String, theme: ArticleTheme) {
        self.blockId = blockId
        self.theme = theme
        super.init(frame: .zero)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        addGestureRecognizer(tap)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onTap?() }

    /// Taps on the caption field and the pill's buttons stay theirs (no select, no end of editing).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let v = touch.view else { return true }
        if v is UIControl { return false }
        if let pill, v.isDescendant(of: pill) { return false }
        return true
    }

    func installPill(_ view: UIView) {
        pill = view
        view.isHidden = !isSelectedObject
        addSubview(view)
    }

    /// Move up / Move down / Remove, as a menu (picture's "More", divider's pill).
    func moreMenu(extra: [UIMenuElement] = []) -> UIMenu {
        var items = extra
        items.append(UIAction(title: "Move up", image: UIImage(systemName: "arrow.up")) { [weak self] _ in self?.onMoveUp?() })
        items.append(UIAction(title: "Move down", image: UIImage(systemName: "arrow.down")) { [weak self] _ in self?.onMoveDown?() })
        items.append(UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            self?.onRemove?()
        })
        return UIMenu(children: items)
    }

    /// The height of the object itself (without the pill); subclasses override.
    func contentHeight(for width: CGFloat) -> CGFloat { 0 }
    func ringChanged() {}
    func themeChanged() {}

    func relayout() {
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private var lastWidth: CGFloat = 0

    override var intrinsicContentSize: CGSize {
        let w = bounds.width > 0 ? bounds.width : (window?.bounds.width ?? 390)
        var h = contentHeight(for: w)
        if isSelectedObject { h += Self.pillGap + Self.pillHeight }
        return CGSize(width: UIView.noIntrinsicMetric, height: ceil(h))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
        if let pill {
            let w = min(pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width, bounds.width - 24)
            pill.frame = CGRect(x: (bounds.width - w) / 2, y: contentHeight(for: bounds.width) + Self.pillGap,
                                width: w, height: Self.pillHeight)
        }
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            [UIAccessibilityCustomAction(name: "Move up") { [weak self] _ in self?.onMoveUp?(); return true },
             UIAccessibilityCustomAction(name: "Move down") { [weak self] _ in self?.onMoveDown?(); return true },
             UIAccessibilityCustomAction(name: "Remove") { [weak self] _ in self?.onRemove?(); return true }]
        }
        set {}
    }
}

// MARK: - Picture

final class ArticleImageSegment: ArticleObjectView, UITextFieldDelegate {
    private(set) var image: ArticleImage
    let picture = UIImageView()
    let badge = ArticleUploadBadge()
    let captionField = UITextField()
    private var loadedKey: String?
    private var captionEditing = false

    var onCaptionChanged: ((String) -> Void)?
    var onDescribe: (() -> Void)?
    var onToggleWide: (() -> Void)?
    var onReplace: (() -> Void)?
    var onRetry: (() -> Void)? { didSet { badge.onRetry = onRetry } }
    /// Loads the bitmap (local file or uploaded reference) at the given pixel size.
    var loader: ((ArticleImage, Int) async -> UIImage?)?

    private var wideButton: UIButton?

    init(block: ArticleBlock, image: ArticleImage, theme: ArticleTheme) {
        self.image = image
        super.init(blockId: block.id, theme: theme)
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.layer.cornerCurve = .continuous
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        addSubview(picture)
        addSubview(badge)
        captionField.placeholder = "Add a caption"
        captionField.font = .systemFont(ofSize: 14)
        captionField.returnKeyType = .done
        captionField.delegate = self
        captionField.addTarget(self, action: #selector(captionTyped), for: .editingChanged)
        addSubview(captionField)

        let wide = ArticleEditorUI.textButton(image.wide ? "Inset" : "Wide", size: 14) { [weak self] in self?.onToggleWide?() }
        wideButton = wide
        var moreCfg = UIButton.Configuration.plain()
        var moreTitle = AttributedString("More")
        moreTitle.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        moreCfg.attributedTitle = moreTitle
        moreCfg.baseForegroundColor = .label
        moreCfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        let more = UIButton(configuration: moreCfg)
        more.showsMenuAsPrimaryAction = true
        more.accessibilityLabel = "More"
        installPill(ArticleEditorUI.pill([
            ArticleEditorUI.textButton("Caption", size: 14) { [weak self] in self?.beginCaption() },
            ArticleEditorUI.textButton("Describe", size: 14) { [weak self] in self?.onDescribe?() },
            wide,
            more,
        ]))
        more.menu = moreMenu(extra: [UIAction(title: "Replace", image: UIImage(systemName: "photo")) { [weak self] _ in
            self?.onReplace?()
        }])
        themeChanged()
        update(image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ image: ArticleImage) {
        let keyChanged = image.k != self.image.k
        self.image = image
        if captionField.text != (image.cap ?? ""), !captionEditing { captionField.text = image.cap }
        picture.accessibilityLabel = image.alt?.isEmpty == false ? image.alt : (image.cap?.isEmpty == false ? image.cap : "Picture")
        if var cfg = wideButton?.configuration {
            var t = AttributedString(image.wide ? "Inset" : "Wide")
            t.font = UIFont.systemFont(ofSize: 14, weight: .medium)
            cfg.attributedTitle = t
            wideButton?.configuration = cfg
        }
        if picture.image == nil, let bh = image.bh { picture.image = BlurHash.decode(bh) }
        // A local key turning into the uploaded reference is the same picture: keep the bitmap.
        if keyChanged, loadedKey != nil, !(self.image.isLocal) { loadedKey = image.k }
        relayout()
        load()
    }

    func setUpload(_ state: ArticleUploadBadge.State) { badge.state = state }

    private func load() {
        guard loadedKey != image.k, let loader else { return }
        let want = image
        loadedKey = image.k
        let px = Int(max(UIScreen.main.bounds.width, 320) * UIScreen.main.scale)
        Task { @MainActor [weak self] in
            let img = await loader(want, px)
            guard let self, self.image.k == want.k || self.loadedKey == want.k else { return }
            if let img { self.picture.image = img }
        }
    }

    func beginCaption() {
        captionEditing = true
        captionField.isHidden = false
        relayout()
        captionField.becomeFirstResponder()
    }

    @objc private func captionTyped() {
        var t = captionField.text ?? ""
        t = ArticleHygiene.stripRefused(t, allowNewline: false, allowTab: false)
        if t.unicodeScalars.count > ArticleContract.maxCaptionLength {
            t = String(String.UnicodeScalarView(t.unicodeScalars.prefix(ArticleContract.maxCaptionLength)))
        }
        if t != captionField.text { captionField.text = t }
        onCaptionChanged?(t)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        captionEditing = false
        relayout()
    }

    override func themeChanged() {
        captionField.textColor = theme.color(.caption)
        captionField.tintColor = theme.accent
        captionField.attributedPlaceholder = NSAttributedString(
            string: "Add a caption", attributes: [.foregroundColor: theme.palette.secondary.withAlphaComponent(0.6)])
        picture.backgroundColor = theme.palette.codePanel
        ringChanged()
    }

    override func ringChanged() {
        picture.layer.borderWidth = isSelectedObject ? 2 : 0
        picture.layer.borderColor = theme.accent.cgColor
    }

    private var showsCaption: Bool { captionEditing || !(image.cap ?? "").isEmpty || isSelectedObject }

    private func pictureFrame(for width: CGFloat) -> CGRect {
        let column = image.wide ? width : max(40, width - 2 * columnInset)
        let scale = window?.screen.scale ?? UIScreen.main.scale
        // Never upscaled past its pixel size (smaller pictures are centred), height capped at 1.25 x width.
        var w = image.wide ? column : min(column, CGFloat(max(image.w, 1)) / scale)
        var h = w * image.aspect
        if h > w * ArticleMetrics.imageMaxRatio {
            h = w * ArticleMetrics.imageMaxRatio
            w = min(w, h / max(image.aspect, 0.01))
        }
        return CGRect(x: (width - w) / 2, y: 0, width: w, height: h)
    }

    override func contentHeight(for width: CGFloat) -> CGFloat {
        var h = pictureFrame(for: width).height
        if showsCaption { h += ArticleMetrics.captionGap + 22 }
        return h
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let f = pictureFrame(for: bounds.width)
        picture.frame = f
        picture.layer.cornerRadius = image.wide ? 0 : ArticleMetrics.imageCorner
        badge.frame = CGRect(x: f.maxX - 96, y: f.minY + 8, width: 88, height: 34)
        captionField.isHidden = !showsCaption
        captionField.frame = CGRect(x: columnInset, y: f.maxY + ArticleMetrics.captionGap,
                                    width: bounds.width - 2 * columnInset, height: 22)
    }
}

// MARK: - Divider

final class ArticleDividerSegment: ArticleObjectView {
    private let dots = ArticleDotsView()

    override init(blockId: String, theme: ArticleTheme) {
        super.init(blockId: blockId, theme: theme)
        dots.theme = theme
        dots.isUserInteractionEnabled = false
        addSubview(dots)
        installPill(ArticleEditorUI.pill([
            ArticleEditorUI.textButton("Move up", size: 14) { [weak self] in self?.onMoveUp?() },
            ArticleEditorUI.textButton("Move down", size: 14) { [weak self] in self?.onMoveDown?() },
            ArticleEditorUI.textButton("Remove", size: 14, color: .systemRed) { [weak self] in self?.onRemove?() },
        ]))
        isAccessibilityElement = true
        accessibilityLabel = "Divider"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func contentHeight(for width: CGFloat) -> CGFloat { 24 }

    override func themeChanged() {
        dots.theme = theme
        dots.setNeedsDisplay()
    }

    override func ringChanged() {
        dots.layer.borderWidth = isSelectedObject ? 2 : 0
        dots.layer.borderColor = theme.accent.cgColor
        dots.layer.cornerRadius = 12
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        dots.frame = CGRect(x: (bounds.width - 88) / 2, y: 0, width: 88, height: 24)
    }
}

/// Three dots, drawn by the shared decor (the same as the reader's divider).
final class ArticleDotsView: UIView {
    var theme: ArticleTheme?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let theme, let ctx = UIGraphicsGetCurrentContext() else { return }
        ArticleDecor.drawDots(in: ctx, center: CGPoint(x: bounds.midX, y: bounds.midY), endMark: false, theme: theme)
    }
}

// MARK: - A block this build does not know

final class ArticleUnknownSegment: ArticleObjectView {
    private let label = UILabel()
    private let capsule = UIView()

    override init(blockId: String, theme: ArticleTheme) {
        super.init(blockId: blockId, theme: theme)
        label.text = ArticleDecor.unknownText
        label.font = .systemFont(ofSize: 14)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        capsule.layer.cornerCurve = .continuous
        capsule.addSubview(label)
        addSubview(capsule)
        installPill(ArticleEditorUI.pill([
            ArticleEditorUI.textButton("Move up", size: 14) { [weak self] in self?.onMoveUp?() },
            ArticleEditorUI.textButton("Move down", size: 14) { [weak self] in self?.onMoveDown?() },
            ArticleEditorUI.textButton("Remove", size: 14, color: .systemRed) { [weak self] in self?.onRemove?() },
        ]))
        isAccessibilityElement = true
        accessibilityLabel = ArticleDecor.unknownText
        themeChanged()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func contentHeight(for width: CGFloat) -> CGFloat { ArticleMetrics.unknownRowHeight }

    override func themeChanged() {
        label.textColor = theme.palette.secondary
        capsule.backgroundColor = theme.palette.text.withAlphaComponent(0.06)
    }

    override func ringChanged() {
        capsule.layer.borderWidth = isSelectedObject ? 2 : 0
        capsule.layer.borderColor = theme.accent.cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        capsule.frame = CGRect(x: columnInset, y: 0, width: bounds.width - 2 * columnInset, height: ArticleMetrics.unknownRowHeight)
        capsule.layer.cornerRadius = ArticleMetrics.unknownRowHeight / 2
        label.frame = capsule.bounds.insetBy(dx: 14, dy: 0)
    }
}

// MARK: - Cover

/// The cover, full bleed above the title (11.3), with a glass "Change" pill: Replace, Adjust focus,
/// Caption, Remove.
final class ArticleCoverSegment: UIView {
    private(set) var cover: ArticleCover
    private let clip = UIView()
    let picture = UIImageView()
    let badge = ArticleUploadBadge()
    private let change: UIButton
    private let changeGlass = ArticleEditorUI.glass()
    private var loadedKey: String?
    private var lastWidth: CGFloat = 0

    var onReplace: (() -> Void)?
    var onAdjustFocus: (() -> Void)?
    var onCaption: (() -> Void)?
    var onRemove: (() -> Void)?
    var onRetry: (() -> Void)? { didSet { badge.onRetry = onRetry } }
    var loader: ((ArticleCover, Int) async -> UIImage?)?

    init(cover: ArticleCover) {
        self.cover = cover
        var cfg = UIButton.Configuration.plain()
        var t = AttributedString("Change")
        t.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        cfg.attributedTitle = t
        cfg.baseForegroundColor = .label
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        change = UIButton(configuration: cfg)
        super.init(frame: .zero)
        clip.clipsToBounds = true
        clip.addSubview(picture)
        picture.contentMode = .scaleToFill
        addSubview(clip)
        change.showsMenuAsPrimaryAction = true
        change.accessibilityLabel = "Change cover"
        change.menu = UIMenu(children: [
            UIAction(title: "Replace", image: UIImage(systemName: "photo")) { [weak self] _ in self?.onReplace?() },
            UIAction(title: "Adjust focus", image: UIImage(systemName: "viewfinder")) { [weak self] _ in self?.onAdjustFocus?() },
            UIAction(title: "Caption", image: UIImage(systemName: "text.below.photo")) { [weak self] _ in self?.onCaption?() },
            UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.onRemove?()
            },
        ])
        change.translatesAutoresizingMaskIntoConstraints = false
        changeGlass.contentView.addSubview(change)
        NSLayoutConstraint.activate([
            change.leadingAnchor.constraint(equalTo: changeGlass.contentView.leadingAnchor),
            change.trailingAnchor.constraint(equalTo: changeGlass.contentView.trailingAnchor),
            change.topAnchor.constraint(equalTo: changeGlass.contentView.topAnchor),
            change.bottomAnchor.constraint(equalTo: changeGlass.contentView.bottomAnchor),
        ])
        addSubview(changeGlass)
        addSubview(badge)
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        update(cover)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ cover: ArticleCover) {
        let wasLocal = self.cover.isLocal
        self.cover = cover
        picture.accessibilityLabel = cover.alt?.isEmpty == false ? cover.alt : "Cover"
        if let tint = ArticleColor.hex(cover.tint) { clip.backgroundColor = tint }
        if picture.image == nil, let bh = cover.bh { picture.image = BlurHash.decode(bh) }
        if wasLocal, !cover.isLocal, loadedKey != nil { loadedKey = cover.k }
        setNeedsLayout()
        load()
    }

    func setUpload(_ state: ArticleUploadBadge.State) { badge.state = state }

    private func load() {
        guard loadedKey != cover.k, let loader else { return }
        let want = cover
        loadedKey = cover.k
        let px = Int(max(UIScreen.main.bounds.width, 320) * UIScreen.main.scale)
        Task { @MainActor [weak self] in
            let img = await loader(want, px)
            guard let self, let img else { return }
            self.picture.image = img
            self.setNeedsLayout()
        }
    }

    func reload() {
        loadedKey = nil
        load()
    }

    static func height(for width: CGFloat) -> CGFloat { min(width * 0.75, 380) }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.height(for: bounds.width > 0 ? bounds.width : 390))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
        clip.frame = bounds
        let size = picture.image?.size ?? CGSize(width: cover.w, height: cover.h)
        picture.frame = ArticleEditorUI.focusFrame(imageSize: size, in: bounds.size, focus: cover.focus)
        let w = max(96, change.intrinsicContentSize.width)
        changeGlass.frame = CGRect(x: bounds.width - w - 16, y: bounds.height - 36 - 14, width: w, height: 36)
        badge.frame = CGRect(x: bounds.width - 96 - 16, y: 14, width: 88, height: 34)
    }
}
