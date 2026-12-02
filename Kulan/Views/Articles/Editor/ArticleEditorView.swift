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
/// and a glass "Preview" banner with "Back to editing".
final class ArticlePreviewController: UIViewController {
    private let doc: ArticleDoc
    private let theme: ArticleTheme
    private let loader: (String, Int) async -> UIImage?
    private let textView = UITextView(frame: .zero, textContainer: nil)
    private let layoutDelegate: ArticleTextLayoutDelegate
    private var images: [String: UIImage] = [:]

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
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)

        let banner = ArticleEditorUI.pill([
            ArticleEditorUI.textButton("Preview", size: 15, weight: .semibold, color: .secondaryLabel) {},
            ArticleEditorUI.textButton("Back to editing", size: 15, weight: .semibold, color: theme.accent) { [weak self] in
                self?.dismiss(animated: true)
            },
        ])
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            banner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            banner.heightAnchor.constraint(equalToConstant: 40),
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

// MARK: - Cover focus

/// The cover's focus point (4.3.3): drag a 44 pt ring; the article header frame and the channel card
/// frame update together under it.
final class ArticleCoverFocusController: UIViewController {
    private let image: UIImage
    private var focus: CGPoint
    private let accent: UIColor
    private let onDone: (CGPoint) -> Void
    private let imageView = UIImageView()
    private let ring = UIView()
    private let heroClip = UIView()
    private let heroImage = UIImageView()
    private let cardClip = UIView()
    private let cardImage = UIImageView()
    private let heroLabel = UILabel()
    private let cardLabel = UILabel()

    init(image: UIImage, focus: CGPoint, accent: UIColor, onDone: @escaping (CGPoint) -> Void) {
        self.image = image
        self.focus = focus
        self.accent = accent
        self.onDone = onDone
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        view.addSubview(imageView)
        ring.layer.borderColor = UIColor.white.cgColor
        ring.layer.borderWidth = 3
        ring.layer.cornerRadius = 22
        ring.layer.shadowColor = UIColor.black.cgColor
        ring.layer.shadowOpacity = 0.35
        ring.layer.shadowRadius = 6
        ring.isAccessibilityElement = true
        ring.accessibilityLabel = "Focus point"
        ring.accessibilityHint = "Drag to what matters most in the picture."
        view.addSubview(ring)
        for (clip, iv) in [(heroClip, heroImage), (cardClip, cardImage)] {
            clip.clipsToBounds = true
            clip.layer.cornerRadius = 12
            clip.layer.cornerCurve = .continuous
            iv.image = image
            clip.addSubview(iv)
            view.addSubview(clip)
        }
        heroLabel.text = "In the article"
        cardLabel.text = "In the channel"
        for l in [heroLabel, cardLabel] {
            l.font = .systemFont(ofSize: 13, weight: .medium)
            l.textColor = .secondaryLabel
            l.textAlignment = .center
            view.addSubview(l)
        }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        view.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        imageView.addGestureRecognizer(tap)

        let buttons = ArticleEditorUI.pill([
            ArticleEditorUI.textButton("Cancel", size: 16) { [weak self] in self?.dismiss(animated: true) },
            ArticleEditorUI.textButton("Done", size: 16, weight: .semibold, color: accent) { [weak self] in
                guard let self else { return }
                self.onDone(self.focus)
                self.dismiss(animated: true)
            },
        ])
        buttons.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(buttons)
        NSLayoutConstraint.activate([
            buttons.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            buttons.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            buttons.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    private var imageRect: CGRect {
        let b = imageView.bounds
        guard image.size.width > 0, image.size.height > 0 else { return b }
        let s = min(b.width / image.size.width, b.height / image.size.height)
        let w = image.size.width * s, h = image.size.height * s
        return imageView.convert(CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h), to: view)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        let top = view.safeAreaInsets.top + 24
        let previewH: CGFloat = 150
        let bottomReserve: CGFloat = previewH + 24 + 18 + 80
        imageView.frame = CGRect(x: 16, y: top, width: w - 32, height: max(160, view.bounds.height - top - bottomReserve - view.safeAreaInsets.bottom))
        let py = imageView.frame.maxY + 20
        let heroW = previewH * 0.74, cardW = previewH * 0.8
        let gap: CGFloat = 28
        let x0 = (w - heroW - cardW - gap) / 2
        heroClip.frame = CGRect(x: x0, y: py, width: heroW, height: previewH)
        cardClip.frame = CGRect(x: x0 + heroW + gap, y: py, width: cardW, height: previewH)
        heroLabel.frame = CGRect(x: heroClip.frame.minX - 20, y: heroClip.frame.maxY + 6, width: heroW + 40, height: 18)
        cardLabel.frame = CGRect(x: cardClip.frame.minX - 20, y: cardClip.frame.maxY + 6, width: cardW + 40, height: 18)
        update()
    }

    private func update() {
        let r = imageRect
        ring.frame = CGRect(x: r.minX + r.width * focus.x - 22, y: r.minY + r.height * focus.y - 22, width: 44, height: 44)
        heroImage.frame = ArticleEditorUI.focusFrame(imageSize: image.size, in: heroClip.bounds.size, focus: focus)
        cardImage.frame = ArticleEditorUI.focusFrame(imageSize: image.size, in: cardClip.bounds.size, focus: focus)
        ring.accessibilityValue = "\(Int(focus.x * 100)) percent across, \(Int(focus.y * 100)) percent down"
    }

    private func move(to p: CGPoint) {
        let r = imageRect
        guard r.width > 0, r.height > 0 else { return }
        focus = CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
        update()
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) { move(to: g.location(in: view)) }
    @objc private func tapped(_ g: UITapGestureRecognizer) { move(to: g.location(in: view)) }
}
