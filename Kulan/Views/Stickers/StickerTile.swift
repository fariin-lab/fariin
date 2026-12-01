import UIKit

// ⛔ ONE STICKER TILE, ONE LONG-PRESS — owner 2026-12-01 (video stickers; vsticker SPEC 7.3).
//
// • `StickerTileCell` draws a sticker in the Popular grid and in search: a video or public sticker
//   through `VideoStickerView` (mini, then the still, then the moving picture, as the engine allows),
//   any other sticker through `StickerPlayerView` (WebP / .tgs packs, my PNGs), exactly as the
//   keyboard draws them. Press scale 0.92, none under Reduce Motion.
// • `StickerTileActions.menu` is the one long-press menu everywhere (keyboard, Popular, search):
//     someone else's public sticker: Send, Save / Remove from Saved, Add to Set, Report, Hide
//       stickers from this maker;
//     mine: Send, Save / Remove from Saved, Add to Set, Share to Popular / Stop sharing (only with
//       the `publish` switch on and a sticker I made), Try upload again (failed upload), Delete;
//     a pack sticker: Send, Save / Remove from Saved, Add to Set, View Pack.
//   (2026-12-01 sticker sets: the full order is on `menu` below.)
// • `StickerPreviewController`: the long-press card, 220 x 220 with the sticker at 200 pt, playing.
// • `StickerRemovedWatch`: public stickers in my keyboard that staff removed (SPEC R21): read
//   `removed.json` when its `gen` changed, ask `stkState` only for the shas it names that I hold.

final class StickerTileCell: UICollectionViewCell {
    static let id = "StickerTileCell"
    private let art = StickerPlayerView()
    private let video = VideoStickerView(role: .grid)
    private let note = UILabel()
    private let makeGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let makeGlyph = UIImageView(image: UIImage(systemName: "plus",
                                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)))
    private let makeLabel = UILabel()
    private var usesVideo = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(art)
        contentView.addSubview(video)
        note.font = .systemFont(ofSize: 10, weight: .semibold)
        note.textColor = .secondaryLabel
        note.textAlignment = .center
        note.numberOfLines = 2
        note.adjustsFontSizeToFitWidth = true
        note.minimumScaleFactor = 0.7
        note.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.92)
        note.clipsToBounds = true
        note.isHidden = true
        contentView.addSubview(note)
        makeGlass.clipsToBounds = true
        makeGlass.layer.cornerCurve = .continuous
        makeGlass.isUserInteractionEnabled = false
        makeGlyph.tintColor = .label
        makeGlyph.contentMode = .center
        makeLabel.text = "Make"
        makeLabel.font = .systemFont(ofSize: 12, weight: .medium)
        makeLabel.textColor = .secondaryLabel
        makeLabel.textAlignment = .center
        makeGlass.contentView.addSubview(makeGlyph)
        makeGlass.contentView.addSubview(makeLabel)
        makeGlass.isHidden = true
        contentView.addSubview(makeGlass)
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        art.frame = b.insetBy(dx: 2, dy: 2)
        video.frame = b.insetBy(dx: 2, dy: 2)
        makeGlass.frame = b.insetBy(dx: 4, dy: 4)
        makeGlass.layer.cornerRadius = 14
        let mb = makeGlass.bounds
        makeGlyph.frame = CGRect(x: 0, y: mb.midY - 22, width: mb.width, height: 26)
        makeLabel.frame = CGRect(x: 2, y: mb.midY + 6, width: mb.width - 4, height: 16)
        let nh: CGFloat = 26
        note.frame = CGRect(x: 2, y: b.height - nh - 2, width: b.width - 4, height: nh)
        note.layer.cornerRadius = 6
    }

    /// `pixelSize` = the tile's pixel side (points x min(scale, 2)).
    func show(_ s: Sticker, pixelSize: Int) {
        makeGlass.isHidden = true
        usesVideo = s.isVideo || s.isPublic
        if usesVideo {
            art.setSticker(url: nil, pixelSize: 0)
            art.isHidden = true
            video.isHidden = false
            video.show(sticker: s)
        } else {
            video.clear()
            video.isHidden = true
            art.isHidden = false
            art.setSticker(url: StickerStore.shared.fileURL(for: s), pixelSize: pixelSize)
            art.play()
        }
        setNote(StickerTileActions.noteText(for: s))
        accessibilityLabel = VideoStickerView.voiceLabel(emoji: s.emoji, moving: s.isVideo)
        accessibilityTraits = .button
    }

    /// The first tile of Popular: opens the maker.
    func showMake() {
        art.setSticker(url: nil, pixelSize: 0)
        art.isHidden = true
        video.clear()
        video.isHidden = true
        setNote(nil)
        makeGlass.isHidden = false
        accessibilityLabel = "Make a sticker"
        accessibilityTraits = .button
    }

    private func setNote(_ text: String?) {
        note.text = text.map { " \($0) " }
        note.isHidden = text == nil
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, !UIAccessibility.isReduceMotionEnabled else { return }
            let t: CGAffineTransform = isHighlighted ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.contentView.transform = t
            }
        }
    }

    func willShow() { if !usesVideo { art.play() } }
    func didHide() { if !usesVideo { art.stop() } }

    override func prepareForReuse() {
        super.prepareForReuse()
        art.stop()
        video.clear()
        contentView.transform = .identity
        note.isHidden = true
    }
}

/// The long-press card: the sticker at 200 pt on a 220 pt card, playing (a video one through the
/// preview role, which the engine always lets play).
final class StickerPreviewController: UIViewController {
    private let sticker: Sticker

    init(sticker: Sticker) {
        self.sticker = sticker
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = CGSize(width: 220, height: 220)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let frame = CGRect(x: 10, y: 10, width: 200, height: 200)
        if sticker.isVideo || sticker.isPublic {
            let v = VideoStickerView(role: .preview)
            v.frame = frame
            view.addSubview(v)
            v.show(sticker: sticker)
        } else {
            let p = StickerPlayerView()
            p.frame = frame
            view.addSubview(p)
            p.setSticker(url: StickerStore.shared.fileURL(for: sticker),
                         pixelSize: Int(200 * min(UIScreen.main.scale, 3)))
            p.play()
        }
    }
}

/// What the screen that owns a tile does after a menu choice.
struct StickerMenuHooks {
    var send: () -> Void
    /// Something about this sticker changed (saved, deleted, hidden): redraw.
    var changed: () -> Void
    /// A short line on the owner's own surface (the panel sits above the app window's toasts).
    var flash: (String) -> Void
    /// 2026-12-01 sticker sets: the set whose shelf the tile sits in ("Remove from <set>").
    var inSet: StickerSetModel? = nil
    /// The pack sticker's own pack, opened from the menu ("View Pack"). nil hides it.
    var viewPack: (() -> Void)? = nil
    /// A tile in Recently Used: "Remove from Recents".
    var removeFromRecents: (() -> Void)? = nil
}

@MainActor
enum StickerTileActions {
    // MARK: Session lists (hidden makers' and reported stickers drop out of Popular and search)

    private static var hiddenKey: String { "stickerHidden.shas." + ChatService.uid }
    private static var reportedKey: String { "stickerReported.shas." + ChatService.uid }

    /// Read once per account, not per tile (a Popular page filters 300).
    private static var dropCache: (uid: String, shas: Set<String>)?

    private static func remember(_ sha: String, in key: String) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !list.contains(sha) else { return }
        list.insert(sha, at: 0)
        UserDefaults.standard.set(Array(list.prefix(500)), forKey: key)
        dropCache = nil
    }

    /// Popular / search leave these out (SPEC 4 "phone touches"): makers I hid, stickers I reported,
    /// removed ones.
    static func isDropped(_ sha: String) -> Bool {
        let uid = ChatService.uid
        if dropCache?.uid != uid {
            let d = UserDefaults.standard
            let shas = Set((d.stringArray(forKey: hiddenKey) ?? []) + (d.stringArray(forKey: reportedKey) ?? []))
            dropCache = (uid, shas)
        }
        return dropCache?.shas.contains(sha) == true || StickerRemovedWatch.removed.contains(sha)
    }

    static func sha(of s: Sticker) -> String { s.sha ?? s.stickerId }

    /// The small line on a tile: upload failed, sharing, removed (SPEC 7.3 tile states).
    static func noteText(for s: Sticker) -> String? {
        if StickerRemovedWatch.isRemoved(s) { return "Sticker removed" }
        guard s.isMine else { return nil }
        if s.uploadState == .failed { return "Not uploaded" }
        if s.pubState == "pending" { return "Sharing..." }
        return nil
    }

    // MARK: The menu

    // ⛔ 2026-12-01 STICKER SETS (vsticker SETS-SPEC 3.1, SEAM V4; owner: "when long press sticker show
    // new feature add to set"). One order everywhere, each item only where it applies:
    //   Send, Save / Remove from Saved, Add to Set, Remove from "<set>" (on a set's shelf), then the
    //   video sticker items (Share to Popular / Stop sharing, Try upload again, Edit, Report, Hide
    //   maker), View Pack, Remove from Recents, and Delete last (red, a sticker I made).
    // "Favorites" is shown as "Saved" for stickers (the GIF menu keeps "Favorites"). A made sticker
    // that no set holds has no "Remove from Saved": that would delete it, so Delete (which asks) is
    // the way. Our own line icons on the set items.
    static func menu(for s: Sticker, hooks: StickerMenuHooks) -> UIMenu {
        let store = StickerStore.shared
        let sets = StickerSets.shared
        let setsOn = AppFeatures.stickerSets
        let ref = StickerRef.ref(for: s)
        var items: [UIMenuElement] = []

        let removeFromSet: UIAction? = {
            guard let st = hooks.inSet, let ref, st.contains(ref) else { return nil }
            return UIAction(title: "Remove from \u{201C}\(st.name)\u{201D}", image: UIImage(named: "ic_list_minus")) { _ in
                let kept = sets.remove(ref, from: st.id)
                hooks.changed()
                hooks.flash(kept ? "Kept in Saved" : "Removed from \(st.name)")
            }
        }()

        // A made sticker whose picture is not on this phone (deleted on another phone, not restored
        // yet): only taking it out of the set is offered (SETS-SPEC 3.7).
        if s.isMine, !StickerStore.hasMineFile(s.stickerId), let removeFromSet {
            return UIMenu(children: [removeFromSet])
        }

        if !StickerRemovedWatch.isRemoved(s) {
            items.append(UIAction(title: "Send", image: UIImage(systemName: "paperplane")) { _ in hooks.send() })
        }

        // Save / Remove from Saved.
        let saved = store.isFavorite(s)
        if saved, !s.isMine || sets.holdsMine(s.stickerId) {
            items.append(UIAction(title: "Remove from Saved", image: UIImage(named: "ic_star_slash")) { _ in
                store.removeFavorites([s.id])
                hooks.changed()
                hooks.flash("Removed from Saved")
            })
        } else if !saved, !StickerRemovedWatch.isRemoved(s) {
            items.append(UIAction(title: "Save", image: UIImage(named: "ic_star_outline")) { _ in
                guard !store.savedFull || s.isMine else {
                    hooks.flash("Saved is full. Remove some to save more.")
                    return
                }
                if s.isMine { store.keepInSaved(s) } else { store.addFavorite(s) }
                hooks.changed()
                hooks.flash("Saved")
                if s.isPublic {
                    let hash = Self.sha(of: s)
                    Task { _ = try? await StickerService.save(sha: hash) }   // counts toward Popular (SEAM V3)
                }
            })
        }

        if setsOn, ref != nil, !StickerRemovedWatch.isRemoved(s) {
            items.append(UIAction(title: "Add to Set", image: UIImage(named: "ic_list_plus")) { _ in
                DispatchQueue.main.async { AddToSetDoor.present([s], flash: hooks.flash) }
            })
        }
        if let removeFromSet { items.append(removeFromSet) }

        if s.isMine {
            let state = s.pubState
            let shared = state == "live" || state == "pending" || state == "review"
            if StickerFeatures.publish, s.mayPublish, !shared {
                items.append(UIAction(title: "Share to Popular", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    DispatchQueue.main.async { sharePopular(s, hooks: hooks) }
                })
            }
            if shared {
                items.append(UIAction(title: "Stop sharing", image: UIImage(systemName: "eye.slash")) { _ in
                    DispatchQueue.main.async { stopSharing(s, hooks: hooks) }
                })
            }
            if s.uploadState == .failed {
                items.append(UIAction(title: "Try upload again", image: UIImage(systemName: "arrow.clockwise")) { _ in
                    StickerLibrary.shared.retry(s)
                    hooks.changed()
                })
            }
            // Edit (SPEC 7.2, 7.3): the maker again with this sticker's trim, square, zoom and text,
            // when its video is still in the photo library. Create then replaces this tile.
            if s.isVideo, !StickerRemovedWatch.isRemoved(s) {
                items.append(UIAction(title: "Edit", image: UIImage(named: "ic_pen")) { _ in
                    DispatchQueue.main.async {
                        if !StickerCreatorDoor.editVideo(s) {
                            hooks.flash("The video for this sticker isn't on your phone anymore.")
                        }
                    }
                })
            }
        } else if s.isPublic {
            items.append(UIAction(title: "Report", image: UIImage(systemName: "flag")) { _ in
                DispatchQueue.main.async { report(s, hooks: hooks) }
            })
            items.append(UIAction(title: "Hide stickers from this maker", image: UIImage(systemName: "eye.slash")) { _ in
                DispatchQueue.main.async { hideMaker(s, hooks: hooks) }
            })
        } else if let viewPack = hooks.viewPack {
            items.append(UIAction(title: "View Pack", image: UIImage(named: "ic_sticker")) { _ in
                DispatchQueue.main.async { viewPack() }
            })
        }

        if let removeFromRecents = hooks.removeFromRecents {
            items.append(UIAction(title: "Remove from Recents", image: UIImage(named: "ic_clock_slash")) { _ in
                removeFromRecents()
            })
        }

        if s.isMine {
            items.append(UIAction(title: "Delete", image: UIImage(named: "ic_trash"), attributes: .destructive) { _ in
                DispatchQueue.main.async { confirmDelete(s, hooks: hooks) }
            })
        }
        return UIMenu(children: items)
    }

    // MARK: Actions

    private static func present(_ vc: UIViewController) {
        guard let top = WebLink.topViewController() else { return }
        if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }

    private static func tell(_ title: String, _ text: String?) {
        let a = UIAlertController(title: title, message: text, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(a)
    }

    /// The confirm sheet before sharing (SPEC D5, R7a, 6): the gate first, then the short rules.
    static func sharePopular(_ s: Sticker, hooks: StickerMenuHooks) {
        Task { @MainActor in
            let gate = await StickerService.gate()
            guard gate.canPublish else {
                tell("Can't share right now", StickerService.words(for: gate.reason ?? "gate-off"))
                return
            }
            let legacy = s.originValue == .legacy
            let a = UIAlertController(
                title: "Share to Popular?",
                message: "Anyone on Fariin can find it in Popular and search. Share only stickers you made yourself. No people without their permission, no nudity or violence.",
                preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Not now", style: .cancel))
            a.addAction(UIAlertAction(title: legacy ? "I made it. Share" : "Share", style: .default) { _ in
                Task { @MainActor in
                    do {
                        let lang = Locale.current.language.languageCode?.identifier ?? "en"
                        try await StickerLibrary.shared.publish(s, emojis: s.emojis ?? [s.emoji],
                                                                tags: s.keywords ?? [], caption: "", lang: lang)
                        hooks.flash("Sharing. We check it before it shows in Popular.")
                        hooks.changed()
                    } catch {
                        tell("Couldn't share", StickerService.words(for: StickerService.reason(of: error)))
                    }
                }
            })
            present(a)
        }
    }

    /// Delete asks first (SPEC 7.2), on the glass card (SETS-SPEC 3.6): the sticker leaves Saved,
    /// every set, Recents and my account's copy; copies already sent stay in their chats.
    static func confirmDelete(_ s: Sticker, hooks: StickerMenuHooks) {
        GlassConfirmDoor.show(title: "Delete Sticker?",
                              message: "It leaves Saved and all your sets. Chats you sent it to keep it.",
                              confirm: "Delete") {
            StickerStore.shared.deleteEverywhere(s)
            hooks.changed()
        }
    }

    static func stopSharing(_ s: Sticker, hooks: StickerMenuHooks) {
        Task { @MainActor in
            do {
                try await StickerLibrary.shared.unpublish(s)
                hooks.flash("No longer shared")
                hooks.changed()
            } catch {
                tell("Couldn't stop sharing", StickerService.words(for: StickerService.reason(of: error)))
            }
        }
    }

    /// The 8 reasons of SPEC 6, as the report callable's categories.
    private static let reasons: [(id: String, title: String)] = [
        ("nudity", "Sexual content"),
        ("child_safety", "Child safety"),
        ("violence", "Violence"),
        ("hate", "Hate"),
        ("bullying", "Bullying"),
        ("no_permission", "Shows me or someone without permission"),
        ("ip", "Copyright"),
        ("spam", "Spam"),
    ]

    static func report(_ s: Sticker, hooks: StickerMenuHooks) {
        let hash = Self.sha(of: s)
        let sheet = UIAlertController(title: "Report sticker", message: "What's wrong with it?", preferredStyle: .actionSheet)
        for r in reasons {
            sheet.addAction(UIAlertAction(title: r.title, style: .default) { _ in
                Task { @MainActor in
                    do {
                        try await StickerService.report(sha: hash, category: r.id, note: nil)
                        remember(hash, in: reportedKey)
                        hooks.flash("Thanks. We'll take a look.")
                        hooks.changed()
                    } catch {
                        tell("Couldn't send the report", StickerService.words(for: StickerService.reason(of: error)))
                    }
                }
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(sheet)
    }

    static func hideMaker(_ s: Sticker, hooks: StickerMenuHooks) {
        let hash = Self.sha(of: s)
        let a = UIAlertController(title: "Hide stickers from this maker?",
                                  message: "You won't see their stickers in Popular or search.",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        a.addAction(UIAlertAction(title: "Hide", style: .destructive) { _ in
            Task { @MainActor in
                do {
                    try await StickerService.hideMaker(sha: hash)
                    remember(hash, in: hiddenKey)
                    hooks.flash("Hidden")
                    hooks.changed()
                } catch {
                    tell("Couldn't hide", StickerService.words(for: StickerService.reason(of: error)))
                }
            }
        })
        present(a)
    }
}

/// Public stickers in my keyboard that were removed (SPEC 6, R21, edge 15).
@MainActor
enum StickerRemovedWatch {
    private(set) static var removed: Set<String> = []
    private static var lastGen: Int?
    private static var running = false

    static func isRemoved(_ s: Sticker) -> Bool { s.isPublic && removed.contains(StickerTileActions.sha(of: s)) }

    /// At keyboard open. `done` runs only when something new was found.
    static func check(_ stickers: [Sticker], done: @escaping @MainActor () -> Void) {
        guard !running, StickerFeatures.library else { return }
        let held = Set(stickers.filter(\.isPublic).map { StickerTileActions.sha(of: $0) })
        guard !held.isEmpty else { return }
        running = true
        Task { @MainActor in
            defer { running = false }
            guard let list = await StickerService.removedList(), list.gen != lastGen else { return }
            let named = Array(held.intersection(list.shas))
            if named.isEmpty { lastGen = list.gen; return }
            guard let states = try? await StickerService.states(named) else { return }
            lastGen = list.gen
            let gone = Set(states.filter { $0.value == "removed" || $0.value == "unlisted" }.map { $0.key })
            guard !gone.subtracting(removed).isEmpty else { return }
            removed.formUnion(gone)
            done()
        }
    }
}
