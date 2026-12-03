import SwiftUI
import UIKit

// WAYS INTO THE EDITOR (SPEC.md 4.3.2) and the small screens around it.
//
// Other lanes call these (the thread's attach tile, channel info, the card's long-press menu):
//   ArticleEditor.start(conv:me:accent:onPublished:onOpenLive:)        attach tile "Article"
//   ArticleEditor.showDrafts(conv:me:accent:onPublished:onOpenLive:)   channel info "Drafts (n)"
//   ArticleEditor.openEdit(conv:me:aid:accent:onPublished:onOpenLive:) "Edit article" / "Continue editing"
// Every door checks `ArticleFeature.canWrite` (and `editsOn` for edits); reading is never gated.
// The editor opens as a large sheet with a grabber (11.3); swiping it down saves and closes, like X.

@MainActor enum ArticleEditor {

    static func context(_ conv: Conversation, accent: UIColor?, onPublished: ((String, Int, ArticleDoc) -> Void)?,
                        onOpenLive: ((String) -> Void)?) -> ArticleEditorContext {
        ArticleEditorContext(cid: conv.id, channelName: conv.title, accent: accent, onPublished: onPublished, onOpenLive: onOpenLive,
                             followers: conv.subscriberCount)
    }

    /// The attach tile. No drafts here: a new editor at once (nothing is created until the first real
    /// input). Drafts: the small "Articles" sheet (New article, 3 latest, All drafts).
    static func start(conv: Conversation, me: String, accent: UIColor?,
                      onPublished: ((String, Int, ArticleDoc) -> Void)? = nil, onOpenLive: ((String) -> Void)? = nil) {
        guard ArticleFeature.canWrite(conv, me: me) else { return }
        let ctx = context(conv, accent: accent, onPublished: onPublished, onOpenLive: onOpenLive)
        let model = ArticleDraftsModel(cid: conv.id, uid: me)
        let load = Task { @MainActor in await model.load() }
        Task { @MainActor in
            // Wait briefly for the server list; a slow network never holds the writer back.
            let deadline = Date().addingTimeInterval(0.9)
            while model.loading, Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
            if model.loading, model.rows.isEmpty {
                load.cancel()
                present(session: .startNew(cid: conv.id, uid: me), context: ctx)
                return
            }
            if model.rows.isEmpty {
                present(session: .startNew(cid: conv.id, uid: me), context: ctx)
            } else {
                showStartSheet(model: model, me: me, ctx: ctx)
            }
        }
    }

    private static func showStartSheet(model: ArticleDraftsModel, me: String, ctx: ArticleEditorContext) {
        let box = ArticleHostBox()
        let accent = Color(ctx.accent ?? ArticleColor.fariinAccent)
        let sheet = ArticleStartSheet(rows: model.rows, accent: accent,
                                      onNew: {
                                          box.vc?.dismiss(animated: true) {
                                              present(session: .startNew(cid: ctx.cid, uid: me), context: ctx)
                                          }
                                      },
                                      onOpen: { row in
                                          box.vc?.dismiss(animated: true) { openDraft(row, me: me, ctx: ctx) }
                                      },
                                      onAll: {
                                          box.vc?.dismiss(animated: true) { showDrafts(model: model, me: me, ctx: ctx) }
                                      })
        let host = UIHostingController(rootView: sheet)
        box.vc = host
        let rows = min(3, model.rows.count)
        let height = 70 + 52 + CGFloat(rows) * 76 + 60
        if let s = host.sheetPresentationController {
            s.detents = [.custom { _ in height }]
            s.prefersGrabberVisible = true
        }
        topPresenter()?.present(host, animated: true)
    }

    /// The full drafts list (channel info "Drafts (n)", or "All drafts").
    static func showDrafts(conv: Conversation, me: String, accent: UIColor?,
                           onPublished: ((String, Int, ArticleDoc) -> Void)? = nil, onOpenLive: ((String) -> Void)? = nil) {
        guard ArticleFeature.canWrite(conv, me: me) else { return }
        let ctx = context(conv, accent: accent, onPublished: onPublished, onOpenLive: onOpenLive)
        showDrafts(model: ArticleDraftsModel(cid: conv.id, uid: me), me: me, ctx: ctx)
    }

    private static func showDrafts(model: ArticleDraftsModel, me: String, ctx: ArticleEditorContext) {
        let box = ArticleHostBox()
        let view = ArticleDraftsView(model: model, accent: Color(ctx.accent ?? ArticleColor.fariinAccent),
                                     onOpen: { row in box.vc?.dismiss(animated: true) { openDraft(row, me: me, ctx: ctx) } },
                                     onClose: { box.vc?.dismiss(animated: true) })
        let host = UIHostingController(rootView: view)
        box.vc = host
        if let s = host.sheetPresentationController {
            s.detents = [.medium(), .large()]
            s.prefersGrabberVisible = true
        }
        topPresenter()?.present(host, animated: true)
    }

    static func openDraft(_ row: ArticleDraftRow, me: String, ctx: ArticleEditorContext) {
        // Its closed editor is still finishing a save or an upload: continue on that session.
        if let kept = ArticleSessionKeeper.take(localId: row.localId, aid: row.aid, mode: row.aid == nil ? nil : row.mode) {
            present(session: kept, context: ctx)
            return
        }
        if row.aid == nil, let localId = row.localId,
           let local = ArticleDraftStore.localDrafts(uid: me, cid: ctx.cid).first(where: { $0.localId == localId }) {
            present(session: .resume(local), context: ctx)
            return
        }
        guard let aid = row.aid else { return }
        if row.mode == .edit {
            openEdit(cid: ctx.cid, me: me, aid: aid, ctx: ctx)
            return
        }
        // On this phone too: open it now and check the server behind it (no wait on a callable).
        if let s = ArticleDraftSession.openLocalFirst(cid: ctx.cid, uid: me, aid: aid) {
            present(session: s, context: ctx)
            return
        }
        Task { @MainActor in
            do {
                let s = try await ArticleDraftSession.open(cid: ctx.cid, uid: me, aid: aid)
                present(session: s, context: ctx)
            } catch {
                ToastNotice.show(ArticleError(error).text)
            }
        }
    }

    /// "Edit article" / "Continue editing" on a published card (author or owner).
    static func openEdit(conv: Conversation, me: String, aid: String, accent: UIColor?,
                         onPublished: ((String, Int, ArticleDoc) -> Void)? = nil, onOpenLive: ((String) -> Void)? = nil) {
        guard ArticleFeature.canWrite(conv, me: me) else { return }
        openEdit(cid: conv.id, me: me, aid: aid, ctx: context(conv, accent: accent, onPublished: onPublished, onOpenLive: onOpenLive))
    }

    static func openEdit(cid: String, me: String, aid: String, ctx: ArticleEditorContext, takeOver: Bool = false) {
        guard ArticleFeature.editsOn else { return ToastNotice.show(ArticleReason.off.text()) }
        if !takeOver, let kept = ArticleSessionKeeper.take(localId: nil, aid: aid, mode: .edit) {
            present(session: kept, context: ctx)
            return
        }
        Task { @MainActor in
            do {
                switch try await ArticleDraftSession.openEdit(cid: cid, uid: me, aid: aid, takeOver: takeOver) {
                case .session(let s):
                    present(session: s, context: ctx)
                case .editingBy(_, let name, _):
                    let who = (name ?? "").isEmpty ? "Another admin" : (name ?? "")
                    GlassConfirmDoor.show(title: "\(who) is editing this article",
                                          message: "If you open it, their unsaved changes stay on their phone and they can't save here.",
                                          confirm: "Open anyway", confirmColor: .accentColor) {
                        openEdit(cid: cid, me: me, aid: aid, ctx: ctx, takeOver: true)
                    }
                }
            } catch {
                ToastNotice.show(ArticleError(error).text)
            }
        }
    }

    /// Opens an editor on a session (large sheet, grabber, no accidental dismiss).
    static func present(session: ArticleDraftSession, context: ArticleEditorContext, from presenter: UIViewController? = nil) {
        let editor = ArticleEditorController(session: session, context: context)
        editor.modalPresentationStyle = .pageSheet
        if let sheet = editor.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        editor.presentationController?.delegate = editor
        guard let from = presenter ?? topPresenter() else { return }
        Haptics.prepare(.light)
        from.present(editor, animated: true)
    }

    static func topPresenter() -> UIViewController? {
        var vc = AppWindow.rootViewController
        while let next = vc?.presentedViewController, !next.isBeingDismissed { vc = next }
        return vc
    }
}

final class ArticleHostBox {
    weak var vc: UIViewController?
}

/// The editor for SwiftUI callers that present it themselves (`.sheet` / `.fullScreenCover`).
/// `ArticleEditor.present` is the usual way in.
struct ArticleEditorView: UIViewControllerRepresentable {
    let session: ArticleDraftSession
    let editorContext: ArticleEditorContext

    func makeUIViewController(context: Context) -> ArticleEditorController {
        ArticleEditorController(session: session, context: editorContext)
    }

    func updateUIViewController(_ uiViewController: ArticleEditorController, context: Context) {}
}

// MARK: - Preview (used until the reader lane sets ArticleEditorHooks.makePreview)

/// A plain preview of the local document: title, body with the shared styling, pictures inline,
/// a round glass back button top left and a small centred "Preview" title.
final class ArticlePreviewController: UIViewController {
    private let doc: ArticleDoc
    private let theme: ArticleTheme
    private let loader: (String, Int) async -> UIImage?
    private let textView = UITextView(frame: .zero, textContainer: nil)
    private let layoutDelegate: ArticleTextLayoutDelegate
    private var images: [String: UIImage] = [:]
    /// The small "Preview" title has no glass behind it: it fades out as the text scrolls under it.
    private let caption = UILabel()

    init(doc: ArticleDoc, theme: ArticleTheme, loader: @escaping (String, Int) async -> UIImage?) {
        self.doc = doc
        self.theme = theme
        self.loader = loader
        self.layoutDelegate = ArticleTextLayoutDelegate(theme: theme)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = theme.palette.page
        textView.isEditable = false
        textView.backgroundColor = .clear
        textView.textLayoutManager?.delegate = layoutDelegate
        textView.textContainer.lineFragmentPadding = 0
        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)

        // iOS-native round glass back button top left (owner 2026-12-03), not a capsule bar.
        let back = ArticleReaderChrome.circleButton()
        back.configuration?.image = ArticleIcons.image("ic_back", system: "chevron.left", size: 17, weight: .semibold)
        back.accessibilityLabel = "Back"
        back.tintColor = .label
        back.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .primaryActionTriggered)
        back.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(back)
        caption.text = "Preview"
        caption.font = .systemFont(ofSize: 15, weight: .semibold)
        caption.textColor = .secondaryLabel
        caption.accessibilityTraits = .header
        caption.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(caption)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.widthAnchor.constraint(equalToConstant: 44),
            back.heightAnchor.constraint(equalToConstant: 44),
            caption.centerYAnchor.constraint(equalTo: back.centerYAnchor),
            caption.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
        rebuild()
        Task { @MainActor [weak self] in
            guard let self else { return }
            for b in self.doc.blocks {
                guard let img = b.image, self.images[img.k] == nil else { continue }
                if let loaded = await self.loader(img.k, 1_400) {
                    self.images[img.k] = loaded
                    self.rebuild()
                }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let column = ArticleTheme.columnWidth(for: view.bounds.width, safeInsets: view.safeAreaInsets)
        let side = (view.bounds.width - column) / 2
        let inset = UIEdgeInsets(top: view.safeAreaInsets.top + 64, left: side, bottom: 40, right: side)
        if textView.textContainerInset != inset {
            textView.textContainerInset = inset
            rebuild()
        }
    }

    private func rebuild() {
        let styler = ArticleStyler(theme: theme, mode: .editor)
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: (doc.title.isEmpty ? "Title" : doc.title) + "\n",
                                      attributes: styler.lineAttributes(.title)))
        var run: [ArticleBlock] = []
        let column = max(100, view.bounds.width - textView.textContainerInset.left - textView.textContainerInset.right)
        func flush() {
            guard !run.isEmpty else { return }
            out.append(ArticleText.attributed(blocks: run, styling: styler, previousOfFirst: nil, context: doc.blocks))
            out.append(NSAttributedString(string: "\n", attributes: styler.lineAttributes(.body)))
            run = []
        }
        for b in doc.blocks {
            if b.isText {
                run.append(b)
                continue
            }
            flush()
            if let img = b.image {
                let a = NSTextAttachment()
                a.image = images[img.k]
                let w = column
                a.bounds = CGRect(x: 0, y: 0, width: w, height: min(w * img.aspect, w * ArticleMetrics.imageMaxRatio))
                out.append(NSAttributedString(attachment: a))
                var caption = "\n"
                if let cap = img.cap, !cap.isEmpty { caption = "\n" + cap + "\n" }
                out.append(NSAttributedString(string: caption, attributes: styler.lineAttributes(.caption)))
            } else if case .divider = b.kind {
                out.append(NSAttributedString(string: "\u{00B7}  \u{00B7}  \u{00B7}\n",
                                              attributes: styler.lineAttributes(.body, alignment: .center)))
            }
        }
        flush()
        textView.attributedText = out
    }
}

extension ArticlePreviewController: UITextViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        caption.alpha = max(0, min(1, 1 - y / 24))
    }
}

// MARK: - Cover position

/// What the two previews draw besides the picture: the card's and the reader's own words.
struct ArticleCoverPreviewInfo {
    var title: String
    /// The card's line under the cover: the written summary, else the automatic one.
    var summary: String
    /// The reader's line under the title: a written summary only (the reader leaves an automatic one out).
    var subtitle: String?
    var mins: Int
    var rtl: Bool
    /// The cover's average colour (`#RRGGBB`); nil = not known.
    var tint: String?
    var channelName: String
    /// The reader's page colour: its hero colour when the tint is not known.
    var pageColor: UIColor
    /// The reader's title size factor (`ArticleReaderController.heroScale`).
    var heroScale: CGFloat
}

/// The cover's position (4.3.3), owner redesign 2026-12-03: a plain sheet with its own navigation
/// bar (Cancel, "Adjust Cover", Done), a segmented control "Channel post | Article" and ONE large
/// live preview. The channel post is the card's own view (`ArticleCardView`, measured by
/// `ArticleCardLayout`), the article is the reader's own hero geometry (`ArticleHeroModel`), so
/// the crop shown is the crop people will see. Dragging the photo moves it inside the frame; both
/// places share the one focus point.
final class ArticleCoverFocusController: UIViewController {
    private enum Mode: Int {
        case channel = 0
        case article = 1
    }

    private let image: UIImage
    private var focus: CGPoint
    private let info: ArticleCoverPreviewInfo
    private let onDone: (CGPoint) -> Void
    private var mode: Mode = .channel
    private let segments = UISegmentedControl(items: ["Channel post", "Article"])
    private let stage = ArticleCoverStage()
    private let cardPreview = ArticleCoverCardPreview(frame: .zero)
    private let readerPreview = ArticleCoverReaderPreview(frame: .zero)
    private let hint = UILabel()
    private var builtWidth: CGFloat = 0
    private var panStart: CGPoint = .zero

    init(image: UIImage, focus: CGPoint, info: ArticleCoverPreviewInfo, onDone: @escaping (CGPoint) -> Void) {
        self.image = image
        self.focus = focus
        self.info = info
        self.onDone = onDone
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The page inside its own navigation bar, as a page sheet.
    func inSheet() -> UIViewController {
        let nav = UINavigationController(rootViewController: self)
        nav.modalPresentationStyle = .pageSheet
        nav.navigationBar.tintColor = .fariinAction
        // ⛔ A DOWNWARD DRAG MOVES THE PHOTO, IT NEVER CLOSES THE SHEET (owner 2026-12-03). The
        // stage's pan and the sheet's own swipe-to-close both want a drag down; without this the
        // sheet won and closed mid-drag. Cancel and Done are the only ways out.
        nav.isModalInPresentation = true
        isModalInPresentation = true
        return nav
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        setUpBar()
        setUpContent()
        // Light / dark: the page colour and the fade are drawn as fixed colours, so draw again.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (vc: ArticleCoverFocusController, _: UITraitCollection) in
            vc.builtWidth = 0
            vc.view.setNeedsLayout()
        }
    }

    private func setUpBar() {
        title = "Adjust Cover"
        navigationItem.largeTitleDisplayMode = .never
        let cancel = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        cancel.tintColor = .fariinAction
        navigationItem.leftBarButtonItem = cancel
        let done = UIBarButtonItem(title: "Done", primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.onDone(self.focus)
            self.dismiss(animated: true)
        })
        done.style = .done
        done.tintColor = .fariinAction
        navigationItem.rightBarButtonItem = done
    }

    private func setUpContent() {
        segments.selectedSegmentIndex = Mode.channel.rawValue
        segments.addAction(UIAction { [weak self] _ in self?.modeChanged() }, for: .valueChanged)
        view.addSubview(segments)

        view.addSubview(stage)
        stage.addSubview(cardPreview)
        stage.addSubview(readerPreview)
        readerPreview.isHidden = true
        stage.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panned(_:))))
        stage.isAccessibilityElement = true
        stage.accessibilityLabel = "Cover position"
        stage.accessibilityHint = "Swipe up or down to move the photo."
        stage.accessibilityTraits = .adjustable
        stage.onAdjust = { [weak self] step in self?.nudge(step) }

        hint.text = "Drag the photo to choose what shows."
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = .secondaryLabel
        hint.textAlignment = .center
        hint.numberOfLines = 2
        hint.isAccessibilityElement = false
        view.addSubview(hint)
        updateAccessibilityValue()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        let safe = view.safeAreaInsets
        let segW = min(b.width - 32, 360)
        segments.frame = CGRect(x: ((b.width - segW) / 2).rounded(), y: safe.top + 8, width: segW, height: 32)
        let hintW = max(1, b.width - 48)
        let hintH = ceil(hint.sizeThatFits(CGSize(width: hintW, height: 200)).height)
        hint.frame = CGRect(x: 24, y: b.height - safe.bottom - 16 - hintH, width: hintW, height: hintH)
        let top = segments.frame.maxY + 20
        stage.frame = CGRect(x: 16, y: top, width: max(1, b.width - 32), height: max(120, hint.frame.minY - 16 - top))
        if builtWidth != b.width {
            builtWidth = b.width
            buildPreviews()
        }
        place(cardPreview, natural: cardPreview.naturalSize)
        place(readerPreview, natural: readerPreview.naturalSize)
    }

    private func buildPreviews() {
        let w = view.bounds.width
        let screenH = view.window?.windowScene?.screen.bounds.height ?? UIScreen.main.bounds.height
        // A channel post's width on this phone, inside the stage with a little air.
        cardPreview.configure(info: info, image: image, width: min(max(200, w - 56), 400), focus: focus)
        // The reader is a full-width page; it is shown whole, scaled down to the stage.
        readerPreview.configure(info: info, image: image, width: w, screen: screenH, focus: focus)
    }

    /// The preview at its natural size, scaled down (never up) to fit the stage, centred.
    private func place(_ v: UIView, natural: CGSize) {
        guard natural.width > 0, natural.height > 0, stage.bounds.width > 0, stage.bounds.height > 0 else { return }
        let s = min(1, stage.bounds.width / natural.width, stage.bounds.height / natural.height)
        v.transform = .identity
        v.bounds = CGRect(origin: .zero, size: natural)
        v.center = CGPoint(x: stage.bounds.midX, y: stage.bounds.midY)
        v.transform = CGAffineTransform(scaleX: s, y: s)
    }

    private func modeChanged() {
        mode = Mode(rawValue: segments.selectedSegmentIndex) ?? .channel
        let channel = mode == .channel
        UIView.transition(with: stage, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.cardPreview.isHidden = !channel
            self.readerPreview.isHidden = channel
        }
    }

    // MARK: Moving the photo

    /// The preview on screen: its hero frame (natural points) and its scale on screen.
    private var activeHero: CGSize { mode == .channel ? cardPreview.heroSize : readerPreview.heroSize }
    private var activeScale: CGFloat {
        let shown: UIView = mode == .channel ? cardPreview : readerPreview
        return max(0.01, shown.transform.a)
    }

    /// The picture aspect-filled into the active hero.
    private func filledSize() -> CGSize {
        let hero = activeHero
        let pic = image.size
        guard pic.width > 0, pic.height > 0, hero.width > 0, hero.height > 0 else { return .zero }
        let k = max(hero.width / pic.width, hero.height / pic.height)
        return CGSize(width: pic.width * k, height: pic.height * k)
    }

    /// The focus kept where the active preview can still show it (the frame stops at the picture's
    /// edges), so the photo answers the finger at once on a way back. An axis with nothing to move
    /// keeps its value.
    private func clamped(_ f: CGPoint) -> CGPoint {
        let hero = activeHero
        let shown = filledSize()
        var out = f
        if shown.width > hero.width + 0.5 {
            let half = hero.width / shown.width / 2
            out.x = min(max(f.x, half), 1 - half)
        }
        if shown.height > hero.height + 0.5 {
            let half = hero.height / shown.height / 2
            out.y = min(max(f.y, half), 1 - half)
        }
        return out
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            panStart = clamped(focus)
        case .changed, .ended:
            let t = g.translation(in: stage)
            let s = activeScale
            let shown = filledSize()
            var f = panStart
            // The photo follows the finger: moving it right shows more of its left side.
            if shown.width > 0 { f.x = panStart.x - t.x / s / shown.width }
            if shown.height > 0 { f.y = panStart.y - t.y / s / shown.height }
            focus = clamped(f)
            apply()
        default:
            break
        }
    }

    /// VoiceOver: one step moves the photo a tenth along the axis this preview can move.
    private func nudge(_ step: CGFloat) {
        let hero = activeHero
        let shown = filledSize()
        var f = clamped(focus)
        if shown.height > hero.height + 0.5 {
            f.y -= step
        } else if shown.width > hero.width + 0.5 {
            f.x -= step
        } else {
            return
        }
        focus = clamped(f)
        apply()
    }

    private func apply() {
        cardPreview.setFocus(focus)
        readerPreview.setFocus(focus)
        updateAccessibilityValue()
    }

    private func updateAccessibilityValue() {
        stage.accessibilityValue = "\(Int((focus.x * 100).rounded())) percent across, \(Int((focus.y * 100).rounded())) percent down"
    }
}

/// The preview's frame: takes the drag, and is one adjustable element for VoiceOver.
final class ArticleCoverStage: UIView {
    var onAdjust: ((CGFloat) -> Void)?

    override func accessibilityIncrement() { onAdjust?(0.1) }
    override func accessibilityDecrement() { onAdjust?(-0.1) }
}

/// The channel post as the thread draws it: the card's own view over a bubble of the card's own
/// geometry, the post's time where its footer goes.
final class ArticleCoverCardPreview: UIView {
    private let card = ArticleCardView(frame: .zero)
    private let time = UILabel()
    private var body: BubbleBody.ArticleCardBody?
    private var plan: ArticleCardPlan?
    private var picture: UIImage?
    private(set) var naturalSize: CGSize = .zero
    var heroSize: CGSize { plan?.hero.size ?? .zero }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.cornerRadius = BubbleMetrics.bigCorner
        layer.cornerCurve = .continuous
        addSubview(card)
        time.isAccessibilityElement = false
        addSubview(time)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(info: ArticleCoverPreviewInfo, image: UIImage, width: CGFloat, focus: CGPoint) {
        let words = info.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = ArticleCard(map: ["title": words.isEmpty ? "Title" : words]) else { return }
        c.sum = info.summary
        c.mins = max(1, info.mins)
        c.dir = info.rtl ? .rtl : .ltr
        c.hasCover = true
        c.coverTint = info.tint
        c.coverFocusX = Double(focus.x)
        c.coverFocusY = Double(focus.y)
        // An empty cover url starts no download; the picture in hand is drawn instead.
        let b = BubbleBody.ArticleCardBody(
            cid: "", aid: "cover-preview", card: c,
            coverUrl: "", coverEnc: nil, coverBlurhash: nil,
            coverWidth: Double(image.size.width), coverHeight: Double(image.size.height),
            accentSeed: info.channelName, edited: false)
        let m = ArticleCardLayout.measure(b, width: width, top: 0)
        body = b
        plan = m.plan
        picture = image

        let pad = ArticleCardLayout.sidePad
        time.attributedText = NSAttributedString(
            string: DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short),
            attributes: [.font: BubbleMetrics.metaFont, .foregroundColor: m.plan.footer])
        let ts = time.sizeThatFits(CGSize(width: width, height: 100))
        time.frame = CGRect(x: m.plan.rtl ? pad : width - pad - ts.width, y: m.bottom + 8,
                            width: ts.width, height: ts.height)
        naturalSize = CGSize(width: width, height: ceil(time.frame.maxY + 8))
        card.frame = CGRect(origin: .zero, size: naturalSize)
        card.configure(b, plan: m.plan, cid: "")
        card.showCoverImage(image)
    }

    func setFocus(_ f: CGPoint) {
        guard var b = body, let p = plan, let picture else { return }
        b.card.coverFocusX = Double(f.x)
        b.card.coverFocusY = Double(f.y)
        body = b
        card.configure(b, plan: p, cid: "")
        card.showCoverImage(picture)
    }
}

/// The top of the article as the reader draws it (`ArticleHeroModel`, `ArticleHeroCell`): the cover
/// at the reader's own height with its fade, the channel name, the title and a written summary.
final class ArticleCoverReaderPreview: UIView {
    private let coverBox = UIView()
    private let coverView = UIImageView()
    private let fade = CAGradientLayer()
    private let eyebrow = UILabel()
    private let titleLabel = UILabel()
    private let subtitle = UILabel()
    private var model: ArticleHeroModel?
    private(set) var naturalSize: CGSize = .zero
    private(set) var heroSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.cornerRadius = 28
        layer.cornerCurve = .continuous
        coverBox.clipsToBounds = true
        addSubview(coverBox)
        coverView.contentMode = .scaleToFill
        coverBox.addSubview(coverView)
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        coverBox.layer.addSublayer(fade)
        eyebrow.numberOfLines = 1
        titleLabel.numberOfLines = 4
        subtitle.numberOfLines = 2
        for l in [eyebrow, titleLabel, subtitle] {
            l.isAccessibilityElement = false
            addSubview(l)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(info: ArticleCoverPreviewInfo, image: UIImage, width: CGFloat, screen: CGFloat, focus: CGPoint) {
        let words = info.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let hero = ArticleColor.hex(info.tint) ?? info.pageColor
        let m = ArticleHeroModel(eyebrow: info.channelName, title: words.isEmpty ? "Title" : words,
                                 subtitle: info.subtitle, rtl: info.rtl, coverRef: "cover-preview",
                                 coverBlurhash: nil, coverSize: image.size, focus: focus, heroColor: hero)
        model = m
        let scale = info.heroScale
        let met = m.metrics(width: width, screen: screen, safeTop: 0, scale: scale)
        naturalSize = CGSize(width: width, height: met.height)
        heroSize = CGSize(width: width, height: met.cover)
        backgroundColor = hero

        let align: NSTextAlignment = m.rtl ? .right : .left
        eyebrow.attributedText = ArticleHeroModel.eyebrowText(m.eyebrow)
        eyebrow.textColor = m.eyebrowColor
        eyebrow.textAlignment = align
        titleLabel.attributedText = ArticleHeroModel.titleText(m.title, scale: scale)
        titleLabel.textColor = m.titleColor
        titleLabel.textAlignment = align
        titleLabel.lineBreakMode = .byTruncatingTail
        if let s = m.subtitle, !s.isEmpty {
            subtitle.attributedText = ArticleHeroModel.subtitleText(s, scale: scale)
            subtitle.textColor = m.titleColor.withAlphaComponent(0.8)
            subtitle.textAlignment = align
            subtitle.lineBreakMode = .byTruncatingTail
            subtitle.isHidden = false
        } else {
            subtitle.isHidden = true
        }

        // The same stack as the reader's hero cell, from the bottom up.
        let side = ArticleHeroModel.side
        let textW = max(1, width - 2 * side)
        var y = met.height - ArticleHeroModel.bottomPad
        if !subtitle.isHidden {
            y -= met.subtitle
            subtitle.frame = CGRect(x: side, y: y, width: textW, height: met.subtitle)
            y -= 8
        }
        y -= met.title
        titleLabel.frame = CGRect(x: side, y: y, width: textW, height: met.title)
        y -= 6 + met.eyebrow
        eyebrow.frame = CGRect(x: side, y: y, width: textW, height: met.eyebrow)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverBox.frame = CGRect(x: 0, y: 0, width: width, height: met.cover)
        coverView.frame = coverBox.bounds
        coverView.image = image
        let fh = (met.cover * 0.45).rounded()
        fade.frame = CGRect(x: 0, y: met.cover - fh, width: width, height: fh + 1)
        fade.colors = [hero.withAlphaComponent(0).cgColor, hero.cgColor]
        fade.locations = [0, 1]
        CATransaction.commit()
        setFocus(focus)
    }

    func setFocus(_ f: CGPoint) {
        guard var m = model else { return }
        m.focus = f
        model = m
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverView.layer.contentsRect = ArticleHeroModel.focalRect(image: coverView.image?.size ?? m.coverSize,
                                                                  view: coverView.bounds.size, focus: f)
        CATransaction.commit()
    }
}
