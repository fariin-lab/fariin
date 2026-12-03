import UIKit
import SwiftUI
import Observation

// THE ARTICLE EDITOR SCREEN (SPEC.md 4.3, with the owner's minimal chrome of 11.3).
//
// One outer scroll view holds a stack of rows: the cover (when there is one), the title, the meta line,
// then the body as SEGMENTS: a text view for every run of text blocks between two objects (pictures,
// dividers), each object in its own view (engine (a) of 4.3.1, runs capped near 6,000 characters).
// `ArticleEditorDoc` is the only source of truth; this controller turns typing into model updates,
// structural operations into model operations, and model changes back into views. Rows are reused by
// key (a text run by its first block id, an object by its id), so Enter re-renders one text view, not
// the page.
//
// The draft session (ArticleDraftStore.swift) gets the document after every change; it saves to the
// phone and the server on its own debounce, uploads pictures and reports conflicts.

/// What the editor needs from the place that opened it.
struct ArticleEditorContext {
    var cid: String
    var channelName: String
    /// The channel's tint (quote marks, bullets, links, the Publish button). nil = Fariin blue.
    var accent: UIColor?
    /// Publish / Update went through: (aid, rev, the document as published). The thread shows its
    /// pending card from this (4.3.10); the editor is already closing.
    var onPublished: ((String, Int, ArticleDoc) -> Void)?
    /// "See their version" after ART_STALE_LIVE: open the reader on the live article.
    var onOpenLive: ((String) -> Void)?
    /// The channel's shown follower count (`Conversation.subscriberCount`) for the line under
    /// Publish. nil = unknown, no line.
    var followers: Int? = nil
}

/// Hooks other lanes fill in (the reader lane: the real reader for Preview).
@MainActor enum ArticleEditorHooks {
    /// The reader on a local document with a "Preview" banner (4.3.10). nil = the editor's own
    /// simple preview.
    static var makePreview: ((_ doc: ArticleDoc, _ context: ArticleEditorContext, _ localImage: @escaping (String) -> URL?) -> UIViewController)?
}

@MainActor final class ArticleEditorController: UIViewController, ArticleTextSegmentHost, UITextViewDelegate,
    UIScrollViewDelegate, UIAdaptivePresentationControllerDelegate {

    let session: ArticleDraftSession
    let context: ArticleEditorContext
    let doc: ArticleEditorDoc
    private(set) var theme: ArticleTheme
    var styler: ArticleStyler { ArticleStyler(theme: theme, mode: .editor) }

    // Views
    let scroll = UIScrollView()
    let stack = UIStackView()
    let titleView = ArticleTitleView()
    let metaLabel = UILabel()
    let topBar = ArticleEditorTopBar()
    let island = ArticleWritingIsland()
    let tray = ArticleStyleTray()
    let limitChip = ArticleGlassChip()
    let tipChip = ArticleGlassChip()
    let linkPill = ArticleLinkPill()
    let readOnlyBar = UIView()
    let readOnlyLabel = UILabel()
    var readOnlyAction: UIButton!
    var marginPlus: UIButton!
    var titleRow: ArticleSegmentRow!
    var metaRow: ArticleSegmentRow!
    var coverRow: ArticleSegmentRow?
    var trayHeight: NSLayoutConstraint!

    // State
    /// Rows of the body by key ("t:<first block id>" for a text run, "o:<block id>" for an object).
    var rows: [String: ArticleSegmentRow] = [:]
    /// The text segments in page order (refreshed on every render).
    var textSegments: [ArticleTextSegment] = []
    weak var focusedSegment: ArticleTextSegment?
    var selectedObjectId: String?
    /// Where the caret was when Backspace selected the object above; moving away drops the selection.
    var objectSelectCaret: ArticleCaret?
    /// B / I / U / S / code chosen with a bare caret: applied to what is typed next.
    var caretMarks: ArticleMarks?
    var caretMarksAt: ArticleCaret?
    /// Counted scalars (title, summary, every text value) after the last change.
    var charCount = 0
    var trayOpen = false
    var keyboardShown = false
    /// The scroll's height at the last layout: when the keyboard (or its suggestion bar, or the
    /// emoji keyboard) moves the bottom edge, the caret is brought back above the writing row.
    private var lastScrollHeight: CGFloat = 0
    /// The text a pending keystroke typed (for undo grouping and shortcuts).
    var lastTyped: String?
    var reloadAfterChange = false
    var shortcutCheckPending = false
    var inlineCheckPending: String?
    var forceNextUpdate = false
    var drag: ArticleObjectDrag?
    let dropMarker = UIView()
    var pickerBridge: ArticlePickerBridge?
    /// ART_STALE_LIVE was shown: the next Update asks "Replace their changes?" first.
    var staleLiveSeen = false
    weak var publishHost: UIViewController?
    var publishModel: ArticlePublishModel?
    /// The Publish/Update call on its way. A tap after the 30 s deadline waits for THIS call
    /// instead of sending a second one; cleared when it answers.
    var publishTask: Task<Int, Error>?
    /// Bumped per tap: only the newest waiter acts on the answer or the deadline.
    var publishAttempt = 0
    var coverNudgeShown = false
    var closing = false
    private var sessionPushTask: Task<Void, Never>?
    private var countersTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    var tipTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    static let segmentCap = 6_000

    init(session: ArticleDraftSession, context: ArticleEditorContext) {
        self.session = session
        self.context = context
        self.doc = ArticleEditorDoc(doc: session.doc)
        self.theme = ArticleReaderPrefs.editorTheme(accent: context.accent, traits: UITraitCollection.current)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    var editorUndoManager: UndoManager { doc.undo }
    override var undoManager: UndoManager? { doc.undo }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        theme = ArticleReaderPrefs.editorTheme(accent: context.accent, traits: traitCollection)
        buildViews()
        wireModel()
        wireSession()
        applyTheme()
        renderAll(caret: nil)
        refreshChrome()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) {
            (self: ArticleEditorController, _: UITraitCollection) in
            self.themeChanged()
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // Leaving the app: phone file now and a server save inside a background task (4.3.7).
            MainActor.assumeIsolated {
                guard let self, !self.session.readOnly else { return }
                if let s = self.focusedSegment, s.markedTextRange != nil { s.unmarkText() }
                // The title too, as closeEditor does: an open composition there keeps
                // `isComposing` true and flushToSession would skip the save (bughunt-1203 M4).
                if self.titleView.markedTextRange != nil { self.titleView.unmarkText() }
                self.flushToSession(now: true)
                self.session.flushNow()
            }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keyboardChanged(shown: true) }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keyboardChanged(shown: false) }
        })
        observers.append(center.addObserver(forName: .networkCameBack, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshChrome() }
        })
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentationController?.delegate = self
        guard !session.readOnly, focusedSegment == nil, !titleView.isFirstResponder else { return }
        // A new article starts on the title; a draft goes back to where the writer left it.
        if let id = session.local.caretBlockId, doc.block(id) != nil {
            setCaret(ArticleCaret(blockId: id, offset: session.local.caretOffset ?? 0))
        } else if doc.state.title.isEmpty {
            titleView.becomeFirstResponder()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateColumn()
        // The caret check that runs when a field takes focus happens before the keyboard is up, so
        // the caret line ended under the writing row once the scroll got shorter. Run it again
        // whenever the scroll's height changes (async: it lays the scroll out itself).
        let h = scroll.bounds.height
        if abs(h - lastScrollHeight) > 0.5 {
            lastScrollHeight = h
            if let seg = focusedSegment, seg.isFirstResponder {
                scheduleCaretVisible(seg)
            } else if titleView.isFirstResponder {
                scheduleCaretVisible(titleView)
            }
        }
    }

    /// Dismissed by something else (a deep link, the app closing a sheet stack): still saved.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed || presentingViewController?.isBeingDismissed == true, !closing else { return }
        closing = true
        if !session.readOnly {
            session.setDoc(doc.makeDoc())
        }
        session.close()
        ArticleSessionKeeper.keep(session)
    }

    // MARK: - Building the page

    private func buildViews() {
        view.backgroundColor = theme.palette.page

        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = self
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        titleView.delegate = self
        titleView.undoHost = self
        titleRow = ArticleSegmentRow(kind: .title, key: "title", content: titleView)
        metaLabel.font = .systemFont(ofSize: 13)
        metaLabel.numberOfLines = 1
        metaRow = ArticleSegmentRow(kind: .title, key: "meta", content: metaLabel)
        stack.addArrangedSubview(titleRow)
        stack.addArrangedSubview(metaRow)

        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.onClose = { [weak self] in self?.closeEditor() }
        topBar.onUndo = { [weak self] in self?.performUndo() }
        topBar.onRedo = { [weak self] in self?.performRedo() }
        topBar.onStatusTap = { [weak self] in self?.statusTapped() }
        topBar.closeMenuProvider = { [weak self] in self?.closeMenuItems() ?? [] }
        view.addSubview(topBar)

        readOnlyBar.translatesAutoresizingMaskIntoConstraints = false
        readOnlyBar.isHidden = true
        readOnlyLabel.font = .systemFont(ofSize: 14)
        readOnlyLabel.numberOfLines = 2
        readOnlyLabel.translatesAutoresizingMaskIntoConstraints = false
        readOnlyAction = ArticleEditorUI.textButton("Copy all text", size: 14, weight: .semibold) { [weak self] in
            self?.readOnlyActionTapped()
        }
        readOnlyAction.translatesAutoresizingMaskIntoConstraints = false
        readOnlyBar.addSubview(readOnlyLabel)
        readOnlyBar.addSubview(readOnlyAction)
        view.addSubview(readOnlyBar)

        island.translatesAutoresizingMaskIntoConstraints = false
        island.onAa = { [weak self] in self?.toggleTray() }
        island.onList = { [weak self] in self?.cycleList() }
        island.onQuote = { [weak self] in self?.toggleQuote() }
        island.onLink = { [weak self] in self?.linkAction() }
        island.onEmoji = { [weak self] in self?.toggleEmoji() }
        island.onPublish = { [weak self] in self?.publishTapped() }
        island.plusMenuProvider = { [weak self] in self?.plusMenuItems() ?? [] }
        view.addSubview(island)

        tray.translatesAutoresizingMaskIntoConstraints = false
        tray.isHidden = true
        tray.alpha = 0
        tray.onStyle = { [weak self] s in self?.applyStyle(s) }
        tray.onMark = { [weak self] m in self?.markTapped(m) }
        tray.onIndent = { [weak self] d in self?.indent(by: d) }
        tray.onClear = { [weak self] in self?.clearFormatting() }
        view.addSubview(tray)

        limitChip.isHidden = true
        tipChip.isHidden = true
        tipChip.alpha = 0
        view.addSubview(limitChip)
        view.addSubview(tipChip)

        linkPill.isHidden = true
        linkPill.onEdit = { [weak self] in self?.linkAction() }
        linkPill.onOpen = { [weak self] in self?.openLinkAtCaret() }
        scroll.addSubview(linkPill)

        var plusCfg = UIButton.Configuration.plain()
        plusCfg.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .light))
        plusCfg.contentInsets = .zero
        marginPlus = UIButton(configuration: plusCfg)
        marginPlus.showsMenuAsPrimaryAction = true
        marginPlus.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.plusMenuItems() ?? [])
        }])
        marginPlus.accessibilityLabel = "Insert"
        marginPlus.isHidden = true
        scroll.addSubview(marginPlus)

        let guide = view.keyboardLayoutGuide
        trayHeight = tray.heightAnchor.constraint(equalToConstant: ArticleStyleTray.height)
        let topBarUnderGrabber = topBar.topAnchor.constraint(equalTo: view.topAnchor, constant: 18)
        topBarUnderGrabber.priority = .defaultHigh
        NSLayoutConstraint.activate([
            // 8 pt under the sheet's grabber (it ends 10 pt from the sheet's top edge), never under a
            // safe area when the sheet runs full height.
            topBarUnderGrabber,
            topBar.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),

            readOnlyBar.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            readOnlyBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            readOnlyBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            readOnlyLabel.leadingAnchor.constraint(equalTo: readOnlyBar.leadingAnchor),
            readOnlyLabel.topAnchor.constraint(equalTo: readOnlyBar.topAnchor),
            readOnlyLabel.bottomAnchor.constraint(equalTo: readOnlyBar.bottomAnchor),
            readOnlyAction.leadingAnchor.constraint(greaterThanOrEqualTo: readOnlyLabel.trailingAnchor, constant: 8),
            readOnlyAction.trailingAnchor.constraint(equalTo: readOnlyBar.trailingAnchor),
            readOnlyAction.centerYAnchor.constraint(equalTo: readOnlyBar.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: guide.topAnchor),

            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),

            island.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            island.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            island.heightAnchor.constraint(equalToConstant: ArticleWritingIsland.height),
            island.bottomAnchor.constraint(equalTo: guide.topAnchor, constant: -8),

            tray.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            tray.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            tray.bottomAnchor.constraint(equalTo: island.topAnchor, constant: -8),
            trayHeight,
        ])
        updateScrollInsets()
    }

    private func updateColumn() {
        let width = view.bounds.width
        let column = ArticleTheme.columnWidth(for: width, safeInsets: view.safeAreaInsets)
        let margin = ((width - column) / 2).rounded()
        let insets = NSDirectionalEdgeInsets(top: 0, leading: margin, bottom: 0, trailing: margin)
        for row in stack.arrangedSubviews.compactMap({ $0 as? ArticleSegmentRow }) {
            if row.directionalLayoutMargins != insets { row.directionalLayoutMargins = insets }
            if let obj = row.content as? ArticleObjectView { obj.columnInset = margin }
        }
        positionChips()
    }

    func updateScrollInsets() {
        var bottom = ArticleWritingIsland.height + 8 + 24
        if trayOpen { bottom += ArticleStyleTray.height + 8 }
        guard scroll.contentInset.bottom != bottom else { return }
        scroll.contentInset.bottom = bottom
        scroll.verticalScrollIndicatorInsets.bottom = bottom
        // The Aa tray opening takes more of the bottom: keep the caret line above it.
        if let seg = focusedSegment, seg.isFirstResponder { scheduleCaretVisible(seg) }
    }

    // MARK: - Theme

    private func themeChanged() {
        theme = ArticleReaderPrefs.editorTheme(accent: context.accent, traits: traitCollection)
        applyTheme()
        for seg in textSegments {
            seg.apply(theme: theme)
            seg.render(seg.blocks, styler: styler, allBlocks: doc.state.blocks, keepSelection: true)
        }
        for row in rows.values { (row.content as? ArticleObjectView)?.theme = theme }
    }

    private func applyTheme() {
        view.backgroundColor = theme.palette.page
        overrideUserInterfaceStyle = .unspecified
        titleView.apply(theme: theme)
        titleView.setTitle(doc.state.title, theme: theme)
        topBar.apply(theme: theme)
        island.apply(theme: theme)
        tray.apply(theme: theme)
        marginPlus.tintColor = theme.palette.secondary.withAlphaComponent(0.6)
        readOnlyLabel.textColor = theme.palette.secondary
        readOnlyAction.configuration?.baseForegroundColor = theme.accent
        limitChip.label.textColor = theme.palette.text
        tipChip.label.textColor = theme.palette.text
        updateMeta()
    }

    private func updateMeta() {
        let name = context.channelName.isEmpty ? "Channel" : context.channelName
        if session.mode == .edit {
            let text = NSMutableAttributedString(string: name + " \u{00B7} ",
                                                 attributes: [.foregroundColor: theme.palette.secondary])
            text.append(NSAttributedString(string: "Editing the published article", attributes: [.foregroundColor: theme.accent]))
            metaLabel.attributedText = text
        } else {
            metaLabel.attributedText = NSAttributedString(string: name + " \u{00B7} Draft",
                                                          attributes: [.foregroundColor: theme.palette.secondary])
        }
    }

    // MARK: - Model wiring

    private func wireModel() {
        doc.caretProvider = { [weak self] in self?.currentCaret() }
        doc.onChange = { [weak self] change in self?.modelChanged(change) }
        doc.onRestore = { [weak self] caret in
            guard let self else { return }
            // A reload never lands inside an open composition (4.3.1).
            if let s = self.focusedSegment, s.markedTextRange != nil { s.unmarkText() }
            self.titleView.setTitle(self.doc.state.title, theme: self.theme)
            self.renderAll(caret: caret)
            self.afterEdit(structural: true)
        }
        charCount = ArticleValidator.countedScalars(doc.makeDoc())
    }

    private func modelChanged(_ change: ArticleEditorDoc.Change) {
        switch change {
        case .typing, .title:
            afterEdit(structural: false)
        case .structure(let caret):
            renderAll(caret: caret)
            afterEdit(structural: true)
        }
    }

    /// After every change: counters (150 ms), the session (debounced while typing), chrome.
    func afterEdit(structural: Bool) {
        flushToSession(now: structural)
        countersTask?.cancel()
        countersTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            self.charCount = ArticleValidator.countedScalars(self.doc.makeDoc())
            self.refreshChrome()
        }
        refreshUndoButtons()
        if structural { refreshChrome() }
    }

    /// Hands the document on screen to the session. Never while a composition is open (4.3.1).
    func flushToSession(now: Bool) {
        guard !session.readOnly else { return }
        if isComposing { return }
        sessionPushTask?.cancel()
        let push = { [weak self] in
            guard let self else { return }
            let caret = self.currentCaret()
            self.session.setDoc(self.doc.makeDoc(), caretBlockId: caret?.blockId == ArticleCaret.titleId ? nil : caret?.blockId,
                                caretOffset: caret?.offset)
        }
        if now {
            push()
            if UIApplication.shared.applicationState != .active { session.flushNow() }
        } else {
            sessionPushTask = Task { @MainActor in
                // Short: the session writes the phone file 1.5 s after this (4.3.7).
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                push()
            }
        }
    }

    var isComposing: Bool {
        if let s = focusedSegment, s.markedTextRange != nil { return true }
        return titleView.markedTextRange != nil
    }

    // MARK: - Session wiring

    private func wireSession() {
        session.onEvent = { [weak self] event in self?.sessionEvent(event) }
        observeSession()
        if let c = session.conflict { DispatchQueue.main.async { [weak self] in self?.showConflict(c) } }
    }

    private func observeSession() {
        withObservationTracking {
            _ = session.status
            _ = session.readOnly
            _ = session.readOnlyNote
            _ = session.conflict
            _ = session.local
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshChrome()
                self.refreshUploads()
                self.observeSession()
            }
        }
    }

    private func sessionEvent(_ event: ArticleDraftSession.Event) {
        switch event {
        case .pictureUploaded(let key, let ref):
            let old = ArticleImage.localPrefix + key
            doc.silentlyReplaceImageKey(old, with: ref)
            // The model changed without a re-render: hand the new key to the views, or the upload
            // ring stays (refreshUploads reads the key from the view). update() keeps the bitmap.
            if let c = doc.state.cover, let v = coverRow?.content as? ArticleCoverSegment, v.cover.k == old { v.update(c) }
            for (rowKey, row) in rows where rowKey.hasPrefix("o:") {
                guard let v = row.content as? ArticleImageSegment, v.image.k == old,
                      let img = doc.block(String(rowKey.dropFirst(2)))?.image else { continue }
                v.update(img)
            }
            refreshUploads()
        case .pictureFailed:
            refreshUploads()
            refreshChrome()
        case .conflict(let c):
            showConflict(c)
        case .reloaded:
            doc.reload(session.doc, caret: currentCaret())
        case .takenOver(let name):
            applyReadOnly()
            GlassConfirmDoor.show(title: "Editing taken over", message: ArticleReason.takenOver.text(name: name),
                                  confirm: "Copy all text", cancel: "Close", confirmColor: .accentColor) { [weak self] in
                self?.copyAllText()
            }
        case .notAdmin:
            applyReadOnly()
            GlassConfirmDoor.show(title: "Not an admin",
                                  message: "You're no longer an admin of \(context.channelName). Your text is kept on this phone.",
                                  confirm: "Copy all text", cancel: "Close", confirmColor: .accentColor) { [weak self] in
                self?.copyAllText()
            }
        case .restored:
            ToastNotice.show("This draft was restored from your phone.")
        case .gone:
            applyReadOnly()
            if session.mode == .edit { offerPublishAsNew() }
        }
    }

    // MARK: - Rendering

    enum SegmentPlan {
        case text(key: String, blocks: [ArticleBlock])
        case object(key: String, block: ArticleBlock)

        var key: String {
            switch self {
            case .text(let k, _), .object(let k, _): return k
            }
        }
        var firstBlock: ArticleBlock? {
            switch self {
            case .text(_, let b): return b.first
            case .object(_, let b): return b
            }
        }
        var lastBlock: ArticleBlock? {
            switch self {
            case .text(_, let b): return b.last
            case .object(_, let b): return b
            }
        }
    }

    static func plan(_ blocks: [ArticleBlock]) -> [SegmentPlan] {
        var out: [SegmentPlan] = []
        var run: [ArticleBlock] = []
        var runScalars = 0
        func flush() {
            guard let first = run.first else { return }
            out.append(.text(key: "t:" + first.id, blocks: run))
            run = []
            runScalars = 0
        }
        for b in blocks {
            if b.isText {
                let n = b.text.unicodeScalars.count
                if !run.isEmpty, runScalars + n > segmentCap { flush() }
                run.append(b)
                runScalars += n
            } else {
                flush()
                out.append(.object(key: "o:" + b.id, block: b))
            }
        }
        flush()
        return out
    }

    /// Rebuilds the body from the model, reusing every row whose content did not change, then puts
    /// the caret at `caret` (nil = leave focus and selection as they are).
    func renderAll(caret: ArticleCaret?) {
        let blocks = doc.state.blocks
        let plans = Self.plan(blocks)
        let labels = ArticleNumbering.labels(blocks)
        var bodyRows: [ArticleSegmentRow] = []
        var used = Set<String>()
        for p in plans {
            used.insert(p.key)
            switch p {
            case .text(let key, let run):
                let row = rows[key] ?? makeTextRow(key: key)
                rows[key] = row
                if let seg = row.content as? ArticleTextSegment {
                    let mine = labels.filter { k, _ in run.contains { $0.id == k } }
                    if seg.blocks != run || seg.labels != mine {
                        seg.render(run, styler: styler, allBlocks: blocks, keepSelection: seg === focusedSegment)
                    }
                }
                bodyRows.append(row)
            case .object(let key, let block):
                let row = rows[key] ?? makeObjectRow(key: key, block: block)
                rows[key] = row
                updateObject(row, block: block)
                bodyRows.append(row)
            }
        }
        for (key, row) in rows where !used.contains(key) {
            if let seg = row.content as? ArticleTextSegment, seg === focusedSegment { focusedSegment = nil }
            row.removeFromSuperview()
            rows[key] = nil
        }
        // Cover row first, then title and meta, then the body.
        var desired: [ArticleSegmentRow] = []
        if let cover = doc.state.cover {
            let row = coverRow ?? makeCoverRow(cover)
            coverRow = row
            (row.content as? ArticleCoverSegment)?.update(cover)
            desired.append(row)
        } else if let row = coverRow {
            row.removeFromSuperview()
            coverRow = nil
        }
        desired.append(titleRow)
        desired.append(metaRow)
        desired.append(contentsOf: bodyRows)
        for (i, row) in desired.enumerated() {
            if i >= stack.arrangedSubviews.count || stack.arrangedSubviews[i] !== row {
                stack.insertArrangedSubview(row, at: i)
            }
        }
        while stack.arrangedSubviews.count > desired.count, let extra = stack.arrangedSubviews.last {
            stack.removeArrangedSubview(extra)
            extra.removeFromSuperview()
        }
        applySpacing(plans: plans, bodyRows: bodyRows)
        textSegments = bodyRows.compactMap { $0.content as? ArticleTextSegment }
        updatePlaceholder()
        updateColumn()
        if let sel = selectedObjectId, doc.block(sel) == nil { selectedObjectId = nil }
        refreshObjectSelection()
        refreshUploads()
        // A re-render may keep the selection without a selection event: type in the new style.
        if let f = focusedSegment, f.isFirstResponder { refreshTypingAttributes(f) }
        if let caret { setCaret(caret) }
        if session.readOnly { applyReadOnly() }
    }

    private func applySpacing(plans: [SegmentPlan], bodyRows: [ArticleSegmentRow]) {
        if let cover = coverRow { stack.setCustomSpacing(20, after: cover) }
        stack.setCustomSpacing(8, after: titleRow)
        stack.setCustomSpacing(28, after: metaRow)
        for i in 0..<max(0, bodyRows.count - 1) {
            guard let a = plans[i].lastBlock, let b = plans[i + 1].firstBlock else { continue }
            var gap = theme.gap(from: a, to: b)
            if case .code = b.kind { gap += ArticleMetrics.codeInset }
            if case .code = a.kind { gap += ArticleMetrics.codeInset }
            stack.setCustomSpacing(gap, after: bodyRows[i])
        }
    }

    private func makeTextRow(key: String) -> ArticleSegmentRow {
        let seg = ArticleTextSegment(theme: theme)
        seg.delegate = self
        seg.host = self
        seg.isEditable = !session.readOnly
        return ArticleSegmentRow(kind: .text, key: key, content: seg)
    }

    private func makeObjectRow(key: String, block: ArticleBlock) -> ArticleSegmentRow {
        let view: ArticleObjectView
        switch block.kind {
        case .image(let img):
            let v = ArticleImageSegment(block: block, image: img, theme: theme)
            let id = block.id
            v.loader = { [weak self] image, px in await self?.loadImage(image.k, maxPixel: px) }
            v.onCaptionChanged = { [weak self] text in self?.setCaption(id, text) }
            v.onDescribe = { [weak self] in self?.describePicture(id) }
            v.onToggleWide = { [weak self] in self?.toggleWide(id) }
            v.onReplace = { [weak self] in self?.pickPictures(replacing: id) }
            v.onRetry = { [weak self] in self?.retryPicture(blockId: id) }
            view = v
        case .divider:
            view = ArticleDividerSegment(blockId: block.id, theme: theme)
        default:
            view = ArticleUnknownSegment(blockId: block.id, theme: theme)
        }
        let id = block.id
        view.onTap = { [weak self] in self?.objectTapped(id) }
        view.onMoveUp = { [weak self] in self?.moveObject(id, by: -1) }
        view.onMoveDown = { [weak self] in self?.moveObject(id, by: 1) }
        view.onRemove = { [weak self] in self?.removeObject(id) }
        let row = ArticleSegmentRow(kind: .object, key: key, content: view)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(objectLongPress(_:)))
        press.minimumPressDuration = 0.35
        row.addGestureRecognizer(press)
        return row
    }

    private func updateObject(_ row: ArticleSegmentRow, block: ArticleBlock) {
        if let v = row.content as? ArticleImageSegment, let img = block.image, v.image != img { v.update(img) }
    }

    private func makeCoverRow(_ cover: ArticleCover) -> ArticleSegmentRow {
        let v = ArticleCoverSegment(cover: cover)
        v.loader = { [weak self] c, px in await self?.loadImage(c.k, maxPixel: px) }
        v.onReplace = { [weak self] in self?.pickCover() }
        v.onAdjustFocus = { [weak self] in self?.adjustCoverFocus() }
        v.onCaption = { [weak self] in self?.editCoverCaption() }
        v.onRemove = { [weak self] in self?.removeCover() }
        v.onRetry = { [weak self] in
            guard let self, let key = self.doc.state.cover?.localKey else { return }
            self.session.retryPicture(key: key)
        }
        return ArticleSegmentRow(kind: .cover, key: "cover", content: v)
    }

    /// A picture's bitmap: the kept file while it is on the phone, else the uploaded copy.
    func loadImage(_ k: String, maxPixel: Int) async -> UIImage? {
        if k.hasPrefix(ArticleImage.localPrefix) {
            let key = String(k.dropFirst(ArticleImage.localPrefix.count))
            guard let url = session.localFile(forKey: key) else { return nil }
            return await ArticleMedia.shared.image(localFile: url, maxPixel: maxPixel)
        }
        return await ArticleMedia.shared.image(ref: k, maxPixel: maxPixel)
    }

    /// Upload rings and Retry pills from the session's picture list.
    func refreshUploads() {
        let failed = Set(session.picturesFailed)
        for row in rows.values {
            guard let v = row.content as? ArticleImageSegment else { continue }
            v.badge.progressId = v.image.localKey.map { "article-\($0)" }
            v.setUpload(state(forKey: v.image.localKey, failed: failed))
        }
        if let v = coverRow?.content as? ArticleCoverSegment {
            v.badge.progressId = v.cover.localKey.map { "article-\($0)" }
            v.setUpload(state(forKey: v.cover.localKey, failed: failed))
        }
    }

    private func state(forKey key: String?, failed: Set<String>) -> ArticleUploadBadge.State {
        guard let key else { return .done }
        return failed.contains(key) ? .failed : .uploading
    }

    private func updatePlaceholder() {
        let empty = doc.state.blocks.count == 1 && (doc.state.blocks.first?.text.isEmpty ?? true)
        for (i, seg) in textSegments.enumerated() {
            seg.setPlaceholder(i == 0 && empty ? "Start writing" : nil)
        }
    }

    // MARK: - Caret

    func currentCaret() -> ArticleCaret? {
        if titleView.isFirstResponder {
            let r = titleView.selectedRange
            return ArticleCaret(blockId: ArticleCaret.titleId, offset: r.location, length: r.length)
        }
        guard let seg = focusedSegment, seg.isFirstResponder, let pos = seg.blockPosition(at: seg.selectedRange.location) else {
            return nil
        }
        let block = seg.blocks[pos.index]
        let blockLen = (block.text as NSString).length
        let len = min(seg.selectedRange.length, max(0, blockLen - pos.offset))
        return ArticleCaret(blockId: block.id, offset: pos.offset, length: len)
    }

    func segment(containing blockId: String) -> ArticleTextSegment? {
        textSegments.first { seg in seg.blocks.contains { $0.id == blockId } }
    }

    /// Focus and caret by block (title, a text block, or an object to select).
    func setCaret(_ caret: ArticleCaret) {
        if caret.blockId == ArticleCaret.titleId {
            titleView.becomeFirstResponder()
            let n = ((titleView.text ?? "") as NSString).length
            titleView.selectedRange = NSRange(location: min(caret.offset, n), length: 0)
            return
        }
        if let seg = segment(containing: caret.blockId), let loc = seg.location(blockId: caret.blockId, offset: caret.offset) {
            if !seg.isFirstResponder { seg.becomeFirstResponder() }
            focusedSegment = seg
            let n = seg.textStorage.length
            let len = min(caret.length, max(0, n - loc))
            seg.selectedRange = NSRange(location: loc, length: len)
            refreshTypingAttributes(seg)
            scheduleCaretVisible(seg)
            return
        }
        if doc.block(caret.blockId)?.isObject == true { selectObject(caret.blockId) }
    }

    func scheduleCaretVisible(_ tv: UITextView) {
        DispatchQueue.main.async { [weak self, weak tv] in
            guard let self, let tv else { return }
            self.ensureCaretVisible(tv)
        }
    }

    /// Scrolls the least so the caret sits 24 pt above the row (never while the finger drags).
    func ensureCaretVisible(_ tv: UITextView) {
        guard !scroll.isDragging, !scroll.isTracking, tv.isFirstResponder, let range = tv.selectedTextRange else { return }
        scroll.layoutIfNeeded()
        let local = tv.caretRect(for: range.end)
        guard !local.isNull, !local.isInfinite else { return }
        let caret = tv.convert(local, to: scroll)
        let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
        let bottom = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom
        var y = scroll.contentOffset.y
        if caret.maxY + 24 > bottom {
            y += caret.maxY + 24 - bottom
        } else if caret.minY - 12 < top {
            y -= top - (caret.minY - 12)
        } else {
            positionFloaters()
            return
        }
        let maxY = max(-scroll.adjustedContentInset.top,
                       scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        y = min(max(y, -scroll.adjustedContentInset.top), maxY)
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.scroll.contentOffset.y = y
        }
        positionFloaters()
    }

    // MARK: - Floating helpers (margin +, link pill, chips)

    /// The faint + beside an empty paragraph holding the caret, and the link pill under a link.
    func positionFloaters() {
        marginPlus.isHidden = true
        linkPill.isHidden = true
        guard !session.readOnly, let seg = focusedSegment, seg.isFirstResponder, seg.markedTextRange == nil,
              let range = seg.selectedTextRange, let pos = seg.blockPosition(at: seg.selectedRange.location) else { return }
        let block = seg.blocks[pos.index]
        let caret = seg.convert(seg.caretRect(for: range.end), to: scroll)
        if case .paragraph = block.kind, block.text.isEmpty, seg.selectedRange.length == 0 {
            marginPlus.frame = CGRect(x: 4, y: caret.midY - 15, width: 30, height: 30)
            marginPlus.isHidden = false
        }
        if let link = linkAtCaret(seg) {
            let size = linkPill.sizeThatFits(CGSize(width: scroll.bounds.width - 32, height: 36))
            var x = caret.midX - size.width / 2
            x = min(max(16, x), scroll.bounds.width - 16 - size.width)
            linkPill.set(host: ArticleLinks.host(of: link.url) ?? link.url, accent: theme.accent)
            linkPill.frame = CGRect(x: x, y: caret.maxY + 6, width: size.width, height: 36)
            linkPill.isHidden = false
        }
    }

    func positionChips() {
        let islandFrame = island.frame
        guard islandFrame.width > 0 else { return }
        var bottom = islandFrame.minY - 8
        if trayOpen { bottom = tray.frame.minY - 8 }
        if !limitChip.isHidden {
            let s = limitChip.sizeThatFits(CGSize(width: 220, height: 40))
            limitChip.frame = CGRect(x: (view.bounds.width - s.width) / 2, y: bottom - s.height, width: s.width, height: s.height)
        }
        if !tipChip.isHidden {
            let s = tipChip.sizeThatFits(CGSize(width: 260, height: 60))
            let x = min(islandFrame.maxX - s.width, view.bounds.width - 12 - s.width)
            tipChip.frame = CGRect(x: x, y: islandFrame.minY - 8 - s.height, width: s.width, height: s.height)
        }
    }

    // MARK: - Chrome state

    func refreshChrome() {
        guard isViewLoaded else { return }
        // Status line (11.3: only when not "Saved").
        var statusText: String?
        var isError = false
        if session.conflict != nil {
            statusText = "Changed on another device. Tap to choose"
            isError = true
        } else if !session.picturesFailed.isEmpty {
            // A failed picture never lands on its own: say so and let a tap retry it (statusTapped).
            statusText = "A picture didn't upload. Tap to retry"
            isError = true
        } else {
            switch session.status {
            case .idle, .saved:
                statusText = nil
            case .saving(let since):
                if Date().timeIntervalSince(since) > 0.6 {
                    statusText = "Saving..."
                } else {
                    statusTask?.cancel()
                    statusTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 650_000_000)
                        guard !Task.isCancelled else { return }
                        self?.refreshChrome()
                    }
                }
            case .savedOnPhone:
                statusText = "Saved on this phone"
            case .waitingForPictures(let n):
                statusText = n == 1 ? "Waiting for 1 picture" : "Waiting for \(n) pictures"
            case .cantSave:
                statusText = "Can't save. Tap to retry"
                isError = true
            }
        }
        topBar.setStatus(statusText, isError: isError, secondary: theme.palette.secondary)

        // Limit chip from 45,000.
        let cap = ArticleLimits.charsMax
        if charCount >= ArticleLimits.charsWarnAt {
            let left = cap - charCount
            limitChip.label.text = left >= 0 ? "\(left.formatted()) left" : "Too long by \((-left).formatted())"
            limitChip.label.textColor = left < 0 ? .systemRed : theme.palette.text
            limitChip.isHidden = false
        } else {
            limitChip.isHidden = true
        }

        var s = island.state
        s.publishActive = publishBlocker(waitForUploads: true) == nil
        s.isUpdate = session.mode == .edit
        s.keyboardShown = keyboardShown
        s.emojiOn = focusedSegment?.wantsEmoji ?? false
        s.aaOpen = trayOpen
        let current = currentBlock()
        s.listOn = current?.isList ?? false
        if case .quote? = current?.kind { s.quoteOn = true } else { s.quoteOn = false }
        if let seg = focusedSegment, seg.isFirstResponder { s.linkOn = linkAtCaret(seg) != nil } else { s.linkOn = false }
        island.apply(s)
        island.isHidden = session.readOnly
        refreshTray()
        refreshUndoButtons()
        view.setNeedsLayout()
        positionChips()
    }

    func refreshUndoButtons() {
        topBar.setUndo(canUndo: doc.undo.canUndo && !session.readOnly, canRedo: doc.undo.canRedo && !session.readOnly)
    }

    /// Why Publish is not possible yet, in the words of the tip (4.3.3), or nil. `waitForUploads`:
    /// pictures still going up (and the first server save of a new draft) do not block, because the
    /// publish sheet waits for them ("Uploading 1 of 2") instead of greying the button.
    func publishBlocker(waitForUploads: Bool = false) -> String? {
        if session.readOnly { return session.readOnlyNote ?? "This draft can't be changed." }
        let title = doc.state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return "Add a title first" }
        if !doc.state.blocks.contains(where: { $0.isText && ArticleUnicode.hasLetterOrDigit($0.text) }) {
            return "Write something first"
        }
        if charCount > ArticleLimits.charsMax { return "Too long by \((charCount - ArticleLimits.charsMax).formatted())" }
        if !session.picturesFailed.isEmpty { return ArticleReason.imgMissing.text() }
        let waiting = session.picturesWaiting
        if waiting > 0, !waitForUploads {
            return waiting == 1 ? "1 picture is still uploading" : "\(waiting) pictures are still uploading"
        }
        if !NetworkState.shared.isOnline { return "You're offline" }
        if session.aid == nil, !waitForUploads { return "Still saving. Try again in a moment." }
        return nil
    }

    func currentBlock() -> ArticleBlock? {
        guard let seg = focusedSegment, seg.isFirstResponder, let pos = seg.blockPosition(at: seg.selectedRange.location) else {
            return nil
        }
        return seg.blocks[pos.index]
    }

    private func keyboardChanged(shown: Bool) {
        keyboardShown = shown
        refreshChrome()
    }

    func showTip(_ text: String) {
        tipChip.label.text = text
        tipChip.isHidden = false
        positionChips()
        UIView.animate(withDuration: 0.2) { self.tipChip.alpha = 1 }
        UIAccessibility.post(notification: .announcement, argument: text)
        tipTask?.cancel()
        tipTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self, !Task.isCancelled else { return }
            UIView.animate(withDuration: 0.2) { self.tipChip.alpha = 0 } completion: { _ in self.tipChip.isHidden = true }
        }
    }

    // MARK: - Read only

    func applyReadOnly() {
        guard session.readOnly else { return }
        titleView.isEditable = false
        for seg in textSegments { seg.isEditable = false }
        island.isHidden = true
        tray.isHidden = true
        trayOpen = false
        view.endEditing(true)
        readOnlyBar.isHidden = false
        readOnlyLabel.text = session.readOnlyNote ?? "This draft can't be changed."
        let title = session.isOthersDraft ? "Duplicate to edit" : "Copy all text"
        var t = AttributedString(title)
        t.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        readOnlyAction.configuration?.attributedTitle = t
        scroll.contentInset.top = 44
    }

    private func readOnlyActionTapped() {
        if session.isOthersDraft {
            duplicateOthersDraft()
        } else {
            copyAllText()
        }
    }

    func copyAllText() {
        UIPasteboard.general.string = ArticleCodec.plainText(doc.makeDoc())
        ToastNotice.show("Copied")
    }

    // MARK: - Undo

    // The manager groups by event: a `record` in the same event as the tap (committing marked text,
    // a typing flush) leaves a group open, and undo()/redo() with an open group throws (crash in build
    // 1301). So when a group is open, run the step on the next main turn, after the event closed it.
    func performUndo() {
        if let seg = focusedSegment, seg.markedTextRange != nil { seg.unmarkText() }
        runUndoStep(tries: 2) { um in
            guard um.canUndo else { return }
            um.undo()
        }
    }

    func performRedo() {
        runUndoStep(tries: 2) { um in
            guard um.canRedo else { return }
            um.redo()
        }
    }

    private func runUndoStep(tries: Int, _ step: @escaping (UndoManager) -> Void) {
        let um = doc.undo
        guard um.groupingLevel == 0, !um.isUndoing, !um.isRedoing else {
            guard tries > 0 else { return }
            DispatchQueue.main.async { [weak self] in self?.runUndoStep(tries: tries - 1, step) }
            return
        }
        step(um)
        refreshUndoButtons()
    }

    // MARK: - Closing

    /// X, swipe down, Done: everything is saved (phone now, server in the background). Never asks.
    func closeEditor() {
        guard !closing else { return }
        closing = true
        if let seg = focusedSegment, seg.markedTextRange != nil { seg.unmarkText() }
        if titleView.markedTextRange != nil { titleView.unmarkText() }
        if !session.readOnly {
            let caret = currentCaret()
            session.setDoc(doc.makeDoc(), caretBlockId: caret?.blockId == ArticleCaret.titleId ? nil : caret?.blockId,
                           caretOffset: caret?.offset)
        }
        session.close()
        ArticleSessionKeeper.keep(session)
        view.endEditing(true)
        dismiss(animated: true)
    }

    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { false }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        Haptics.impact(.light)
        closeEditor()
    }

    // MARK: - Scroll

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        linkPill.isHidden = true
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { positionFloaters() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { positionFloaters() }
    }
}

/// Keeps a closed editor's session alive while its last save or uploads finish (they run in the
/// session's own tasks). Dropped once idle, or after 10 minutes. Reopening that draft takes the kept
/// session back (`take`) so two sessions never write the same file; deleting it from the Drafts list
/// stops it first (`forDraft`).
@MainActor enum ArticleSessionKeeper {
    private static var kept: [ObjectIdentifier: (session: ArticleDraftSession, token: Int)] = [:]
    private static var nextToken = 0

    static func keep(_ s: ArticleDraftSession) {
        let id = ObjectIdentifier(s)
        guard kept[id] == nil else { return }
        nextToken += 1
        let token = nextToken
        kept[id] = (s, token)
        Task { @MainActor in
            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard kept[id]?.token == token else { return }
                var busy = s.picturesWaiting > 0 && !s.readOnly
                if case .saving = s.status { busy = true }
                if s.local.dirty, !s.readOnly, NetworkState.shared.isOnline, s.conflict == nil { busy = true }
                if !busy { break }
            }
            if kept[id]?.token == token { kept[id] = nil }
        }
    }

    /// Kept sessions of one draft (by its phone id, or by its server id and mode).
    static func forDraft(localId: String?, aid: String?, mode: ArticleDraftMode? = nil) -> [ArticleDraftSession] {
        kept.values.map { $0.session }.filter { s in
            if let localId, s.local.localId == localId { return true }
            guard let aid, s.aid == aid else { return false }
            return mode == nil || s.mode == mode
        }
    }

    /// Reopening a draft whose closed editor is still kept: hands that session back (it holds the
    /// newest text and its running uploads) instead of a second session on the same file.
    static func take(localId: String?, aid: String?, mode: ArticleDraftMode? = nil) -> ArticleDraftSession? {
        guard let s = forDraft(localId: localId, aid: aid, mode: mode)
            .first(where: { !$0.readOnly && !$0.deleted && !$0.isOthersDraft }) else { return nil }
        kept[ObjectIdentifier(s)] = nil
        return s
    }

    static func forget(_ s: ArticleDraftSession) { kept[ObjectIdentifier(s)] = nil }
}
