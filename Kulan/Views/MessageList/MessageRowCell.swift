import UIKit

// ===== The cell =====
//
// One `MessageRowView` and nothing else. No hosting controller, no SwiftUI lifecycle, no
// re-measurement during scroll — the cell's whole job is to hand its view a model and a plan and
// put it at `contentView.bounds`.
//
// The taps a row answers are routed HERE rather than by a recogniser per element: a link, the reply
// quote, the reaction badges, the retry line, the selection circle, a group avatar and a sender
// name are all just rectangles in the plan, and hit-testing them in one place means a row with none
// of them installs no gesture machinery at all.

protocol MessageRowCellDelegate: AnyObject {
    func rowCell(_ cell: MessageRowCell, didTapLink url: URL)
    func rowCell(_ cell: MessageRowCell, didTapQuoteJumpTo id: String)
    func rowCell(_ cell: MessageRowCell, didTapStoryQuote id: String)
    func rowCellDidTapMedia(_ cell: MessageRowCell)
    func rowCellDidTapPill(_ cell: MessageRowCell)
    func rowCell(_ cell: MessageRowCell, didTapAlbumTile index: Int)
    func rowCellDidTapFile(_ cell: MessageRowCell)
    func rowCellDidTapStoryReply(_ cell: MessageRowCell)
    func rowCellDidToggleVoice(_ cell: MessageRowCell)
    func rowCellDidTapLinkCard(_ cell: MessageRowCell)
    func rowCellDidTapLinkProfile(_ cell: MessageRowCell)
    func rowCellDidTapCallJoin(_ cell: MessageRowCell)
    func rowCellDidTapLocation(_ cell: MessageRowCell)
    func rowCellDidTapPollResults(_ cell: MessageRowCell)
    /// A channel post's "N Quotes" bar (owner 2026-11-06).
    func rowCellDidTapQuotes(_ cell: MessageRowCell)
    /// The "Forwarded from <group or channel>" line (owner 2026-11-10).
    func rowCellDidTapForwardSource(_ cell: MessageRowCell)
    func rowCellDidTapContactCard(_ cell: MessageRowCell)
    func rowCellDidTapContactMessage(_ cell: MessageRowCell)
    func rowCellDidTapReactions(_ cell: MessageRowCell)   // `cell.tappedReaction` = the pill's emoji
    /// A channel post's share button (owner 2026-10-29): opens Forward.
    func rowCellDidTapShare(_ cell: MessageRowCell)
    func rowCellDidTapRetry(_ cell: MessageRowCell)
    /// The failed badge's own menu (Resend / Delete), asked for when the badge is tapped.
    func rowCellFailMenuItems(_ cell: MessageRowCell) -> [UIMenuElement]
    /// Audit 2026-11-26 (A9): Resend (true) or Delete (false) a failed message straight from the
    /// VoiceOver rotor, which cannot reach the badge under the cell's single element.
    func rowCellDidChooseFailAction(_ cell: MessageRowCell, resend: Bool)
    func rowCellDidTapCancelUpload(_ cell: MessageRowCell)
    func rowCellDidToggleSelection(_ cell: MessageRowCell)
    func rowCell(_ cell: MessageRowCell, didTapSender uid: String)
    func rowCellDidTapCallRow(_ cell: MessageRowCell)
    func rowCellDidTapPinNotice(_ cell: MessageRowCell, jumpTo id: String)
    /// A button under a notice (`NoticeRow.actions`), by its action id.
    func rowCell(_ cell: MessageRowCell, didTapNoticeAction id: String)
    /// A channel article's card (2026-12-01): open the reader. `cell.articleSourceView` is where it
    /// grows from.
    func rowCellDidTapArticle(_ cell: MessageRowCell)
}

final class MessageRowCell: UICollectionViewCell {
    static let reuseId = "MessageRowCell"

    private let rowView = MessageRowView()
    /// The date header and unread divider: under the row, and outside its selection slide.
    private let fixedHost = UIView()
    /// The emoji of the reaction pill last tapped, read by the delegate in `rowCellDidTapReactions`.
    private(set) var tappedReaction: String?
    private var tap: UITapGestureRecognizer!

    weak var delegate: MessageRowCellDelegate?
    private(set) var rowId: String?
    private(set) var model: MessageRowModel?
    /// The chat this row was drawn for (set by `configure`).
    private(set) var cid: String?

    /// The box the list controller lifts for the long-press menu, hit-tests for the double tap, and
    /// translates for the reply swipe. A notice or a call row hands over its own box, not a hidden
    /// bubble still carrying the frame of the last row this cell drew.
    var previewBubble: UIView { rowView.liftTarget }
    var stickerView: RowStickerView? { rowView.stickerView }
    var liftOverlays: [UIView] { rowView.liftsOutline ? [] : rowView.liftOverlays }
    var swipeRiders: [UIView] { rowView.swipeRiders }
    /// The plan height this cell's row view was laid out from (diagnostics, ROWH#).
    var planHeight: CGFloat? { rowView.plan?.height }
    /// See `MessageRowView.planDrift` (diagnostics, ROWGEO#).
    func planDrift() -> String? { rowView.planDrift() }

    /// Is this point (in `view`'s coordinates) on a media bubble's caption? See
    /// `MessageRowView.hitsMediaCaption`.
    func hitsMediaCaption(_ point: CGPoint, in view: UIView) -> Bool {
        rowView.hitsMediaCaption(view.convert(point, to: rowView))
    }

    /// The cover (or colour panel) of the article card this cell draws, for the reader's open and
    /// close (nil for every other row).
    var articleSourceView: UIView? { rowView.articleSourceView }

    /// A call card's Join button — the list keeps its double-tap reaction off it.
    func hitsCallJoin(_ point: CGPoint, in view: UIView) -> Bool {
        rowView.hitsCallJoin(view.convert(point, to: rowView))
    }

    /// Does a single tap at this point (in `view`'s coordinates) DO something — open, jump, vote,
    /// show a list? Then a double tap there is two single taps, never a reaction. The reference
    /// app's bubble asks the same question per point: a link, a mention, the reply header, the
    /// name, the reactions and every button fire at once and take no double tap; only the plain
    /// body of the message waits for a second tap. Mirrors `handleTap` below, zone for zone.
    func hasTapAction(at point: CGPoint, in view: UIView) -> Bool {
        guard let m = model else { return false }
        let p = view.convert(point, to: rowView)
        switch m.content {
        case .call, .notice: return true
        case .bubble(let b):
            if b.showsFailedBadge, rowView.hitsFailBadge(p) { return true }
            if rowView.hitsShare(p) { return true }
            if rowView.hitsQuoteBar(p) { return true }
            if rowView.hitsReactions(p) { return true }
            if b.sender != nil, rowView.hitsSenderName(p) || rowView.hitsAvatar(p) { return true }
            if rowView.hitsPill(p) {
                if case .pill(let pill) = b.body { return pill.opens }
                return true
            }
            if rowView.hitsUploadRing(p) || rowView.uploadRingTileIndex(at: p) != nil { return true }
            if rowView.hitsMedia(p) || rowView.albumTileIndex(at: p) != nil { return true }
            if rowView.hitsStoryReply(p) || rowView.hitsCallJoin(p) { return true }
            if rowView.hitsLinkButton(p) || rowView.hitsLinkCard(p) { return true }
            if rowView.hitsPollResults(p) || rowView.pollOptionIndex(at: p) != nil { return true }
            if rowView.hitsFile(p) || rowView.hitsLocation(p) { return true }
            if rowView.hitsContactButton(p) || rowView.hitsContactCard(p) { return true }
            if rowView.hitsQuote(p), b.quote != nil { return true }
            if rowView.hitsArticle(p) { return true }   // opens on touch-up, never waits (R45)
            // The forwarded-from block and the rest of a bubble forwarded from a group or channel
            // open the source at once (owner 2026-12-01: "opens a bit late", the double-tap wait).
            // A double tap there opens it too instead of reacting, as on Android.
            if rowView.hitsForwardSource(p) || rowView.hitsForwardedBubble(p) { return true }
            guard let url = rowView.link(at: p) else { return false }
            return !TagPosts.isTagURL(url) || TagPosts.tapsOpen
        }
    }

    /// How much this row's bubble just grew (or shrank, negative) from a reaction, read once. The list
    /// uses it to move the rest of the conversation along with the bubble.
    func takeReactionGrowth() -> CGFloat { rowView.takeReactionGrowth() }

    /// The jump-to flash on this row's bubble (see `MessageRowView.performJumpHighlight`).
    func performJumpHighlight() {
        if case .bubble(let b)? = model?.content, b.plain { flashBand(BubblePalette.senderColor(b.sender?.colorSeed ?? "")) }
        else { rowView.performJumpHighlight() }
    }

    // ── The band behind a plain row (2026-12-25) ──
    // It lies under the row's view, not in it, so the row slides over it when Select opens.

    private var selectionBand: CALayer?

    private func makeBand(_ color: UIColor, joinsAbove: Bool, joinsBelow: Bool) -> CALayer? {
        guard let plan = rowView.plan, let top = rowView.bandTop else { return nil }
        let y = joinsAbove ? plan.contentTop : top
        let band = CALayer()
        band.frame = CGRect(x: PlainMetrics.bandInset, y: y,
                            width: max(0, plan.width - PlainMetrics.bandInset * 2),
                            height: max(0, plan.height - y))
        band.backgroundColor = color.resolvedColor(with: traitCollection).cgColor
        band.cornerCurve = .continuous
        band.cornerRadius = min(PlainMetrics.bandRadius, band.bounds.height / 2)
        var corners: CACornerMask = []
        if !joinsAbove { corners.formUnion([.layerMinXMinYCorner, .layerMaxXMinYCorner]) }
        if !joinsBelow { corners.formUnion([.layerMinXMaxYCorner, .layerMaxXMaxYCorner]) }
        band.maskedCorners = corners
        contentView.layer.insertSublayer(band, at: 0)
        return band
    }

    private func fade(_ band: CALayer, to value: Float, over duration: TimeInterval) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = value == 0 ? (band.presentation()?.opacity ?? band.opacity) : 0
        a.toValue = value
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if value == 0 { CATransaction.setCompletionBlock { band.removeFromSuperlayer() } }
        band.opacity = value
        band.add(a, forKey: "band.fade")
        CATransaction.commit()
    }

    /// Selected: a band in the chat's accent, one piece with its selected neighbours.
    private func syncSelectionBand(animated: Bool) {
        guard let m = model, m.plain, m.selecting, m.selected else {
            guard let band = selectionBand else { return }
            selectionBand = nil
            if animated { fade(band, to: 0, over: PlainMetrics.selectionBandFadeOut) } else { band.removeFromSuperlayer() }
            return
        }
        // Laid again on every pass (the row or its neighbours may have changed); only a new one fades in.
        let isNew = selectionBand == nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let running = selectionBand?.animation(forKey: "band.fade")
        selectionBand?.removeFromSuperlayer()
        selectionBand = makeBand(BubblePalette.hex(UInt32(m.selectionTint & 0xFFFFFF)).withAlphaComponent(PlainMetrics.selectionBandAlpha),
                                 joinsAbove: m.bandJoinsAbove, joinsBelow: m.bandJoinsBelow)
        if !isNew, let running { selectionBand?.add(running, forKey: "band.fade") }
        CATransaction.commit()
        if isNew, animated, let band = selectionBand { fade(band, to: 1, over: PlainMetrics.bandFadeIn) }
    }

    /// Jumped to (a reply, a search hit, a pin): a band in the writer's own colour, in, held, out.
    private func flashBand(_ color: UIColor) {
        guard let band = makeBand(color.withAlphaComponent(PlainMetrics.jumpBandAlpha),
                                  joinsAbove: false, joinsBelow: false) else { return }
        band.name = "band.jump"
        fade(band, to: 1, over: PlainMetrics.bandFadeIn)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak band] in
            guard let self, let band, band.superlayer != nil else { return }
            self.fade(band, to: 0, over: PlainMetrics.jumpBandFadeOut)
        }
    }

    private func dropBands() {
        selectionBand?.removeFromSuperlayer()
        selectionBand = nil
        contentView.layer.sublayers?.filter { $0.name == "band.jump" }.forEach { $0.removeFromSuperlayer() }
    }

    /// 2026-10-17 chat stickers: the list's willDisplay / didEndDisplaying, so an animated sticker
    /// plays only while its row is on screen.
    func setOnScreen(_ on: Bool) { rowView.setMediaOnScreen(on) }

    /// The group sender's photo follows the whole run of their messages; the list places it
    /// (`MessageListController.pinRunAvatars`). Called after a configure put it back at its plan.
    /// Only marks it (audit L10): the list places every run photo once, at the end of its layout.
    func pinAvatar() {
        guard let cv = superview as? UICollectionView else { return }
        (cv.delegate as? MessageListController)?.requestRunAvatarPin(from: self)
    }

    /// Run avatars and Plain selection checks can both follow the visible top.
    var needsScrollPlacement: Bool {
        rowView.runSlot != nil || (model?.plain == true && model?.selecting == true)
    }

    func pinPlainCheck(visibleTop: CGFloat, in list: UIView) {
        guard model?.plain == true, model?.selecting == true else { return }
        rowView.pinPlainCheck(visibleTop: rowView.convert(CGPoint(x: 0, y: visibleTop), from: list).y)
    }

    /// The photo heads the run and parks at the top (`MessageRowView.runsFromTop`).
    var runsFromTop: Bool { rowView.runsFromTop }

    /// This row's run span in `cv`'s coordinates (see `MessageRowView.runSlot`).
    func runSlot(in cv: UIView) -> (uid: String, first: Bool, last: Bool, top: CGFloat, bottom: CGFloat)? {
        guard let s = rowView.runSlot else { return nil }
        let top = rowView.convert(CGPoint(x: 0, y: s.top), to: cv).y
        let bottom = rowView.convert(CGPoint(x: 0, y: s.bottom), to: cv).y
        return (s.uid, s.first, s.last, top, bottom)
    }

    /// The run's photo with its top at `y` in `cv`'s coordinates; nil = this row does not carry it.
    func placeRunAvatar(_ y: CGFloat?, in cv: UIView) {
        rowView.placeRunAvatar(minY: y.map { rowView.convert(CGPoint(x: 0, y: $0), from: cv).y })
    }

    /// A loaded sticker's bytes (Save to Favorites of one somebody else made).
    var stickerBytes: Data? { rowView.stickerBytes }

    /// Which way a reaction resize grows this row, set by the owning list before it configures.
    var reactionGrowsFromBottom: Bool {
        get { rowView.growsFromBottom }
        set { rowView.growsFromBottom = newValue }
    }

    /// The red (!) badge of a failed send, in the cell's content-view coordinates (the row view sits
    /// at its origin), for the Resend / Delete menu to point at.
    var failBadgeRect: CGRect? {
        guard let p = rowView.plan, case .bubble(let b) = p.body else { return nil }
        return b.failBadge
    }

    /// The rect the long-press menu should lift, in window coordinates. Wider than the bubble when
    /// reactions hang off its corner: lifting the bubble alone slices the badge in half.
    /// The finished bubble for the send transition: a picture of it, its frame in `view`, and its
    /// colour read from a point inside its left edge (before the text starts). The colour is nil
    /// when the fill does not render into a picture (a glass material), so only the picture flies.
    func bubbleForFlight(in view: UIView) -> (picture: UIView, frame: CGRect, color: UIColor?)? {
        let box = rowView.liftTarget
        guard box.bounds.width > 1, box.bounds.height > 1 else { return nil }
        // ⛔ THE PICTURE STYLE'S ART FLIES WITH THE BUBBLE (owner 2026-11-07, his 60 fps recording:
        // while sending, the goal above a "football" bubble was cut at the outline, then popped in
        // whole as the flight ended). A view's snapshot is cut at its own bounds, and the art above,
        // beside and below the outline lies outside the bubble box. So the snapshot is taken from the
        // ROW, over the box plus the picture's frame, and rides in a box-sized holder at the same
        // offset: the flight's geometry (which places a bubble-sized picture) is unchanged.
        let picture: UIView
        if let p = rowView.plan, case .bubble(let b) = p.body, let pic = b.picture {
            let inRow = box.convert(box.bounds.union(pic.frame), to: rowView).intersection(rowView.bounds)
            guard !inRow.isNull, inRow.width > 1, inRow.height > 1,
                  let snap = rowView.resizableSnapshotView(from: inRow, afterScreenUpdates: true,
                                                           withCapInsets: .zero) else { return nil }
            let boxInRow = box.convert(box.bounds, to: rowView)
            let holder = UIView(frame: CGRect(origin: .zero, size: box.bounds.size))
            holder.clipsToBounds = false
            snap.frame = inRow.offsetBy(dx: -boxInRow.minX, dy: -boxInRow.minY)
            holder.addSubview(snap)
            picture = holder
        } else {
            guard let snap = box.snapshotView(afterScreenUpdates: true) else { return nil }
            picture = snap
        }
        var px = [UInt8](repeating: 0, count: 4)
        var color: UIColor?
        if let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.translateBy(x: -min(6, box.bounds.width / 2), y: -box.bounds.height / 2)
            box.layer.render(in: ctx)
            if px[3] > 200 {
                let a = CGFloat(px[3]) / 255
                color = UIColor(red: CGFloat(px[0]) / 255 / a, green: CGFloat(px[1]) / 255 / a,
                                blue: CGFloat(px[2]) / 255 / a, alpha: 1)
            }
        }
        return (picture, box.convert(box.bounds, to: view), color)
    }

    /// What a long press lifts of a plain message, in the row's coordinates (2026-12-25).
    var plainLiftRect: CGRect? { rowView.plainLiftRect }
    /// The whole row's view: a plain message is copied from here, because its name line is outside
    /// the bubble box and a copy of the box stops at the box's edge.
    var liftHost: MessageRowView { rowView }

    func inlineDateMidY(in list: UIView) -> CGFloat? {
        guard let rect = rowView.plan?.dateHeader?.capsule else { return nil }
        return rowView.convert(rect, to: list).midY
    }

    var liftFrameInWindow: CGRect {
        if let r = rowView.plainLiftRect { return rowView.convert(r, to: nil) }
        var rect = rowView.liftTarget.frame
        if let p = rowView.plan, case .bubble(let b) = p.body, !b.reactions.isEmpty {
            rect = b.reactions.reduce(rect) { $0.union($1) }
        }
        // A picture style's art reaches past the bubble's outline (owner 2026-11-07); the lift
        // takes all of it, not a picture cut at the outline. Its frame is in bubble coordinates.
        if let p = rowView.plan, case .bubble(let b) = p.body, let pic = b.picture {
            let box = rowView.liftTarget.frame
            rect = rect.union(pic.frame.offsetBy(dx: box.minX, dy: box.minY))
        }
        return rowView.convert(rect, to: nil)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        fixedHost.isUserInteractionEnabled = false
        contentView.addSubview(fixedHost)
        contentView.addSubview(rowView)
        rowView.fixedHost = fixedHost
        tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false   // the list's tap-to-dismiss-keyboard still gets its turn
        contentView.addGestureRecognizer(tap)
        rowView.failMenuItems = { [weak self] in
            guard let self else { return [] }
            return self.delegate?.rowCellFailMenuItems(self) ?? []
        }
        rowView.onVoicePlayToggle = { [weak self] in
            guard let self else { return }
            self.delegate?.rowCellDidToggleVoice(self)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Configure

    /// Draw nothing. For a cell served on a forced route that has no model to configure it with: a
    /// recycled cell would otherwise show the last message it drew until the route repair reloads
    /// it one runloop later.
    func blank() {
        rowId = nil
        model = nil
        rowView.isHidden = true
        fixedHost.isHidden = true
        accessibilityLabel = nil
        accessibilityValue = nil
    }

    /// REACT# (owner 2026-11-12: "sometimes the reaction badge comes fast, sometimes late"). From
    /// the tap to the first redraw of that row with a different number of chips, plus each time the
    /// list held that row back and why. Test builds only (DiagLog); 15 s window per tap.
    @MainActor enum ReactDiag {
        private static var taps: [String: (at: CFTimeInterval, chips: Int?)] = [:]
        private static func ms(_ t: CFTimeInterval) -> Int { Int((CACurrentMediaTime() - t) * 1000) }
        static func tap(_ id: String, _ what: String) {
            taps[id] = (CACurrentMediaTime(), nil)
            DiagLog.add("REACT# tap \(id.prefix(8)) \(what)")
        }
        /// Every redraw of the row in the window whose chip count differs from the last one logged
        /// (the first one always), so the line where the new chip appears carries its delay.
        static func drawn(_ id: String, chips: Int) {
            guard let t = taps[id] else { return }
            if ms(t.at) > 15_000 { taps[id] = nil; return }
            guard t.chips != chips else { return }
            DiagLog.add("REACT# drawn \(id.prefix(8)) +\(ms(t.at))ms chips=\(chips)")
            taps[id] = (t.at, chips)
        }
        static func note(_ id: String, _ what: String) {
            guard let t = taps[id], ms(t.at) < 15_000 else { return }
            DiagLog.add("REACT# \(what) \(id.prefix(8)) +\(ms(t.at))ms")
        }
        static func watching(_ ids: [String]) -> [String] { ids.filter { taps[$0] != nil } }
    }

    func configure(_ m: MessageRowModel, plan: RowPlan, cid: String) {
        if case .bubble(let b) = plan.body { ReactDiag.drawn(m.id, chips: b.reactions.count) }
        // A channel post's view count, and nothing else, changed on the row this cell already shows.
        let viewsOnly = rowId == m.id && (model.map { Self.onlyViewsChanged($0, m) } ?? false)
        // A group message's reply count, and nothing else, changed (owner 2026-12-01): the fade
        // used when the arrow appears (0.15 s) or goes (0.2 s); a new number just lays out again.
        let repliesFade: Double? = rowId == m.id ? model.flatMap { Self.repliesFade($0, m) } : nil
        let sameRow = rowId == m.id
        if !sameRow { dropBands() }
        rowId = m.id
        model = m
        self.cid = cid
        rowView.isHidden = false   // undo `blank()`
        rowView.frame = CGRect(origin: .zero, size: CGSize(width: plan.width, height: plan.height))

        // ⛔ THE ANIMATION IS DECIDED BY THE MODEL, NOT BY WHAT THIS CELL DREW LAST.
        //
        // Theirs asks one question of the render state — `isShowingSelectionUI` against
        // `wasShowingSelectionUI` — and gets three answers: animate in, animate out, or neither.
        // Because both halves ride on the model, a cell that was dequeued fresh mid-transition
        // animates correctly too, and a cell that missed the transition entirely cannot be left in
        // the wrong state: the pass after the slide carries neither flag, and the row is rebuilt
        // without a selection lane at all.
        //
        applyAccessibility(m)
        let entering = m.selecting && !m.wasSelecting
        let leaving = !m.selecting && m.wasSelecting
        fixedHost.frame = rowView.frame
        fixedHost.isHidden = false
        defer { pinAvatar(); syncSelectionBand(animated: sameRow) }
        // ⛔ THE ROW IS NEVER REBUILT FOR THE SLIDE. `apply` seats it at its end with no motion, and
        // the slide is a layer animation on top, read from what was on screen a moment ago. So the
        // same move works on a recycled cell (it starts from nothing), and an X during the way in
        // turns round in place.
        let shownShift = rowView.shownSelectionShift
        if let repliesFade {
            UIView.transition(with: rowView, duration: repliesFade, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.rowView.apply(m, plan: plan, cid: cid)
            }
        } else if viewsOnly {
            // ⛔ THE VIEW COUNT TICKS LIKE THE TICK DOES (owner 2026-11-21, animation pass: the eye's
            // digits and the footer's width snapped). A new count changes the footer's width, so it
            // cannot take the repaint path (`sameGeometry`), but it is the same quiet news as a read
            // receipt: the footer cross-dissolves to the new number.
            UIView.transition(with: rowView, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.rowView.apply(m, plan: plan, cid: cid)
            }
        } else {
            rowView.apply(m, plan: plan, cid: cid)
        }
        guard entering || leaving else { return }
        rowView.animateSelectionShift(from: shownShift, to: plan.selectionShift)
        rowView.animateSelectionSlide(entering: entering)
        WallpaperBlurSliceView.reposition(in: self)
        BubbleFillView.repositionGradients(in: self)
    }

    /// A geometry-neutral repaint — the tick upgraded, the time changed, the row was selected. Held
    /// to changes that cannot move anything, because a height-changing update has to go through the
    /// measured reload path or the bubble would repaint at a stale frame.
    func repaintMetaIfChanged(_ m: MessageRowModel, plan: RowPlan, cid: String) {
        guard let old = model, m != old else { return }
        guard sameGeometry(old, m) else { return }
        model = m
        applyAccessibility(m)   // the spoken label follows the tick, the reactions and the selection
        // The tick's 0.25s cross-dissolve. A read receipt arriving is the commonest live change in a
        // chat, and snapping ✓ to ✓✓ reads as a glitch rather than as news — the SwiftUI meta faded
        // it and so did the UIKit cell this replaces.
        if tickChanged(old, m) {
            UIView.transition(with: rowView, duration: 0.25, options: [.transitionCrossDissolve]) {
                self.rowView.apply(m, plan: plan, cid: cid)
            }
        } else {
            rowView.apply(m, plan: plan, cid: cid)
        }
        pinAvatar()   // apply put the photo back at its planned place
        syncSelectionBand(animated: true)
        rowView.animateDecorations(fromSelected: old.selected, fromHighlighted: old.highlighted)
    }

    // MARK: - Accessibility

    /// ⛔ THE ROW SPEAKS — owner's decision, 2026-08-28. Before this there was not one
    /// `accessibilityLabel` or `isAccessibilityElement` anywhere in this directory: the tick is an
    /// image attachment with no alternative text, and the quote box, reaction chips, checkbox and
    /// fail badge are plain views. A VoiceOver user heard the message text and the time, and nothing
    /// else — no sent/delivered/read, no "you replied to", no reactions, no selection state.
    ///
    /// ⚠️ ONE ELEMENT PER ROW, not one per part. A bubble is read as a sentence, in the order a
    /// person would say it: who, what it answers, what it says, when, and what happened to it.
    /// Exposing the quote, the body, the footer and each chip as separate elements would make
    /// swiping through a conversation four times longer with no more information in it. Theirs
    /// takes the same view — their footer carries one label built from the receipt status.
    ///
    /// ⚠️ AND IT IS BUILT FROM THE MODEL, so it cannot drift from what is drawn: everything spoken
    /// here is a value the row was rendered from.
    private func applyAccessibility(_ m: MessageRowModel) {
        isAccessibilityElement = true
        accessibilityLabel = Self.spokenLabel(m)
        // The whole row is the target in selection mode, and toggling it is the action.
        accessibilityTraits = m.selecting ? [.button] : []
        accessibilityValue = m.selecting ? (m.selected ? "Selected" : "Not selected") : nil
        // An article card says what a double tap does (SPEC 4.4.1).
        if case .bubble(let b) = m.content, case .article = b.body, !m.selecting {
            accessibilityHint = "Double tap to read."
        } else {
            accessibilityHint = nil
        }
        // A channel post's share button is drawn, not a control, so VoiceOver could not reach it
        // (owner 2026-10-29 audit U7). The same rule as the button: sent, not selecting.
        var actions: [UIAccessibilityCustomAction] = []
        if case .bubble(let b) = m.content, b.wide, b.shareable, !b.showsFailedBadge,
           b.canSwipeToReply, !m.selecting, !m.wasSelecting {
            actions.append(UIAccessibilityCustomAction(name: "Share") { [weak self] _ in
                guard let self else { return false }
                self.delegate?.rowCellDidTapShare(self)
                return true
            })
        }
        // Audit 2026-11-26 (A9): the red (!) badge is a subview of this one element, so VoiceOver
        // never reached its Resend / Delete. Both are offered as actions; they are cheap, so they
        // are built whether or not VoiceOver runs.
        if case .bubble(let b) = m.content, b.showsFailedBadge, !m.selecting {
            actions.append(UIAccessibilityCustomAction(name: "Resend") { [weak self] _ in
                guard let self else { return false }
                self.delegate?.rowCellDidChooseFailAction(self, resend: true)
                return true
            })
            actions.append(UIAccessibilityCustomAction(name: "Delete") { [weak self] _ in
                guard let self else { return false }
                self.delegate?.rowCellDidChooseFailAction(self, resend: false)
                return true
            })
        }
        // Built only while VoiceOver runs: the link scan is not free on every scroll.
        if !m.selecting, UIAccessibility.isVoiceOverRunning { actions += partActions(m) }
        accessibilityCustomActions = actions.isEmpty ? nil : actions
    }

    /// The actions `applyAccessibility` sets, plus a video's "Download" / "Cancel download",
    /// built when VoiceOver asks so it names the download's state at that moment (the middle of
    /// a video opens the player; the corner pill is the download's, and VoiceOver has no point).
    private var baseCustomActions: [UIAccessibilityCustomAction]?
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard model?.selecting == false, let name = rowView.videoDownloadActionName else {
                return baseCustomActions
            }
            let toggle = UIAccessibilityCustomAction(name: name) { [weak self] _ in
                self?.rowView.toggleVideoDownload() ?? false
            }
            return (baseCustomActions ?? []) + [toggle]
        }
        set { baseCustomActions = newValue }
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Bug hunt K-11: the parts a finger reaches by position, as actions. Each poll option, each
    /// link in the words, and the quoted message.
    private func partActions(_ m: MessageRowModel) -> [UIAccessibilityCustomAction] {
        guard case .bubble(let b) = m.content else { return [] }
        var out: [UIAccessibilityCustomAction] = []
        func add(_ name: String, _ run: @escaping (MessageRowCell) -> Void) {
            out.append(UIAccessibilityCustomAction(name: name) { [weak self] _ in
                guard let self else { return false }
                run(self)
                return true
            })
        }
        switch b.body {
        case .poll(let p):
            if !p.closed {
                for (i, option) in p.options.enumerated() {
                    add("Vote: \(option)") { $0.rowView.castPollVote(option: i) }
                }
            }
            add("Poll results") { $0.delegate?.rowCellDidTapPollResults($0) }
        case .text(let t):
            var seen = Set<String>()
            var urls: [URL] = t.links.compactMap { l in TextLink.cleanURL(l.url).flatMap { URL(string: $0) } }
            if let detector = Self.linkDetector {
                let ns = t.text as NSString
                for r in detector.matches(in: t.text, range: NSRange(location: 0, length: ns.length)) {
                    if let u = r.url { urls.append(u) }
                }
            }
            for u in urls.prefix(10) where seen.insert(u.absoluteString).inserted {
                add("Open link: \(u.absoluteString)") { $0.delegate?.rowCell($0, didTapLink: u) }
            }
        default:
            break
        }
        if let bar = b.quoteBar {
            let title = bar.replies == nil ? "Quotes" : (bar.count > 0 ? "Replies and quotes" : "Replies")
            add(title) { $0.delegate?.rowCellDidTapQuotes($0) }
        }
        if b.forwarded, b.forwardFrom != nil {
            add("Open original post") { $0.delegate?.rowCellDidTapForwardSource($0) }
        }
        for chip in b.reactions where !chip.isAdd {
            let emoji = chip.emoji
            add("Reaction \(emoji), \(chip.count)") { cell in
                cell.tappedReaction = emoji
                cell.delegate?.rowCellDidTapReactions(cell)
            }
        }
        if let q = b.quote {
            add("Go to quoted message") { cell in
                if q.isStatus { cell.delegate?.rowCell(cell, didTapStoryQuote: q.targetId) }
                else { cell.delegate?.rowCell(cell, didTapQuoteJumpTo: q.targetId) }
            }
        }
        return out
    }

    /// Bug hunt K-11: a VoiceOver double-tap used to land on the middle of the row, so a voice note
    /// did not play and a poll voted for its middle option. It now runs the bubble's main action,
    /// and never a vote.
    override func accessibilityActivate() -> Bool {
        guard let m = model else { return false }
        if m.selecting {
            if case .notice = m.content { return true }
            rowView.setSelectedImmediately(!m.selected)
            model?.selected.toggle()
            syncSelectionBand(animated: true)
            delegate?.rowCellDidToggleSelection(self)
            return true
        }
        switch m.content {
        case .call:
            delegate?.rowCellDidTapCallRow(self)
        case .notice(let n):
            if let target = n.tapTargetId, n.style == .pill { delegate?.rowCellDidTapPinNotice(self, jumpTo: target) }
        case .bubble(let b):
            // Audit 2026-11-26 (A9): the label promises options on double tap for a failed
            // message, so it opens the same Resend / Delete sheet as the badge (which falls back
            // to a plain retry when the sheet cannot be built).
            if b.showsFailedBadge {
                delegate?.rowCellDidTapRetry(self)
                return true
            }
            switch b.body {
            case .voice: delegate?.rowCellDidToggleVoice(self)
            case .media:
                if rowView.handleMediaDownloadTap() { break }
                rowView.refreshFlightRects()
                delegate?.rowCellDidTapMedia(self)
            case .album:
                if rowView.handleAlbumDownloadTap(tile: 0) { break }
                rowView.refreshFlightRects()
                delegate?.rowCell(self, didTapAlbumTile: 0)
            case .file: if !rowView.fileIsMusic { delegate?.rowCellDidTapFile(self) }
            case .location: delegate?.rowCellDidTapLocation(self)
            case .contact: delegate?.rowCellDidTapContactCard(self)
            case .article: delegate?.rowCellDidTapArticle(self)
            case .poll: delegate?.rowCellDidTapPollResults(self)
            case .pill(let pill): if pill.opens { delegate?.rowCellDidTapPill(self) }
            case .text(let t):
                if case .call? = t.linkPreview?.shape { delegate?.rowCellDidTapCallJoin(self) }
                else if t.linkPreview != nil { delegate?.rowCellDidTapLinkCard(self) }
            default: break
            }
        }
        return true
    }

    static func spokenLabel(_ m: MessageRowModel) -> String {
        var parts: [String] = []
        if let d = m.dateHeader { parts.append(d.text) }
        if m.showsUnreadDivider { parts.append("Unread messages") }

        switch m.content {
        case .notice(let n):
            parts.append(n.text)
        case .call(let c):
            if let caller = c.callerName, c.headerTime != nil { parts.append(caller) }
            parts.append(c.status)
            if !c.detail.isEmpty { parts.append(c.detail) }
        case .bubble(let b):
            // Who. "You" for my own messages; a group bubble names its sender even when the avatar
            // is the only thing drawn, because a face is not something VoiceOver can read out.
            parts.append(b.isMe ? "You" : (b.sender?.name ?? "Them"))
            if b.forwarded { parts.append(b.forwardedLine) }
            if let q = b.quote {
                parts.append(q.isStatus ? "Replying to a status"
                                        : "Replying to \(q.authorLine), \(q.snippet)")
            }
            parts.append(Self.spokenBody(b.body))
            parts.append(b.meta.timeText)
            if let r = b.meta.replies, r > 0 { parts.append(r == 1 ? "1 reply" : "\(r) replies") }
            if b.meta.edited { parts.append("Edited") }
            // The tick has no alternative text of its own — it is an image attachment inside an
            // attributed string — so this is the only place the send state can be spoken at all.
            if b.isMe, let state = Self.spokenTick(b.meta.tick) { parts.append(state) }
            if b.showsFailedBadge { parts.append("Not delivered. Double tap for options") }
            if let expires = b.meta.expiresAt, expires > ServerClock.now {   // server time (audit A60, 2026-11-26)
                parts.append("Disappearing message")
            }
            for chip in b.reactions where !chip.isAdd {
                let spoken = CustomReaction.spoken(chip.emoji)
                parts.append(chip.count > 1 ? "\(spoken) \(chip.count) reactions" : "\(spoken) reaction")
            }
        }
        return parts.joined(separator: ", ")
    }

    /// What the bubble contains, named rather than described. A photo's caption is the useful part;
    /// "Photo" alone is what there is to say when it has none.
    private static func spokenBody(_ body: BubbleBody) -> String {
        switch body {
        case .text(let t): return t.text
        case .jumbomoji(let g): return g
        case .tombstone(let words): return words
        case .media(let mb):
            // Named by what it is, then whatever words came with it. A caption is the useful part;
            // "Photo" alone is all there is to say when there are none.
            let noun: String
            switch mb.kind {
            case .photo:
                // A Scratch Card (2026-11-29): said as one, and whether it is still covered for me.
                // A Gift is opened by its ribbon, and its pill says "Open": said as a wrapped gift.
                let gift = ScratchCard.cover(mb.scratchCover)?.isGift == true
                noun = mb.scratchCover == nil ? "Photo"
                    : (mb.scratchLocked
                        ? (gift ? "Gift photo, wrapped. Double tap to open" : "Scratch card photo, hidden. Double tap to scratch")
                        : (gift ? "Gift photo" : "Scratch card photo"))
            case .video: noun = "Video" + (mb.durationText.map { ", \($0)" } ?? "")
            case .gif:   noun = "GIF"
            case .sticker:
                // A video sticker says it moves (2026-12-01, SPEC 7.4: "Sticker, <emoji>, moving").
                if mb.stickerMessage != nil {
                    noun = VideoStickerView.voiceLabel(emoji: mb.sticker?.emoji ?? "", moving: true)
                } else {
                    noun = StickerSend.label(emoji: mb.sticker?.emoji)
                }
            }
            if let words = mb.caption?.text, !words.isEmpty { return "\(noun), \(words)" }
            return noun
        case .album(let a): return "\(a.tiles.count) photos"
        case .file(let f):
            if let mu = f.music { return mu.isPlaylist ? "Playlist, \(mu.tracks.count) songs" : "Song, \(f.name)" }
            return "File, \(f.name), \(f.sizeLabel)"
        case .location: return "Location"
        case .contact(let c): return "Contact, \(c.name)"
        case .poll(let p):   // the options too (K-11); each one is a "Vote" action
            return "Poll, \(p.question). Options: \(p.options.joined(separator: ", "))"
        case .voice(let v): return "Voice message, \(v.durationText)"
        case .pill(let p): return p.label
        case .article(let a): return ArticleCardLook.spoken(a.card)
        }
    }

    private static func spokenTick(_ tick: BubbleTicks.Kind) -> String? {
        switch tick {
        case .none: return nil
        case .sending: return "Sending"
        case .failed: return nil          // the failed badge says it, in words, just above
        case .sent: return "Sent"
        case .delivered: return "Delivered"
        case .read: return "Read"
        }
    }

    private func tickChanged(_ a: MessageRowModel, _ b: MessageRowModel) -> Bool {
        guard case .bubble(let x) = a.content, case .bubble(let y) = b.content else { return false }
        return x.meta.tick != y.meta.tick
    }

    /// Do these two models produce the same rects? Only the fields that cannot move anything are
    /// allowed to differ.
    private func sameGeometry(_ a: MessageRowModel, _ b: MessageRowModel) -> Bool {
        // `wasSelecting` is as much a geometry input as `selecting` is: it is half of what decides
        // whether the row has a selection lane at all (see MessageRowLayout).
        guard a.plain == b.plain, a.selecting == b.selecting, a.wasSelecting == b.wasSelecting, a.topSpacing == b.topSpacing,
              a.showsUnreadDivider == b.showsUnreadDivider, a.dateHeader == b.dateHeader else { return false }
        switch (a.content, b.content) {
        case (.bubble(let x), .bubble(let y)):
            return x.body == y.body && x.quote == y.quote && x.sender == y.sender
                // ⚠️ The story card MUST be here. When a story expires the card collapses from a
                // 140pt picture to a one-line "Story unavailable", and nothing else in this
                // comparison changes — so without it the row repainted at its old frame and the
                // rows below it were laid out over the gap.
                && x.storyReply == y.storyReply
                // The whole chip, not only how many: a second person on the same emoji swaps the
                // face for a count, which changes the chip's width and can wrap the footer.
                && x.forwarded == y.forwarded && x.forwardFrom == y.forwardFrom && x.reactions == y.reactions
                && x.showsFailedBadge == y.showsFailedBadge
                && x.meta.edited == y.meta.edited && x.meta.timeText == y.meta.timeText
                && x.meta.views == y.meta.views   // a channel post's count changes the footer's width
                && x.meta.replies == y.meta.replies   // so does a group message's reply count (2026-12-01)
                // Whether the footer reserves a tick slot (BubbleText.meta's own rule). A channel
                // post keeps one only while its clock spins, so its send landing narrows the footer
                // and can unwrap it (2026-11-10). The tick's look alone stays a repaint.
                && Self.hasTickSlot(x) == Self.hasTickSlot(y)
                && x.quoteBar == y.quoteBar         // the "N Quotes" bar grows the bubble (check-3 2026-11-06)
                && x.wide == y.wide
                && x.shareable == y.shareable && x.canSwipeToReply == y.canSwipeToReply
                && x.meta.signature == y.meta.signature
                // The countdown is drawn over the footer and adds no size, so a change to it is
                // geometry-neutral by construction — it belongs on the repaint path, which is what
                // keeps the ring moving without ever re-measuring the row.
                && x.meta.expiresAt == y.meta.expiresAt
        default:
            return false
        }
    }

    /// True when the two models differ only in a channel post's view count.
    private static func onlyViewsChanged(_ a: MessageRowModel, _ b: MessageRowModel) -> Bool {
        guard case .bubble(let x) = a.content, case .bubble(let y) = b.content,
              x.meta.views != y.meta.views else { return false }
        var row = x
        row.meta.views = y.meta.views
        var same = a
        same.content = .bubble(row)
        return same == b
    }

    /// When the two models differ only in a group message's reply count: the fade for the arrow
    /// appearing (0.15 s) or going (0.2 s), nil otherwise (a new number is not faded).
    private static func repliesFade(_ a: MessageRowModel, _ b: MessageRowModel) -> Double? {
        guard case .bubble(let x) = a.content, case .bubble(let y) = b.content,
              x.meta.replies != y.meta.replies else { return nil }
        var row = x
        row.meta.replies = y.meta.replies
        var same = a
        same.content = .bubble(row)
        guard same == b else { return nil }
        if x.meta.replies == nil { return 0.15 }
        if y.meta.replies == nil { return 0.2 }
        return nil
    }

    /// The same test `BubbleText.meta` makes before it appends the tick's slot to the footer.
    private static func hasTickSlot(_ b: BubbleRow) -> Bool {
        (b.isMe || b.meta.tick == .sending) && b.meta.tick != .none && b.meta.tick != .failed
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        rowId = nil
        model = nil
        dropBands()
        fwdPressed = false   // the row view lifts the tint itself (`MessageRowView.prepareForReuse`)
        // Owner audit 2026-10-06 chat #78: the slide the list adds to a reacted row's neighbours
        // rides the cell's own layer; a recycled cell must not carry it into the next row.
        // owner 2026-10-25: one key per slide now (they add up), so every one of them goes.
        for k in layer.animationKeys() ?? [] where k.hasPrefix("reaction.neighbour") { layer.removeAnimation(forKey: k) }
        rowView.prepareForReuse()
    }

    /// ⛔ THE WALLPAPER SLICES ARE MEASURED AGAIN WHERE THE CELL LANDS — owner, 2026-10-07: in a run
    /// of incoming bubbles over a wallpaper the first kept its dark fill and the rest showed only
    /// the rim. `configure` runs BEFORE the list hands the cell its frame, so the slice measured the
    /// cell's old place (off the screen, where recycled cells come from), and a list at rest sends
    /// no scroll tick to correct it. Placement is the one moment that always comes after both.
    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        WallpaperBlurSliceView.reposition(in: self)
        BubbleFillView.repositionGradients(in: self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The row view is sized from the plan, never from the cell: if the two ever disagree the
        // plan is right, and stretching the view to a stale cell frame is how content ends up
        // drawn at one size and measured at another.
        if rowView.frame.size != contentView.bounds.size, rowView.plan == nil {
            rowView.frame = contentView.bounds
        }
    }

    // MARK: - Taps

    // ── The link card's press tint (owner 2026-10-15: "no animation, not feeling to click") ──
    // Raw touches, not a recogniser: the tap recogniser only speaks when the finger lifts, and the
    // tint has to come on as it lands. Touches are not cancelled by the recognisers (UIKit default),
    // and a scroll that takes the touch over cancels it here, which lifts the tint. Not in selection
    // mode, where a tap toggles the row, and not on the card's own button, which is its own target.
    private var linkPressed = false
    private func linkPress(_ touches: Set<UITouch>) -> Bool {
        guard let m = model, !m.selecting, touches.count == 1, let t = touches.first else { return false }
        let p = t.location(in: rowView)
        return rowView.hitsLinkCard(p) && !rowView.hitsLinkButton(p) && !rowView.hitsCallJoin(p)
            && !rowView.hitsQuoteMusicPlay(p)
    }
    private func liftLinkPress(tapped: Bool = false) {
        guard linkPressed else { return }
        linkPressed = false
        rowView.setLinkCardPressed(false, tapped: tapped)
    }
    // The "Forwarded from" block's press tint (owner 2026-11-10), the same raw-touch way: it
    // should light as the finger lands, so it reads as a button.
    private var fwdPressed = false
    private func fwdPress(_ touches: Set<UITouch>) -> Bool {
        guard let m = model, !m.selecting, touches.count == 1, let t = touches.first else { return false }
        return rowView.hitsForwardSource(t.location(in: rowView))
    }
    private func liftFwdPress() {
        guard fwdPressed else { return }
        fwdPressed = false
        rowView.setForwardSourcePressed(false)
    }
    // A channel article's card (SPEC 4.4.1 / 11.2): the same raw-touch press tint, so it reads as
    // something that opens. Not on a reply quote inside it, which jumps instead.
    private var articlePressed = false
    private func articlePress(_ touches: Set<UITouch>) -> Bool {
        guard let m = model, !m.selecting, touches.count == 1, let t = touches.first else { return false }
        let p = t.location(in: rowView)
        return rowView.hitsArticleCard(p) && !rowView.hitsQuote(p)
    }
    private func liftArticlePress() {
        guard articlePressed else { return }
        articlePressed = false
        rowView.setArticlePressed(false)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if linkPress(touches) { linkPressed = true; rowView.setLinkCardPressed(true) }
        else if fwdPress(touches) { fwdPressed = true; rowView.setForwardSourcePressed(true) }
        else if articlePress(touches) { articlePressed = true; rowView.setArticlePressed(true) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if linkPressed, !linkPress(touches) { liftLinkPress() }   // slid off the card
        if fwdPressed, !fwdPress(touches) { liftFwdPress() }
        if articlePressed, !articlePress(touches) { liftArticlePress() }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        liftLinkPress(tapped: true)   // a finger lifted on the card: the tap's press plays
        liftFwdPress()
        liftArticlePress()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        liftLinkPress()
        liftFwdPress()
        liftArticlePress()
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard let m = model else { return }
        let p = g.location(in: rowView)

        if m.selecting {
            if case .notice = m.content { return }   // no circle, nothing to select
            // In selection mode the whole row toggles — the checkbox is the affordance, not the
            // only target. Theirs suppresses every other tap handler here for the same reason.
            //
            // THE TICK IS WRITTEN ONTO THE VIEW FIRST, then the model is told. That is their
            // `handleTap`: `selectionView.isSelected = true`, then `selectionState.add(...)`. The
            // circle fills on the same frame as the finger instead of waiting for a model rebuild,
            // a signature re-hash and a reconfigure to come back round.
            rowView.setSelectedImmediately(!m.selected)
            model?.selected.toggle()
            syncSelectionBand(animated: true)
            delegate?.rowCellDidToggleSelection(self)
            return
        }
        // ⚠️ NO CHECKBOX TARGET OUTSIDE SELECTION MODE. The lane survives one pass past the exit so
        // the circle has somewhere to slide out through, and a tap landing in that 0.2s window used
        // to re-enter selection. Theirs gates on `isShowingSelectionUI` alone, which is `m.selecting`.
        switch m.content {
        case .call:
            // Only the bubble asks to call again; the empty row beside it is wallpaper (his
            // report, 2026-08-27) — see `hitsCallBubble`.
            if rowView.hitsCallBubble(p) { delegate?.rowCellDidTapCallRow(self) }
            return
        case .notice(let n):
            // The buttons first: they are the answer, the pill above them is only the question.
            if !n.actions.isEmpty, let action = rowView.noticeAction(at: p) {
                delegate?.rowCell(self, didTapNoticeAction: action)
                return
            }
            if let target = n.tapTargetId, n.style == .pill {
                delegate?.rowCellDidTapPinNotice(self, jumpTo: target)
            }
            return
        case .bubble(let b):
            // The failed badge IS the retry button, and it is tested first: it sits outside the
            // bubble, so it can never be confused with anything drawn inside one.
            // The badge is a menu button now and opens its own menu; this tap only has to stay out
            // of its way. Kept first so nothing under the badge reacts as well.
            if b.showsFailedBadge, rowView.hitsFailBadge(p) { return }
            if rowView.hitsShare(p) {
                delegate?.rowCellDidTapShare(self)
                return
            }
            if rowView.hitsReactions(p) {
                tappedReaction = rowView.reactionEmoji(at: p)
                delegate?.rowCellDidTapReactions(self)
                return
            }
            // owner 2026-10-18: the group sender's name sits INSIDE the first bubble of a run now, and
            // a file, location or contact bubble answers a tap anywhere on itself. The name is tested
            // before them so a tap on it still opens the profile. Its rect never overlaps the content.
            if let s = b.sender, rowView.hitsSenderName(p) {
                delegate?.rowCell(self, didTapSender: s.uid)
                return
            }
            // "Forwarded from <group or channel>" opens the source at the post (owner 2026-11-10).
            // Its rect sits in the header band and never overlaps the content.
            if rowView.hitsForwardSource(p) {
                openForwardSourceWithFlash()
                return
            }
            // The picture opens the viewer. Before the quote test, because a media bubble's quote
            // sits above the picture and the two rects never overlap.
            // A view-once pill opens the one-shot viewer; a pending placeholder opens nothing, and
            // the model says which by leaving `opens` false.
            if rowView.hitsPill(p) {
                if case .pill(let pill) = b.body, pill.opens {
                    delegate?.rowCellDidTapPill(self)
                }
                return
            }
            // THE X IN THE UPLOAD INDICATOR CANCELS THE TRANSFER, and it is asked before the
            // picture and before the tiles because it is drawn on top of both. A settled item
            // falls through to them on purpose: the indicator is gone by then and the tap is
            // somebody opening a photo that happens to have just finished.
            //
            // ⛔ THROUGH THE CHAT, NOT STRAIGHT TO THE SERVICE. This used to call
            // `MediaSend.cancel` on its own, on the belief that "the bubble itself is removed by
            // `runRegisteredSend`". It is not: that path removes the LOCAL pending row, and a media
            // send has already committed a message document by the time its ring is on screen. So
            // the transfer stopped and the bubble stayed — his "the X does nothing". The chat owns
            // the whole teardown; see `cancelMediaSend`.
            if rowView.hitsUploadRing(p), case .media(let media) = b.body, media.cancellable,
               let key = media.clientId, !MediaSend.shared.isItemDone(key) {
                delegate?.rowCellDidTapCancelUpload(self)
                return
            }
            if let i = rowView.uploadRingTileIndex(at: p), case .album(let a) = b.body, a.cancellable,
               a.tiles.indices.contains(i), let key = a.tiles[i].uploadKey,
               !MediaSend.shared.isItemDone(key), !MediaSend.shared.isItemCancelled(key) {
                MediaSend.shared.cancelItem(key)
                return
            }
            if rowView.hitsQuoteBar(p) {
                delegate?.rowCellDidTapQuotes(self)
                return
            }
            // A hidden-text quote's channel chip opens the quoted post (owner 2026-11-21); the rest
            // of its media opens the viewer, below. The link card's route: `openQuote`.
            if rowView.hitsQuoteChip(p) {
                delegate?.rowCellDidTapLinkCard(self)
                return
            }
            if rowView.hitsMedia(p) {
                // Not downloaded yet: the tap starts, cancels or retries the download — the reference
                // apps' rule — and never opens a viewer onto a file that is not here.
                if rowView.handleMediaDownloadTap(at: p) { return }
                // Re-publish the rect from where the picture is RIGHT NOW. The one written when
                // this cell was configured is stale the moment the list scrolls, and a flight from
                // a stale rect leaves the photo out of its own bubble.
                rowView.refreshFlightRects()
                delegate?.rowCellDidTapMedia(self)
                return
            }
            if let tile = rowView.albumTileIndex(at: p) {
                // A tile not downloaded yet: the tap is its download's, as for a single photo.
                if rowView.handleAlbumDownloadTap(tile: tile, at: p) { return }
                rowView.refreshFlightRects()
                delegate?.rowCell(self, didTapAlbumTile: tile)
                return
            }
            if rowView.hitsStoryReply(p) {
                rowView.refreshFlightRects()
                delegate?.rowCellDidTapStoryReply(self)
                return
            }
            // A call card's Join button, and its card body, both open the call (the body does what
            // tapping the link does). The list debounces, so a double tap joins once.
            if rowView.hitsCallJoin(p) {
                // A group invite's bottom button opens the group, as its card button used to.
                if case .text(let t) = b.body, case .group? = t.linkPreview?.shape {
                    delegate?.rowCellDidTapLinkProfile(self)
                } else {
                    delegate?.rowCellDidTapCallJoin(self)
                }
                return
            }
            if rowView.hitsLinkCard(p), case .text(let t) = b.body, case .call? = t.linkPreview?.shape {
                delegate?.rowCellDidTapCallJoin(self)
                return
            }
            // A story card: its button and its body both open the story, which the card tap does.
            if rowView.hitsLinkCard(p), case .text(let t) = b.body, case .story? = t.linkPreview?.shape {
                delegate?.rowCellDidTapLinkCard(self)
                return
            }
            // A quoted song's play glyph plays it here; the rest of the card opens the post
            // (owner 2026-11-21, design "QA").
            if rowView.hitsQuoteMusicPlay(p) {
                rowView.toggleQuotedMusic()
                return
            }
            // The card's BUTTON before the card, for the same reason the contact card's is.
            if rowView.hitsLinkButton(p) {
                delegate?.rowCellDidTapLinkProfile(self)
                return
            }
            // An article inside a chat bubble (owner 2026-12-01, SPEC 11.7): its card or its quote
            // box opens the reader, before the quote card it may sit in. Inside a channel quote card
            // only the card's "Open article" button does; the rest of it falls through to the quote
            // card below, which opens the source post (owner 2026-12-02).
            if case .text = b.body, rowView.hitsArticle(p), !rowView.hitsQuotedArticleBody(p) {
                delegate?.rowCellDidTapArticle(self)
                return
            }
            if rowView.hitsLinkCard(p) {
                // A quote card's tap is felt as well as seen (owner 2026-11-29), with its press look.
                if rowView.linkCardIsQuote { Haptics.impact(.light) }
                delegate?.rowCellDidTapLinkCard(self)
                return
            }
            if rowView.hitsPollResults(p) {   // 2026-10-19 the footer opens the results page
                delegate?.rowCellDidTapPollResults(self)
                return
            }
            if let option = rowView.pollOptionIndex(at: p) {
                // Straight to the row: a vote is a toggle against the live selection, which only
                // the poll view holds. Nothing upstream would have a fresher copy.
                rowView.castPollVote(option: option)
                return
            }
            if rowView.hitsFile(p) {
                // A song plays from its own controls; the rest of its bubble opens nothing.
                if rowView.fileIsMusic { return }
                delegate?.rowCellDidTapFile(self)
                return
            }
            if rowView.hitsLocation(p) {
                delegate?.rowCellDidTapLocation(self)
                return
            }
            // A channel article: a reply quote inside it still jumps (tested just below), the rest
            // of the card opens the reader.
            if rowView.hitsArticle(p), !(rowView.hitsQuote(p) && b.quote != nil), !rowView.hitsQuotedArticleBody(p) {
                delegate?.rowCellDidTapArticle(self)
                return
            }
            // The BUTTON before the card: it sits inside the card's own rect, so testing the card
            // first would swallow every tap on it.
            if rowView.hitsContactButton(p) {
                delegate?.rowCellDidTapContactMessage(self)
                return
            }
            if rowView.hitsContactCard(p) {
                delegate?.rowCellDidTapContactCard(self)
                return
            }
            if rowView.hitsQuote(p), let q = b.quote {
                // The quote's own anchor: a status quote flies the story out of THIS thumbnail, a
                // message quote jumps to the original.
                if q.isStatus { delegate?.rowCell(self, didTapStoryQuote: q.targetId) }
                else { delegate?.rowCell(self, didTapQuoteJumpTo: q.targetId) }
                return
            }
            if let s = b.sender, rowView.hitsAvatar(p) || rowView.hitsSenderName(p) {
                delegate?.rowCell(self, didTapSender: s.uid)
                return
            }
            if let run = rowView.linkRun(at: p) {
                // A #tag / $tag (Tag Search, Fariin Plus): with the feature off the tap does nothing,
                // as before tags were tappable.
                if TagPosts.isTagURL(run.url) {
                    if TagPosts.tapsOpen { delegate?.rowCell(self, didTapLink: run.url) }
                    return
                }
                guard run.hidden else { delegate?.rowCell(self, didTapLink: run.url); return }
                // A post in a channel the admin panel trusts (owner 2026-11-18) opens straight away.
                // Only a post IN that channel, and not one forwarded into it from elsewhere.
                if let cid, !b.forwarded, LiveFeatures.shared.trustedLinkChannels.contains(cid) {
                    delegate?.rowCell(self, didTapLink: run.url)
                    return
                }
                // Words linked to an address they do not show (Format > Link, owner 2026-11-16):
                // the address first, the reference app's way, so a link cannot pass for another site.
                guard let top = WebLink.topViewController() else { return }
                let shown = run.url.absoluteString.count > 300
                    ? String(run.url.absoluteString.prefix(299)) + "…" : run.url.absoluteString
                let ask = UIAlertController(title: "Open This Link?", message: shown, preferredStyle: .alert)
                ask.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                let open = UIAlertAction(title: "Open", style: .default) { [weak self] _ in
                    guard let self else { return }
                    self.delegate?.rowCell(self, didTapLink: run.url)
                }
                ask.addAction(open)
                ask.preferredAction = open
                top.present(ask, animated: true)
                return
            }
            // The rest of a bubble forwarded from a group or channel opens that source at the post,
            // as its "Forwarded from" block does (owner 2026-12-01). Last, so nothing above loses
            // its tap.
            if rowView.hitsForwardedBubble(p) {
                openForwardSourceWithFlash()
                return
            }
        }
    }

    /// The source opens with an answer the eye can see: the block's tint, held a moment even after
    /// the quickest tap (owner 2026-12-01). No haptic: the owner asked for the buzz to go.
    private func openForwardSourceWithFlash() {
        liftFwdPress()
        rowView.flashForwardSource()
        delegate?.rowCellDidTapForwardSource(self)
    }
}
