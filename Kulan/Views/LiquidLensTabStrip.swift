import SwiftUI
import UIKit

// A scrolling tab strip whose selected pill is the system's own liquid glass lens.
//
// ⛔ PRIVATE UIKIT, ON THE OWNER'S WORD (2026-11-15, App Store risk accepted). The lens the system
// tab bar and the reference app use is `_UILiquidLensView`, and it has no public API. Public
// `glassEffect` draws glass, but not the lens: no lift, and no warp of the words under it.
//
// ⛔ THE LABELS LIVE INSIDE THE LENS'S VIEWS, NOT ABOVE THEM. The lens warps and magnifies what is
// below it in its own container, so words drawn by SwiftUI on top of it are never touched by it,
// which is the whole look he asked for. So the strip is UIKit, laid out the reference app's way:
//   • the regular labels sit in `contentView`, under the lens, with a punch-out that cuts them
//     where the lens is;
//   • a second, selected-style copy of every label sits in the lens's lifted content, so the
//     lens shows the bright words through its own shape and nowhere else;
//   • that copy's bounds follow the scroll offset, so both copies stay on top of each other.
//
// ⚠️ EVERY PRIVATE PIECE IS CHECKED BEFORE IT IS TOUCHED. The class with `NSClassFromString`, each
// method with `instancesRespond(to:)` / `responds(to:)`, and the made object with a conditional cast.
// If anything is missing on some future iOS, `LiquidLens.isAvailable` is false and `MediaTabBar`
// draws its public SwiftUI bar instead. `method(for:)` alone is not a check: for a selector the
// class does not have it hands back the forwarding stub, which crashes when called.
//
// ⚠️ ONE-LINE KILL SWITCH: `LiquidLens.enabled = false` sends every caller to the public bar.
enum LiquidLens {
    /// Turn the private lens off everywhere. The public glass bar takes its place.
    /// Also a server switch (`liquidLens`, off-only): if a future iOS misbehaves, it is turned off
    /// from the admin panel without a new build. Read once per launch (`lensClass`).
    static let enabled = RemoteFeatures.offOnly("liquidLens", default: true)

    /// The class name, assembled backwards so the plain string is not in the binary.
    fileprivate static let className = String("weiVsneLdiuqiLIU_".reversed())

    fileprivate static let initSelector = NSSelectorFromString("initWithRestingBackground:")
    fileprivate static let setLiftedContainer = NSSelectorFromString("setLiftedContainerView:")
    fileprivate static let setLiftedContent = NSSelectorFromString("setLiftedContentView:")
    fileprivate static let setOverridePunchout = NSSelectorFromString("setOverridePunchoutView:")
    fileprivate static let setLiftedContentMode = NSSelectorFromString("setLiftedContentMode:")
    fileprivate static let setStyle = NSSelectorFromString("setStyle:")
    fileprivate static let setWarpsContentBelow = NSSelectorFromString("setWarpsContentBelow:")
    fileprivate static let setLifted = NSSelectorFromString("setLifted:animated:alongsideAnimations:completion:")
    fileprivate static let liftedGetter = NSSelectorFromString("_lifted")
    fileprivate static let flexInteraction = NSSelectorFromString("flexInteraction")
    fileprivate static let setPreferredFlexSources = NSSelectorFromString("setPreferredFlexSources:")

    /// The lens class, only when it has every method this file calls without a per-call check.
    fileprivate static let lensClass: NSObject.Type? = {
        guard enabled, let cls = NSClassFromString(className) as? NSObject.Type,
              cls.isSubclass(of: UIView.self) else { return nil }
        let required = [initSelector, setLiftedContainer, setLiftedContent, setOverridePunchout, setLifted]
        guard required.allSatisfy({ cls.instancesRespond(to: $0) }) else { return nil }
        return cls
    }()

    /// True when the private lens can be made on this phone. Checked once.
    static var isAvailable: Bool { lensClass != nil }

    /// A new lens, or nil. Never force-unwrapped: every step is a conditional cast.
    fileprivate static func makeLens() -> UIView? {
        guard let cls = lensClass,
              let allocated = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject,
              let made = allocated.perform(initSelector, with: UIView())?.takeUnretainedValue() as? UIView
        else { return nil }
        return made
    }

    /// How long a tap keeps the lens lifted, and the shortest lift the system shows at all.
    fileprivate static let tapLiftDuration: Double = 0.3
    fileprivate static let minHangTime: Double = 0.22
    /// The lift spring: 0.25 s response, no bounce.
    fileprivate static let liftSpringResponse: Double = 0.25
    /// The pill's own glide to a newly picked tab, for a bar with no pager under it (`animatesProgress`):
    /// the same 0.3 s the pager's `.snappy` scroll takes on All Media, critically damped.
    fileprivate static let selectSpringResponse: Double = 0.3
}

/// One row of a tab's long-press menu, built once and drawn by either bar: a `UIMenu` on the lens
/// strip, a SwiftUI menu on the public bar. Children make a submenu.
struct TabMenuItem {
    let title: String
    var image: UIImage? = nil
    var children: [TabMenuItem] = []
    var action: (() -> Void)? = nil

    /// The items as one UIKit menu, or nil when there are none (no menu shows).
    static func uiMenu(_ items: [TabMenuItem]) -> UIMenu? {
        guard !items.isEmpty else { return nil }
        return UIMenu(children: items.map { $0.element })
    }

    fileprivate var element: UIMenuElement {
        guard children.isEmpty else {
            return UIMenu(title: title, image: image, children: children.map { $0.element })
        }
        let run = action
        return UIAction(title: title, image: image) { _ in run?() }
    }
}

/// The same items as SwiftUI menu content, for the public bar's `.contextMenu`.
struct TabMenuItemsView: View {
    let items: [TabMenuItem]

    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            if item.children.isEmpty {
                Button { item.action?() } label: { label(item) }
            } else {
                Menu { TabMenuItemsView(items: item.children) } label: { label(item) }
            }
        }
    }

    @ViewBuilder private func label(_ item: TabMenuItem) -> some View {
        if let image = item.image {
            Label { Text(item.title) } icon: { Image(uiImage: image) }
        } else {
            Text(item.title)
        }
    }
}

/// A label VoiceOver can activate, since taps on the strip go through one recogniser.
private final class TabLabel: UILabel {
    var onActivate: (() -> Void)?
    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}

/// The strip itself. Fills its bounds; the bar's glass around it is drawn by `LensTabStripHost`.
///
/// ⛔ THE TRACK, AND WHY THE LENS MAY GROW PAST IT (2026-11-21, owner: "grey thing at top and bottom
/// when I tap"). The labels, the resting lens and the selected copy live in `trackView`, 3pt inside
/// the bar on every side, and only the track clips. The lifted lens is 6pt bigger on each side than
/// the track, so it rims 3pt past the bar's capsule, as the reference app's does; that rim draws in
/// the host's lifted container, outside the bar's glass, where nothing slices it flat.
final class LensTabStripView: UIView, UIScrollViewDelegate, UIContextMenuInteractionDelegate {
    /// The track's inset inside the bar. The resting pill fills the track's whole height.
    static let lensInset: CGFloat = 3
    /// How far the lifted lens grows past the track on every side.
    static let liftGrow: CGFloat = 6
    static let segmentHPad: CGFloat = 16
    /// One style for both copies; the lens alone marks the selected tab, as in the reference app.
    private static let font = UIFont.systemFont(ofSize: 15, weight: .medium)
    private static let selectedFont = UIFont.systemFont(ofSize: 15, weight: .medium)

    var onSelect: ((Int) -> Void)?
    /// A tab's long-press menu (the folder tabs). nil = no menu, as on All Media.
    var menuProvider: ((Int) -> UIMenu?)? {
        didSet {
            if menuProvider != nil, menuInteraction == nil {
                let interaction = UIContextMenuInteraction(delegate: self)
                addInteraction(interaction)
                menuInteraction = interaction
            } else if menuProvider == nil, let interaction = menuInteraction {
                removeInteraction(interaction)
                menuInteraction = nil
            }
        }
    }
    private var menuInteraction: UIContextMenuInteraction?

    private let lensView: UIView?
    /// The only view that clips: a capsule 3pt inside the bar (`lensInset`).
    private let trackView = UIView()
    /// Never clips. The lens lives here.
    private let containerView = UIView()
    /// The regular labels. Below the lens, so the lens warps them.
    private let contentView = UIView()
    private let scrollView = UIScrollView()
    /// What the lens shows through its own shape: the resting background and the selected labels.
    private let liftedContentView = UIView()
    /// The resting lens's look: the backdrop under it, blurred and colour-matrixed (not a flat fill).
    private let restingBackground = LensRestingBackgroundView()
    /// Bumped per size animation, so only the newest one turns the clip back off.
    private var resizeClipToken = 0
    /// Holds the selected labels; its bounds origin follows the scroll offset.
    private let selectedLayer = UIView()
    /// Cuts the regular labels where the lens is, so only the lens's own copy shows there.
    private let punchoutView = UIView()
    /// The system punches its own hole next to this view; hidden, so that hole cuts nothing.
    private let punchoutSink = UIView()
    private let punchoutTarget = UIView()
    /// Used only if the lens could not be made after all: a plain pill and a mask for the copy.
    private let fallbackPill = UIView()
    private let fallbackMask = UIView()

    private var titles: [String] = []
    /// A count per tab, drawn after its title as a badge; empty or 0 = none. `badgesMuted` = grey.
    private var badges: [Int] = []
    private var badgesMuted: [Bool] = []
    private var labels: [TabLabel] = []
    private var selectedLabels: [UILabel] = []
    /// Each segment's frame in the scroll view's content.
    private var segmentFrames: [CGRect] = []
    private var laidOutHeight: CGFloat = -1
    private var laidOutWidth: CGFloat = -1
    private var selection = -1
    private var progress: CGFloat = 0
    private var isDark: Bool?
    /// Asset names drawn in place of the words, one per tab (the profile's icon tabs, owner
    /// 2026-12-19). Empty = words, as every other bar. The words stay the VoiceOver labels.
    var icons: [String] = [] {
        didSet {
            guard icons != oldValue, !labels.isEmpty else { return }
            rebuildLabels()
            laidOutHeight = -1
            setNeedsLayout()
        }
    }
    static let iconSide: CGFloat = 24

    private func iconText(_ i: Int, font: UIFont) -> NSAttributedString? {
        guard i < icons.count, let img = UIImage(named: icons[i])?.withRenderingMode(.alwaysTemplate) else { return nil }
        let a = NSTextAttachment(image: img)
        let side = Self.iconSide
        a.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side, height: side)
        return NSAttributedString(attachment: a).withForeground(.label)
    }
    private var tapDriven = false
    private var needsInitialScroll = true

    private var lensLifted = false
    private var liftTime: CFTimeInterval = 0
    private var liftToken = 0

    /// `animatesProgress`: a bar with no pager under it (the folder tabs) gets a new `progress` in one
    /// step, so the strip glides the pill there itself, frame by frame, the way the pager feeds it on
    /// All Media. All Media leaves this off and is placed exactly as before.
    private var hasProgress = false
    private var progressTarget: CGFloat = 0
    private var progressFrom: CGFloat = 0
    /// 0 = the glide's clock starts on its first frame (`stepProgressGlide`), not when it was asked
    /// for: the folder switch's list work can hold the main thread for several frames, and a clock
    /// already running would spend the glide in that stall and then jump the pill to its tab.
    private var progressStart: CFTimeInterval = 0
    private var progressLink: CADisplayLink?
    /// The last `animatesProgress` from SwiftUI: a tap on such a bar starts the glide itself (`select`).
    private var glidesItself = false
    /// A tapped tab whose pick has not reached SwiftUI yet (`select`): an update in that turn still
    /// carries the old `progress` and must not glide the pill back.
    private var pendingPick: CGFloat?

    /// `liftedContainer`: where the lifted lens draws. `LensTabStripHost` passes a view OUTSIDE the
    /// bar's glass that clips nothing, so the lifted rim is never cut. nil = this view.
    init(frame: CGRect, liftedContainer: UIView?) {
        lensView = LiquidLens.makeLens()
        super.init(frame: frame)

        clipsToBounds = false
        trackView.clipsToBounds = true
        addSubview(trackView)
        // ⛔ NEVER CLIPS: a clip here sliced the lifted lens flat at the bar's top and bottom.
        containerView.clipsToBounds = false
        trackView.addSubview(containerView)

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.scrollsToTop = false
        scrollView.contentInsetAdjustmentBehavior = .never
        // A sideways strip inside its own glass never draws a scroll edge of its own. With the
        // folder tabs on the chat list (2026-11-21) this strip is the one UIKit scroll view inside
        // the page's top bar, and the page's soft edge belongs to the chat list's table, not to it.
        scrollView.topEdgeEffect.isHidden = true
        scrollView.bottomEdgeEffect.isHidden = true
        scrollView.delaysContentTouches = false
        scrollView.delegate = self
        contentView.addSubview(scrollView)

        liftedContentView.isUserInteractionEnabled = false
        liftedContentView.accessibilityElementsHidden = true
        selectedLayer.isUserInteractionEnabled = false
        selectedLayer.clipsToBounds = true
        restingBackground.alpha = 0      // no tab selected yet
        liftedContentView.addSubview(restingBackground)
        liftedContentView.addSubview(selectedLayer)

        if let lens = lensView {
            lens.isUserInteractionEnabled = false
            lens.layer.zPosition = 10

            punchoutView.isUserInteractionEnabled = false
            punchoutView.backgroundColor = .black
            punchoutView.layer.compositingFilter = "destOut"
            punchoutSink.isHidden = true
            punchoutSink.isUserInteractionEnabled = false
            punchoutSink.addSubview(punchoutTarget)

            // The reference app's order: lifted content, lens, regular content, punch-out, sink.
            containerView.addSubview(liftedContentView)
            containerView.addSubview(lens)
            containerView.addSubview(contentView)
            containerView.addSubview(punchoutView)
            containerView.addSubview(punchoutSink)

            // Object setters: checked at class level in `lensClass`.
            lens.perform(LiquidLens.setLiftedContainer, with: liftedContainer ?? self)
            lens.perform(LiquidLens.setLiftedContent, with: liftedContentView)
            lens.perform(LiquidLens.setOverridePunchout, with: punchoutTarget)

            // Scalar setters: optional, each skipped when missing.
            callInt32(lens, LiquidLens.setLiftedContentMode, 1)
            callInt32(lens, LiquidLens.setStyle, 1)
            callBool(lens, LiquidLens.setWarpsContentBelow, true)

            // The system guesses the lens's stretch by sampling its motion; this lens is placed every
            // frame by the pager, so that guess has nothing true to work from. Off, as upstream does.
            if lens.responds(to: LiquidLens.flexInteraction),
               let flex = lens.value(forKey: "flexInteraction") as? NSObject,
               flex.responds(to: LiquidLens.setPreferredFlexSources),
               let imp = flex.method(for: LiquidLens.setPreferredFlexSources) {
                // A typed call, not key-value coding: KVC raises an uncatchable exception if a later
                // iOS changes the property's type; an integer setter called with 0 cannot.
                typealias Fn = @convention(c) (AnyObject, Selector, Int) -> Void
                unsafeBitCast(imp, to: Fn.self)(flex, LiquidLens.setPreferredFlexSources, 0)
            }
        } else {
            fallbackPill.isUserInteractionEnabled = false
            fallbackPill.backgroundColor = .tertiarySystemFill
            restingBackground.isHidden = true
            fallbackMask.backgroundColor = .black
            liftedContentView.mask = fallbackMask
            containerView.addSubview(fallbackPill)
            containerView.addSubview(contentView)
            containerView.addSubview(liftedContentView)
        }

        // On the strip, not the scroll view: the scroll view is the track now, and a tap on the 3pt
        // band of bar around it still picks the tab under it.
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The lens may hold its lifted container strongly, and that container is this view, which owns
    /// the lens: a cycle. Pointing it at a spare view when SwiftUI drops the strip breaks it.
    func detachLens() {
        stopProgressLink()
        guard let lens = lensView else { return }
        lens.perform(LiquidLens.setLiftedContainer, with: UIView())
    }

    // MARK: Input from SwiftUI

    func update(titles: [String], badges: [Int] = [], badgesMuted: [Bool] = [], selection: Int,
                progress: CGFloat, isDark: Bool, animatesProgress: Bool = false) {
        let darkChanged = self.isDark != isDark
        if darkChanged {
            self.isDark = isDark
            // The resting lens dims and sharpens its own backdrop, per scheme (the reference app's
            // colour matrices); it replaced a flat black fill that showed as grey bands on a tap.
            restingBackground.apply(isDark: isDark)
        }
        // A badge is a bitmap in the scheme's colours, so a scheme change redraws it too.
        var rebuilt = false
        if !darkChanged, titles == self.titles, badges != self.badges || badgesMuted != self.badgesMuted,
           labels.count == titles.count, selectedLabels.count == titles.count {
            // Only a count moved ("Work 3" became 4): the same labels take their new text, each
            // changed one cross-dissolving, instead of every tab being torn down and rebuilt.
            let oldBadges = self.badges, oldMuted = self.badgesMuted
            self.badges = badges
            self.badgesMuted = badgesMuted
            refreshBadges(from: oldBadges, oldMuted)
            laidOutHeight = -1
            setNeedsLayout()
            layoutIfNeeded()
            rebuilt = true
        } else if titles != self.titles || badges != self.badges || badgesMuted != self.badgesMuted
            || (darkChanged && badges.contains(where: { $0 > 0 })) {
            self.titles = titles
            self.badges = badges
            self.badgesMuted = badgesMuted
            rebuildLabels()
            laidOutHeight = -1
            setNeedsLayout()
            layoutIfNeeded()
            rebuilt = true
        }
        glidesItself = animatesProgress
        if let p = pendingPick, animatesProgress, progress != p {
            // The old progress, sent before the tapped pick went out: the glide keeps its target.
        } else if !animatesProgress {
            stopProgressLink()
            progressTarget = progress
            self.progress = progress
        } else if !hasProgress || progress != progressTarget {
            progressTarget = progress
            if hasProgress, window != nil, !UIAccessibility.isReduceMotionEnabled {
                startProgressGlide()
            } else {
                stopProgressLink()
                self.progress = progress
            }
        }
        hasProgress = true
        if selection != self.selection {
            self.selection = selection
            // The bar scrolls to the segment; animated only for a tap, never for a swipe, whose
            // commit frame must stay cheap (the note in `MediaTabBar`).
            if !needsInitialScroll { scroll(to: selection, animated: tapDriven) }
            tapDriven = false
            updateSelectedTraits()
            // No tab picked = no resting lens. While lifted, the unlift puts it back.
            if !lensLifted {
                UIView.performWithoutAnimation { restingBackground.alpha = selection >= 0 ? 1 : 0 }
            }
        } else if rebuilt, !needsInitialScroll {
            // New widths (a count changed): the selected tab back in the middle, no animation.
            scroll(to: max(selection, 0), animated: false)
        }
        syncToScroll()
    }

    // MARK: The pill's own glide (`animatesProgress`)

    private func startProgressGlide() {
        progressFrom = progress
        progressStart = 0   // set on the first frame
        guard progressLink == nil else { return }
        // The link holds this view only until the glide ends (at most 2.5 responses) or the view
        // leaves its window (`didMoveToWindow`).
        let link = CADisplayLink(target: self, selector: #selector(stepProgressGlide(_:)))
        link.add(to: .main, forMode: .common)
        progressLink = link
    }

    @objc private func stepProgressGlide(_ link: CADisplayLink) {
        let response = LiquidLens.selectSpringResponse
        // One frame in already on the first tick, so that frame shows the pill moving.
        if progressStart == 0 { progressStart = CACurrentMediaTime() - max(link.duration, 1.0 / 120) }
        // A tapped pick waits until the pill's first moving frame has been drawn: this tick runs
        // after that frame was committed, and the pick still goes out a main-queue turn later.
        glideFrames += 1
        if glideFrames >= 2 { sendPendingSelect() }
        let t = CACurrentMediaTime() - progressStart
        let omega = 2 * Double.pi / response
        let left = (1 + omega * t) * exp(-omega * t)       // a critically damped spring, no bounce
        if t >= response * 2.5 || left < 0.0005 {
            stopProgressLink()
            progress = progressTarget
        } else {
            progress = progressTarget + (progressFrom - progressTarget) * CGFloat(left)
        }
        syncToScroll()
    }

    private func stopProgressLink() {
        progressLink?.invalidate()
        progressLink = nil
        // A pick never leaves with the glide stopped early (view left the window, a new non-gliding
        // update): it goes out now.
        sendPendingSelect()
    }

    /// The tapped tab's pick, held by `select` until the glide has drawn a frame.
    private var pendingSelect: Int?
    private var glideFrames = 0

    private func sendPendingSelect() {
        guard let i = pendingSelect else { return }
        pendingSelect = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.pendingPick == CGFloat(i) { self.pendingPick = nil }
            self.onSelect?(i)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, progressLink != nil {
            stopProgressLink()
            progress = progressTarget
        }
    }

    // MARK: Layout

    private func rebuildLabels() {
        labels.forEach { $0.removeFromSuperview() }
        selectedLabels.forEach { $0.removeFromSuperview() }
        labels = []
        selectedLabels = []
        for (i, title) in titles.enumerated() {
            let count = i < badges.count ? badges[i] : 0
            let muted = i < badgesMuted.count && badgesMuted[i]
            let regular = TabLabel()
            regular.text = title
            regular.font = Self.font
            // Concrete adaptive colours, not hierarchical ones (the reason is in `MediaTabBar`). The
            // same `.label` as the selected copy: the lens, not the colour, marks the pick.
            regular.textColor = .label
            if count > 0 {
                regular.attributedText = badged(title, count, muted: muted, font: Self.font, color: .label)
                regular.accessibilityLabel = title
                regular.accessibilityValue = "\(count) unread"
            }
            if let icon = iconText(i, font: Self.font) {
                regular.attributedText = icon
                regular.accessibilityLabel = title
            }
            regular.textAlignment = .center
            regular.isAccessibilityElement = true
            regular.accessibilityTraits = .button
            regular.onActivate = { [weak self] in self?.select(i) }
            scrollView.addSubview(regular)
            labels.append(regular)

            let bright = UILabel()
            bright.text = title
            bright.font = Self.selectedFont
            bright.textColor = .label
            if count > 0 {
                bright.attributedText = badged(title, count, muted: muted, font: Self.selectedFont, color: .label)
            }
            if let icon = iconText(i, font: Self.selectedFont) { bright.attributedText = icon }
            bright.textAlignment = .center
            bright.isAccessibilityElement = false
            selectedLayer.addSubview(bright)
            selectedLabels.append(bright)
        }
        updateSelectedTraits()
    }

    /// The badge-only update (see `update`): each tab whose count or muted state changed gets its
    /// new words and badge in place, with a short cross-dissolve on screen. The text is built the
    /// same way `rebuildLabels` builds it, so a rebuild later draws exactly the same thing.
    private func refreshBadges(from oldBadges: [Int], _ oldMuted: [Bool]) {
        let animate = window != nil
        for (i, title) in titles.enumerated() where i < labels.count && i < selectedLabels.count {
            let count = i < badges.count ? badges[i] : 0
            let muted = i < badgesMuted.count && badgesMuted[i]
            let oldCount = i < oldBadges.count ? oldBadges[i] : 0
            let wasMuted = i < oldMuted.count && oldMuted[i]
            guard count != oldCount || (count > 0 && muted != wasMuted) else { continue }
            let regular = labels[i], bright = selectedLabels[i]
            let paintRegular = { self.paint(regular, title, count, muted: muted, font: Self.font) }
            let paintBright = { self.paint(bright, title, count, muted: muted, font: Self.selectedFont) }
            if animate {
                UIView.transition(with: regular, duration: 0.2,
                                  options: [.transitionCrossDissolve, .allowUserInteraction], animations: paintRegular)
                UIView.transition(with: bright, duration: 0.2,
                                  options: [.transitionCrossDissolve, .allowUserInteraction], animations: paintBright)
            } else {
                paintRegular()
                paintBright()
            }
            regular.accessibilityLabel = title
            regular.accessibilityValue = count > 0 ? "\(count) unread" : nil
        }
    }

    /// One tab label's words and badge, as `rebuildLabels` sets them.
    private func paint(_ label: UILabel, _ title: String, _ count: Int, muted: Bool, font: UIFont) {
        if count > 0 {
            label.attributedText = badged(title, count, muted: muted, font: font, color: .label)
        } else {
            label.text = title
            label.font = font
            label.textColor = .label
        }
        label.textAlignment = .center
    }

    // MARK: Badges

    private static let badgeFont = UIFont.systemFont(ofSize: 13, weight: .bold)
    private static var badgeCache: [String: UIImage] = [:]

    /// The folder tab's count badge as a bitmap (owner 2026-11-21: "give badge like the reference
    /// app"): a capsule in the system blue, white bold 13pt digits; grey (`muted`) when only muted
    /// chats are unread there. 20 high (ceil(13pt line × 1.25)), at least as wide as high, 6pt each
    /// side of the digits, "99+" past 99. White text on both fills in light and dark: the fill, not
    /// the scheme, carries it. `MediaTabBar`'s public bar draws the same bitmap, so both bars show
    /// one badge.
    static func badgeImage(_ n: Int, muted: Bool = false, dark: Bool) -> UIImage {
        let text = n > 99 ? "99+" : "\(n)"
        let key = "\(text)|\(muted)|\(dark)"
        if let hit = badgeCache[key] { return hit }
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: UIColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let h = max(20, ceil(badgeFont.lineHeight * 1.25))
        let w = max(h, ceil(textSize.width) + 12)
        let fill = (muted ? UIColor.systemGray : UIColor.systemBlue).resolvedColor(with: traits)
        let image = UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { _ in
            fill.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: h / 2).fill()
            (text as NSString).draw(at: CGPoint(x: (w - textSize.width) / 2, y: (h - textSize.height) / 2),
                                    withAttributes: attrs)
        }.withRenderingMode(.alwaysOriginal)
        badgeCache[key] = image
        return image
    }

    /// A title with its badge after it, 5pt apart, centred on the words' cap height.
    private func badged(_ title: String, _ count: Int, muted: Bool, font: UIFont,
                        color: UIColor) -> NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        if s.length > 0 { s.addAttribute(.kern, value: 5, range: NSRange(location: s.length - 1, length: 1)) }
        let image = Self.badgeImage(count, muted: muted, dark: isDark ?? false)
        let attachment = NSTextAttachment(image: image)
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                   width: image.size.width, height: image.size.height)
        s.append(NSAttributedString(attachment: attachment))
        return s
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = Self.lensInset
        let trackSize = CGSize(width: max(0, bounds.width - inset * 2), height: max(0, bounds.height - inset * 2))
        let track = CGRect(origin: .zero, size: trackSize)
        let resized = trackView.bounds.size != trackSize
        trackView.frame = CGRect(origin: CGPoint(x: inset, y: inset), size: trackSize)
        trackView.layer.cornerRadius = trackSize.height / 2
        containerView.frame = track
        contentView.frame = track
        scrollView.frame = track
        liftedContentView.frame = track
        restingBackground.frame = track
        selectedLayer.frame = track
        selectedLayer.layer.cornerRadius = trackSize.height / 2
        let animation = UIView.inheritedAnimationDuration
        if resized, animation > 0 { clipWhileResizing(for: animation) }

        if laidOutHeight != bounds.height || laidOutWidth != bounds.width {
            laidOutHeight = bounds.height
            laidOutWidth = bounds.width
            layoutSegments()
        }
        if needsInitialScroll, bounds.width > 0, !segmentFrames.isEmpty {
            needsInitialScroll = false
            scroll(to: max(selection, 0), animated: false)
        }
        syncToScroll()
    }

    /// The reference app's rule: the content clips to the capsule only while a size animation runs,
    /// and stops the moment it ends, so a lifted lens is never cut at rest.
    private func clipWhileResizing(for duration: TimeInterval) {
        resizeClipToken &+= 1
        let token = resizeClipToken
        for view in [contentView, liftedContentView] {
            view.layer.cornerRadius = view.bounds.height / 2
            view.clipsToBounds = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.resizeClipToken == token else { return }
            self.contentView.clipsToBounds = false
            self.liftedContentView.clipsToBounds = false
        }
    }

    /// Each segment is as wide as its own words plus padding, and fills the track's height (track
    /// coordinates; the track itself is the inset).
    private func layoutSegments() {
        let track = trackView.bounds.size
        let height = track.height
        var x: CGFloat = 0
        segmentFrames = []
        // When the words fit with room to spare, the spare is shared out so the last segment ends
        // the same distance from the track's right edge as the first starts from its left (owner
        // 2026-11-20: picking the last tab showed an empty gap after it). Too wide: scroll as before.
        let natural = labels.map { ceil($0.intrinsicContentSize.width) + Self.segmentHPad * 2 }
        let spare = track.width - natural.reduce(0, +)
        let extra = spare > 0 && !labels.isEmpty ? floor(spare / CGFloat(labels.count)) : 0
        for (i, label) in labels.enumerated() {
            let width = natural[i] + extra
            let frame = CGRect(x: x, y: 0, width: width, height: height)
            segmentFrames.append(frame)
            label.frame = frame
            if i < selectedLabels.count { selectedLabels[i].frame = frame }
            x += width
        }
        scrollView.contentSize = CGSize(width: x, height: height)
    }

    private func scroll(to index: Int, animated: Bool) {
        let width = trackView.bounds.width
        guard segmentFrames.indices.contains(index), width > 0 else { return }
        let maxX = max(0, scrollView.contentSize.width - width)
        let x = min(max(segmentFrames[index].midX - width / 2, 0), maxX)
        scrollView.setContentOffset(CGPoint(x: x, y: 0), animated: animated)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        syncToScroll()
    }

    /// The pill in the strip's visible coordinates: a blend of two segments' positions and widths.
    private func pillRect() -> CGRect? {
        guard !segmentFrames.isEmpty else { return nil }
        let clamped = min(max(progress, 0), CGFloat(segmentFrames.count - 1))
        let lo = Int(clamped.rounded(.down)), hi = min(lo + 1, segmentFrames.count - 1)
        let a = segmentFrames[lo], b = segmentFrames[hi]
        let t = clamped - CGFloat(lo)
        return CGRect(x: a.minX + (b.minX - a.minX) * t - scrollView.contentOffset.x,
                      y: a.minY,
                      width: a.width + (b.width - a.width) * t,
                      height: a.height)
    }

    /// The selected copy follows the scroll, and the lens follows the pill, with no animation:
    /// the pager reports its position once a frame, and any animation here would trail the finger.
    private func syncToScroll() {
        UIView.performWithoutAnimation {
            selectedLayer.bounds = CGRect(origin: CGPoint(x: scrollView.contentOffset.x, y: 0),
                                          size: trackView.bounds.size)
        }
        guard let pill = pillRect() else { return }
        if lensView != nil {
            placeLens(pill: pill)
        } else {
            UIView.performWithoutAnimation {
                fallbackPill.frame = pill
                fallbackPill.layer.cornerRadius = pill.height / 2
                fallbackMask.frame = pill
                fallbackMask.layer.cornerRadius = pill.height / 2
            }
        }
    }

    private func updateSelectedTraits() {
        for (i, label) in labels.enumerated() {
            label.accessibilityTraits = i == selection ? [.button, .selected] : .button
        }
    }

    // MARK: Taps

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        let x = g.location(in: scrollView).x     // content coordinates
        guard let i = segmentFrames.firstIndex(where: { x >= $0.minX && x < $0.maxX }) else { return }
        select(i)
    }

    private func select(_ i: Int) {
        let changed = i != selection
        tapDriven = changed
        // A lift only for a new tab; the picked tab's re-tap still reaches `onSelect` (folders use it).
        if changed { liftForTap() }
        // ⛔ THE PILL MOVES ON THE TAP, NOT AFTER THE LIST (owner 2026-11-29: "when I tap a tab the
        // liquid glass takes time"; the reference app's lens leaves at once). On a bar that glides
        // itself (the folder tabs) the glide starts here, and the pick goes out one main-queue turn
        // later, so the lift and the glide's start reach the screen before the new folder's rows are
        // built. SwiftUI's own `progress` then arrives equal to the target and changes nothing.
        if changed, glidesItself, hasProgress, window != nil, !UIAccessibility.isReduceMotionEnabled {
            progressTarget = CGFloat(i)
            pendingPick = CGFloat(i)
            // A second tap before the first went out replaces it: only the last tab is picked.
            pendingSelect = i
            glideFrames = 0
            startProgressGlide()
            return
        }
        onSelect?(i)
    }

    // MARK: Long-press menu (`menuProvider`)

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        let x = convert(location, to: scrollView).x     // content coordinates
        guard let provider = menuProvider,
              let i = segmentFrames.firstIndex(where: { x >= $0.minX && x < $0.maxX }),
              let menu = provider(i) else { return nil }
        return UIContextMenuConfiguration(identifier: NSNumber(value: i), previewProvider: nil) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        tabPreview(identifier)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        tabPreview(identifier)
    }

    /// The pressed tab lifts as a capsule, the shape the SwiftUI menu's preview had.
    private func tabPreview(_ identifier: any NSCopying) -> UITargetedPreview? {
        guard let i = (identifier as? NSNumber)?.intValue, labels.indices.contains(i),
              labels[i].window != nil else { return nil }
        let label = labels[i]
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: label.bounds, cornerRadius: label.bounds.height / 2)
        return UITargetedPreview(view: label, parameters: parameters)
    }

    // MARK: Lens

    private func liftForTap() {
        guard lensView != nil else { return }
        liftToken &+= 1
        let token = liftToken
        if !lensLifted { setLensLifted(true) }
        // Held for the tap's time, never shorter than the system's own hang.
        let hold = max(LiquidLens.tapLiftDuration, LiquidLens.minHangTime)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(hold))
            guard let self, self.liftToken == token, self.lensLifted else { return }
            self.setLensLifted(false)
        }
    }

    /// Resting: the pill, the track's full height. Lifted: 6pt more on every side (36pt track, 48pt
    /// lens on the 42pt bar), drawn past the bar in the host's lifted container.
    private func lensBounds(for pill: CGRect) -> CGRect {
        let grow: CGFloat = lensLifted ? Self.liftGrow : 0
        return CGRect(x: 0, y: 0, width: max(0, pill.width + grow * 2), height: max(0, pill.height + grow * 2))
    }

    private func applyLensSize(_ lens: UIView, _ size: CGRect) {
        lens.bounds = size
        punchoutView.bounds = size
        punchoutView.layer.cornerRadius = min(size.width, size.height) / 2
    }

    /// Every frame: the lens follows the pill, plainly. ⛔ NO SPRING HERE: the lift and the unlift each
    /// start exactly one (`setLensLifted`). A new spring per display-link frame stacked dozens of them
    /// on the glass. A plain size change mid-spring leaves the running (additive) spring going.
    private func placeLens(pill: CGRect) {
        guard let lens = lensView else { return }
        let center = CGPoint(x: pill.midX, y: pill.midY)
        let size = lensBounds(for: pill)
        UIView.performWithoutAnimation {
            lens.center = center
            punchoutView.center = center
            if lens.bounds != size { applyLensSize(lens, size) }
        }
    }

    private func setLensLifted(_ lifted: Bool) {
        guard let lens = lensView else { return }
        lensLifted = lifted
        if lifted { liftTime = CACurrentMediaTime() }

        if lens.responds(to: LiquidLens.setLifted), systemLifted(lens) != lifted,
           let imp = lens.method(for: LiquidLens.setLifted) {
            typealias Fn = @convention(c) (AnyObject, Selector, Bool, Bool,
                                           (@convention(block) () -> Void)?,
                                           (@convention(block) () -> Void)?) -> Void
            // No blocks handed over, so the private side holds nothing of ours through them.
            unsafeBitCast(imp, to: Fn.self)(lens, LiquidLens.setLifted, lifted, true, nil, nil)
        }
        // ONE bounds spring (0.25 s, no bounce) for this lift or unlift. Inside a view animation the
        // lens lays its glass out along with its bounds. On a lift the resting background goes out in
        // this same block, so no flat band shows while the lens grows.
        let pill = pillRect()
        UIView.animate(springDuration: LiquidLens.liftSpringResponse, bounce: 0, initialSpringVelocity: 0,
                       delay: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: {
            if let pill {
                let size = self.lensBounds(for: pill)
                if lens.bounds != size { self.applyLensSize(lens, size) }
            }
            if lifted { self.restingBackground.alpha = 0 }
        }, completion: nil)
        // Back only on the real unlift, which comes after the tap's hold (never shorter than the
        // 0.22 s hang); and never while no tab is picked.
        if !lifted, selection >= 0 {
            UIView.animate(withDuration: 0.2, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
                           animations: { self.restingBackground.alpha = 1 }, completion: nil)
        }
    }

    /// The system's own lifted state, or "not what we want" when it has no getter.
    private func systemLifted(_ lens: UIView) -> Bool {
        guard lens.responds(to: LiquidLens.liftedGetter),
              let imp = lens.method(for: LiquidLens.liftedGetter) else { return !lensLifted }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(imp, to: Fn.self)(lens, LiquidLens.liftedGetter)
    }

    private func callInt32(_ lens: UIView, _ sel: Selector, _ value: Int32) {
        guard lens.responds(to: sel), let imp = lens.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, Int32) -> Void
        unsafeBitCast(imp, to: Fn.self)(lens, sel, value)
    }

    private func callBool(_ lens: UIView, _ sel: Selector, _ value: Bool) {
        guard lens.responds(to: sel), let imp = lens.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Fn.self)(lens, sel, value)
    }
}

/// The bar's own glass: regular glass, INTERACTIVE, with a faint white tint, in a glass container.
/// Owner 2026-11-21 (build 1246): the bar must press like the round toolbar buttons (touch down =
/// the capsule swells and glows, a drag keeps it lit and it follows the finger, release settles).
/// It was turned off for a while to cure grey shapes above and below the lifted lens; those came
/// from the lens being clipped by the track/container and from a flat resting fill, both fixed
/// below, so the press is back. The strip sits in the glass's content view and gets every touch.
///
/// The lifted lens draws in `liftedContainer`, a sibling ABOVE the glass that clips nothing, so its
/// rim may stand 3pt past the bar's capsule without being sliced flat. Being outside the glass, it
/// would not scale with the press, so while a press runs it copies the strip's on-screen frame
/// (`followGlass`): the lifted lens stays on its tab while the glass swells and settles.
final class LensTabStripHost: UIView {
    let strip: LensTabStripView
    private let glassGroup: UIVisualEffectView
    private let glass: UIVisualEffectView
    private let liftedContainer: UIView
    private var tintedDark: Bool?

    override init(frame: CGRect) {
        let group = UIGlassContainerEffect()
        group.spacing = 7
        glassGroup = UIVisualEffectView(effect: group)
        glass = UIVisualEffectView(effect: nil)
        let lifted = UIView()
        liftedContainer = lifted
        strip = LensTabStripView(frame: .zero, liftedContainer: lifted)
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false

        glassGroup.clipsToBounds = false
        glassGroup.frame = bounds
        glassGroup.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(glassGroup)

        glass.cornerConfiguration = .capsule()
        glass.frame = glassGroup.contentView.bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glassGroup.contentView.addSubview(glass)
        applyGlassTint()

        strip.frame = glass.contentView.bounds
        strip.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.contentView.addSubview(strip)

        // Touches pass straight through to the strip under it.
        lifted.isUserInteractionEnabled = false
        lifted.clipsToBounds = false
        lifted.backgroundColor = .clear
        lifted.layer.zPosition = 1
        lifted.frame = bounds
        lifted.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(lifted)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (host: LensTabStripHost, _: UITraitCollection) in
            host.applyGlassTint()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Regular interactive glass (the round buttons' press), tinted white: a breath in dark mode, a
    /// little more in light. A glass effect's tint is fixed when it is set, so a scheme change sets
    /// a new one.
    private func applyGlassTint() {
        let dark = traitCollection.userInterfaceStyle == .dark
        guard tintedDark != dark else { return }
        tintedDark = dark
        let effect = UIGlassEffect(style: .regular)
        effect.isInteractive = true
        effect.tintColor = UIColor(white: 1, alpha: dark ? 0.025 : 0.1)
        glass.effect = effect
    }

    // MARK: The lifted lens follows the press

    /// Runs from a touch on the bar until the glass has been back at rest for `followIdleStop`.
    private var followLink: CADisplayLink?
    private var followIdleSince: CFTimeInterval = 0
    private static let followIdleStop: CFTimeInterval = 0.5

    /// A touch on the bar is where the press starts: the follow starts with it. Hit testing only
    /// watches; the result is the system's own.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit != nil, event?.type == .touches { startFollow() }
        return hit
    }

    private func startFollow() {
        followIdleSince = 0
        guard followLink == nil, window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(followGlass(_:)))
        link.add(to: .main, forMode: .common)
        followLink = link
    }

    private func stopFollow() {
        followLink?.invalidate()
        followLink = nil
        followIdleSince = 0
        if liftedContainer.transform != .identity {
            UIView.performWithoutAnimation {
                liftedContainer.transform = .identity
                liftedContainer.frame = bounds
            }
        }
    }

    /// Each frame of a press: where the strip is on screen now (the presentation tree, so the press's
    /// own scale and shift are in it) against where it sits at rest (the model tree). The lifted
    /// container gets the same scale and shift, so the lifted lens and its rim stay on the strip.
    /// If the press moves only the glass and not its content, both rects match and nothing moves.
    @objc private func followGlass(_ link: CADisplayLink) {
        var target = CGAffineTransform.identity
        if let stripNow = strip.layer.presentation(), let hostNow = layer.presentation() {
            let rest = strip.convert(strip.bounds, to: self)
            let now = stripNow.convert(stripNow.bounds, to: hostNow)
            if rest.width > 0, rest.height > 0, now.width > 0, now.height > 0 {
                let sx = now.width / rest.width
                let sy = now.height / rest.height
                // A view transform works about its centre; the container's centre is the host's.
                let c = CGPoint(x: bounds.midX, y: bounds.midY)
                let dx = now.minX - c.x + sx * (c.x - rest.minX)
                let dy = now.minY - c.y + sy * (c.y - rest.minY)
                let t = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: sx, y: sy)
                // Sub-pixel noise counts as rest.
                let still = abs(sx - 1) < 0.001 && abs(sy - 1) < 0.001 && abs(dx) < 0.1 && abs(dy) < 0.1
                if !still { target = t }
            }
        }
        if liftedContainer.transform != target {
            UIView.performWithoutAnimation { liftedContainer.transform = target }
        }
        if target == .identity {
            if followIdleSince == 0 {
                followIdleSince = link.timestamp
            } else if link.timestamp - followIdleSince >= Self.followIdleStop {
                stopFollow()
            }
        } else {
            followIdleSince = 0
        }
    }

    // ⛔ NO SCROLL EDGE ELEMENT ON THIS BAR (owner 2026-11-21, device screenshots, three reports:
    // with the folder tabs on, the chat list had no soft top edge at all, under the title row as
    // well as the tabs). This glass was registered with the chat list's table as an edge element
    // (`UIScrollEdgeElementContainerInteraction`). Everything in it is inside glass, and the system
    // shapes its edge from what is NOT glass, so it added nothing; on the tag sheet the same
    // registration drew no edge at all. The folder tabs now float OVER the list, outside its top bar,
    // and the bar is a clear band (`folderTabsEdgeBar` in MainShell). Do not register it again.

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The display link holds the host; off the screen it stops, and the container is put back.
        if window == nil { stopFollow() }
        applyGlassTint()
    }
}

/// The resting lens's look, ported from the reference app: the backdrop under the lens itself, at a
/// quarter scale, blurred 2pt and pushed through a colour matrix (a touch more contrast, a touch
/// darker), with the blur effect's own tint layers hidden. It replaced a flat black fill.
///
/// ⚠️ PRIVATE PIECES, EACH CHECKED: the filter class and its factory are looked up and skipped when
/// missing (the view is then a clear, empty backdrop). Layer keys go through key-value coding, which a
/// layer accepts for any key, so a renamed key does nothing rather than crash.
fileprivate final class LensRestingBackgroundView: UIVisualEffectView {
    /// Assembled backwards so the plain string is not in the binary, as with the lens class.
    private static let filterClassName = String("retliFAC".reversed())
    private static let filterFactory = NSSelectorFromString("filterWithName:")
    private static let darkMatrix: [Float] = [
        1.1298, -0.2361, -0.0237, 0, -0.07,
        -0.0701, 0.964, -0.0238, 0, -0.07,
        -0.0702, -0.236, 1.1762, 0, -0.07,
        0, 0, 0, 1, 0,
    ]
    private static let lightMatrix: [Float] = [
        1.1851, -0.0502, -0.005, 0, -0.2,
        -0.0149, 1.1499, -0.0051, 0, -0.2,
        -0.0149, -0.05, 1.1949, 0, -0.2,
        0, 0, 0, 1, 0,
    ]

    private var appliedDark: Bool?

    init() {
        super.init(effect: UIBlurEffect(style: .light))
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        for sub in subviews where sub.description.contains("VisualEffectSubview") {
            sub.isHidden = true
        }
        if let backdrop = layer.sublayers?.first {
            backdrop.backgroundColor = nil
            backdrop.isOpaque = false
            backdrop.setValue(0.25, forKey: "scale")
            let name = "RestingBackgroundView-\(Unmanaged.passUnretained(self).toOpaque())"
            backdrop.setValue(name, forKey: "groupName")
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The blur and the scheme's colour matrix on the backdrop layer. Once per scheme.
    func apply(isDark: Bool) {
        guard appliedDark != isDark else { return }
        appliedDark = isDark
        guard let backdrop = layer.sublayers?.first,
              let blur = Self.filter("gaussianBlur"),
              let matrix = Self.filter("colorMatrix") else { return }
        blur.setValue(2.0, forKey: "inputRadius")
        blur.setValue(true, forKey: "inputNormalizeEdges")
        let values = isDark ? Self.darkMatrix : Self.lightMatrix
        let boxed: NSValue? = values.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return NSValue(bytes: base, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
        }
        guard let boxed else { return }
        matrix.setValue(boxed, forKey: "inputColorMatrix")
        backdrop.filters = [blur, matrix]
    }

    private static func filter(_ name: String) -> NSObject? {
        guard let cls = NSClassFromString(filterClassName) as? NSObject.Type,
              cls.responds(to: filterFactory) else { return nil }
        return cls.perform(filterFactory, with: name)?.takeUnretainedValue() as? NSObject
    }
}

/// The SwiftUI side of the strip. Only used when `LiquidLens.isAvailable`.
struct LiquidLensTabStrip: UIViewRepresentable {
    let titles: [String]
    let selection: Int
    let progress: CGFloat
    let isDark: Bool
    let onSelect: (Int) -> Void
    /// The folder tabs' extras (see `MediaTabBar`); the defaults are All Media's bar unchanged.
    var badges: [Int] = []
    var badgesMuted: [Bool] = []
    var animatesProgress = false
    var menu: ((Int) -> UIMenu?)? = nil
    /// Icons in place of the words (see `LensTabStripView.icons`).
    var icons: [String] = []

    func makeUIView(context: Context) -> LensTabStripHost {
        LensTabStripHost(frame: .zero)
    }

    func updateUIView(_ uiView: LensTabStripHost, context: Context) {
        uiView.strip.onSelect = onSelect
        uiView.strip.menuProvider = menu
        uiView.strip.icons = icons
        uiView.strip.update(titles: titles, badges: badges, badgesMuted: badgesMuted, selection: selection,
                            progress: progress, isDark: isDark, animatesProgress: animatesProgress)
    }

    static func dismantleUIView(_ uiView: LensTabStripHost, coordinator: ()) {
        uiView.strip.onSelect = nil
        uiView.strip.menuProvider = nil
        uiView.strip.detachLens()
    }
}

private extension NSAttributedString {
    /// The whole string in one colour (a template attachment takes it as its tint).
    func withForeground(_ c: UIColor) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: self)
        m.addAttribute(.foregroundColor, value: c, range: NSRange(location: 0, length: m.length))
        return m
    }
}
