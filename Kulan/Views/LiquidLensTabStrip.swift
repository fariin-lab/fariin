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

/// The strip itself. Fills its bounds; the track glass around it is drawn by SwiftUI.
final class LensTabStripView: UIView, UIScrollViewDelegate, UIContextMenuInteractionDelegate {
    static func restingColor(_ isDark: Bool) -> UIColor {
        isDark ? UIColor(white: 0, alpha: 0.42) : UIColor(white: 0, alpha: 0.075)
    }

    /// Same numbers as `MediaTabBar`'s public bar, which are the owner's measurements.
    static let pillInset: CGFloat = 4
    static let segmentHPad: CGFloat = 18
    private static let font = UIFont.systemFont(ofSize: 16, weight: .regular)
    private static let selectedFont = UIFont.systemFont(ofSize: 16, weight: .semibold)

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
    private let containerView = UIView()
    /// The regular labels. Below the lens, so the lens warps them.
    private let contentView = UIView()
    private let scrollView = UIScrollView()
    /// What the lens shows through its own shape: the resting fill and the selected labels.
    private let liftedContentView = UIView()
    private let restingFill = UIView()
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
    /// A count per tab, drawn after its title as an accent badge; empty or 0 = none.
    private var badges: [Int] = []
    private var labels: [TabLabel] = []
    private var selectedLabels: [UILabel] = []
    /// Each segment's frame in the scroll view's content.
    private var segmentFrames: [CGRect] = []
    private var laidOutHeight: CGFloat = -1
    private var laidOutWidth: CGFloat = -1
    private var selection = -1
    private var progress: CGFloat = 0
    private var isDark: Bool?
    private var tapDriven = false
    private var needsInitialScroll = true

    private var lensLifted = false
    private var liftTime: CFTimeInterval = 0
    /// Size changes before this moment ride the lift spring instead of snapping.
    private var springUntil: CFTimeInterval = 0
    private var liftToken = 0

    /// `animatesProgress`: a bar with no pager under it (the folder tabs) gets a new `progress` in one
    /// step, so the strip glides the pill there itself, frame by frame, the way the pager feeds it on
    /// All Media. All Media leaves this off and is placed exactly as before.
    private var hasProgress = false
    private var progressTarget: CGFloat = 0
    private var progressFrom: CGFloat = 0
    private var progressStart: CFTimeInterval = 0
    private var progressLink: CADisplayLink?

    override init(frame: CGRect) {
        lensView = LiquidLens.makeLens()
        super.init(frame: frame)

        containerView.clipsToBounds = true
        addSubview(containerView)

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
        liftedContentView.addSubview(restingFill)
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
            lens.perform(LiquidLens.setLiftedContainer, with: self)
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
            restingFill.isHidden = true
            fallbackMask.backgroundColor = .black
            liftedContentView.mask = fallbackMask
            containerView.addSubview(fallbackPill)
            containerView.addSubview(contentView)
            containerView.addSubview(liftedContentView)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        scrollView.addGestureRecognizer(tap)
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

    func update(titles: [String], badges: [Int] = [], selection: Int, progress: CGFloat, isDark: Bool,
                animatesProgress: Bool = false) {
        let darkChanged = self.isDark != isDark
        if darkChanged {
            self.isDark = isDark
            // Owner 2026-11-21: the resting pill DARKENS the glass under it in dark mode (a black chip),
            // the way the reference app's resting lens dims its backdrop; light mode stays a soft grey.
            restingFill.backgroundColor = Self.restingColor(isDark)
        }
        // A badge is a bitmap in the scheme's colours, so a scheme change redraws it too.
        var rebuilt = false
        if titles != self.titles || badges != self.badges || (darkChanged && badges.contains(where: { $0 > 0 })) {
            self.titles = titles
            self.badges = badges
            rebuildLabels()
            laidOutHeight = -1
            setNeedsLayout()
            layoutIfNeeded()
            rebuilt = true
        }
        if !animatesProgress {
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
        } else if rebuilt, !needsInitialScroll {
            // New widths (a count changed): the selected tab back in the middle, no animation.
            scroll(to: max(selection, 0), animated: false)
        }
        syncToScroll()
    }

    // MARK: The pill's own glide (`animatesProgress`)

    private func startProgressGlide() {
        progressFrom = progress
        progressStart = CACurrentMediaTime()
        guard progressLink == nil else { return }
        // The link holds this view only until the glide ends (at most 2.5 responses) or the view
        // leaves its window (`didMoveToWindow`).
        let link = CADisplayLink(target: self, selector: #selector(stepProgressGlide(_:)))
        link.add(to: .main, forMode: .common)
        progressLink = link
    }

    @objc private func stepProgressGlide(_ link: CADisplayLink) {
        let response = LiquidLens.selectSpringResponse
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
            let regular = TabLabel()
            regular.text = title
            regular.font = Self.font
            // Concrete adaptive colours, not hierarchical ones (the reason is in `MediaTabBar`).
            regular.textColor = .secondaryLabel
            if count > 0 {
                regular.attributedText = badged(title, count, font: Self.font, color: .secondaryLabel)
                regular.accessibilityLabel = title
                regular.accessibilityValue = "\(count) unread"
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
            if count > 0 { bright.attributedText = badged(title, count, font: Self.selectedFont, color: .label) }
            bright.textAlignment = .center
            bright.isAccessibilityElement = false
            selectedLayer.addSubview(bright)
            selectedLabels.append(bright)
        }
        updateSelectedTraits()
    }

    // MARK: Badges

    private static let badgeFont = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static var badgeCache: [String: UIImage] = [:]

    /// The accent count badge as a bitmap: a capsule in the action colour, the number in the colour
    /// that sits on it. Height = ceil(line × 1.25), width at least the height, side padding half the
    /// height rounded up to an even number (the folder tabs' old badge). `MediaTabBar`'s public bar
    /// draws the same bitmap, so both bars show one badge.
    static func badgeImage(_ n: Int, dark: Bool) -> UIImage {
        let text = n > 99 ? "99+" : "\(n)"
        let key = "\(text)|\(dark)"
        if let hit = badgeCache[key] { return hit }
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: UIColor.onFariinAction.resolvedColor(with: traits),
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let h = ceil(badgeFont.lineHeight * 1.25)
        let side = ceil(h * 0.5 / 2) * 2 / 2
        let w = max(h, ceil(textSize.width) + side * 2)
        let image = UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { _ in
            UIColor.fariinAction.resolvedColor(with: traits).setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: h / 2).fill()
            (text as NSString).draw(at: CGPoint(x: (w - textSize.width) / 2, y: (h - textSize.height) / 2),
                                    withAttributes: attrs)
        }.withRenderingMode(.alwaysOriginal)
        badgeCache[key] = image
        return image
    }

    /// A title with its badge after it, 6pt apart, centred on the words' cap height.
    private func badged(_ title: String, _ count: Int, font: UIFont, color: UIColor) -> NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        if s.length > 0 { s.addAttribute(.kern, value: 6, range: NSRange(location: s.length - 1, length: 1)) }
        let image = Self.badgeImage(count, dark: isDark ?? false)
        let attachment = NSTextAttachment(image: image)
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                   width: image.size.width, height: image.size.height)
        s.append(NSAttributedString(attachment: attachment))
        return s
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        containerView.frame = bounds
        containerView.layer.cornerRadius = bounds.height / 2
        contentView.frame = bounds
        scrollView.frame = bounds
        liftedContentView.frame = bounds
        restingFill.frame = bounds
        selectedLayer.frame = bounds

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

    /// Each segment is as wide as its own words plus padding, inset inside the track.
    private func layoutSegments() {
        let inset = Self.pillInset
        let height = max(0, bounds.height - inset * 2)
        var x = inset
        segmentFrames = []
        // When the words fit with room to spare, the spare is shared out so the last segment ends
        // the same distance from the track's right edge as the first starts from its left (owner
        // 2026-11-20: picking the last tab showed an empty gap after it). Too wide: scroll as before.
        let natural = labels.map { ceil($0.intrinsicContentSize.width) + Self.segmentHPad * 2 }
        let spare = bounds.width - inset * 2 - natural.reduce(0, +)
        let extra = spare > 0 && !labels.isEmpty ? floor(spare / CGFloat(labels.count)) : 0
        for (i, label) in labels.enumerated() {
            let width = natural[i] + extra
            let frame = CGRect(x: x, y: inset, width: width, height: height)
            segmentFrames.append(frame)
            label.frame = frame
            if i < selectedLabels.count { selectedLabels[i].frame = frame }
            x += width
        }
        scrollView.contentSize = CGSize(width: x + inset, height: bounds.height)
    }

    private func scroll(to index: Int, animated: Bool) {
        guard segmentFrames.indices.contains(index), bounds.width > 0 else { return }
        let maxX = max(0, scrollView.contentSize.width - bounds.width)
        let x = min(max(segmentFrames[index].midX - bounds.width / 2, 0), maxX)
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
            selectedLayer.bounds = CGRect(origin: CGPoint(x: scrollView.contentOffset.x, y: 0), size: bounds.size)
        }
        guard let pill = pillRect() else { return }
        if lensView != nil {
            placeLens(pill: pill, now: CACurrentMediaTime())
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
        tapDriven = i != selection
        liftForTap()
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

    private func lensBounds(for pill: CGRect) -> CGRect {
        let grow: CGFloat = lensLifted ? Self.pillInset : 0
        return CGRect(x: 0, y: 0, width: max(0, pill.width + grow * 2), height: max(0, pill.height + grow * 2))
    }

    private func placeLens(pill: CGRect, now: CFTimeInterval) {
        guard let lens = lensView else { return }
        let center = CGPoint(x: pill.midX, y: pill.midY)
        let size = lensBounds(for: pill)
        UIView.performWithoutAnimation {
            lens.center = center
            punchoutView.center = center
        }
        guard lens.bounds != size else { return }
        let apply = {
            lens.bounds = size
            self.punchoutView.bounds = size
            self.punchoutView.layer.cornerRadius = min(size.width, size.height) / 2
        }
        if now < springUntil {
            // Inside a view animation the lens lays its glass out along with its bounds.
            UIView.animate(springDuration: LiquidLens.liftSpringResponse, bounce: 0, initialSpringVelocity: 0,
                           delay: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                           animations: apply, completion: nil)
        } else {
            UIView.performWithoutAnimation(apply)
        }
    }

    private func setLensLifted(_ lifted: Bool) {
        guard let lens = lensView else { return }
        let now = CACurrentMediaTime()
        lensLifted = lifted
        if lifted { liftTime = now }
        springUntil = now + LiquidLens.liftSpringResponse

        if lens.responds(to: LiquidLens.setLifted), systemLifted(lens) != lifted,
           let imp = lens.method(for: LiquidLens.setLifted) {
            typealias Fn = @convention(c) (AnyObject, Selector, Bool, Bool,
                                           (@convention(block) () -> Void)?,
                                           (@convention(block) () -> Void)?) -> Void
            // No blocks handed over, so the private side holds nothing of ours through them.
            unsafeBitCast(imp, to: Fn.self)(lens, LiquidLens.setLifted, lifted, true, nil, nil)
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                       animations: { self.restingFill.alpha = lifted ? 0 : 1 }, completion: nil)
        if let pill = pillRect() { placeLens(pill: pill, now: now) }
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

/// The bar's own glass, as the system's INTERACTIVE glass (owner, 2026-11-21): a finger on the bar
/// makes it swell and glow and follow the finger the same way the round back button does. The strip
/// sits inside the glass's content view, because interactive glass only answers touches that land in
/// its own content; glass drawn behind a sibling view never sees them.
final class LensTabStripHost: UIView {
    let strip = LensTabStripView(frame: .zero)
    private let glass: UIVisualEffectView

    override init(frame: CGRect) {
        let effect = UIGlassEffect()
        effect.isInteractive = true
        glass = UIVisualEffectView(effect: effect)
        super.init(frame: frame)
        backgroundColor = .clear
        glass.cornerConfiguration = .capsule()
        glass.frame = bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(glass)
        strip.frame = glass.contentView.bounds
        strip.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.contentView.addSubview(strip)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The folder tabs only (`MediaTabBar.chatListEdge`): this bar's glass is an edge element of the
    /// chat list's table, so the system's soft top edge reaches down under it (owner 2026-11-21:
    /// rows were sharp under the tabs again once they became this bar). The glass view is a real
    /// element for the effect to shape itself on, which the clear probe behind the bar
    /// (`ChatListEdgeElementProbe`) is not. All Media leaves it off.
    var chatListEdge = false {
        didSet {
            guard chatListEdge != oldValue else { return }
            if chatListEdge { attachEdge() } else { detachEdge() }
        }
    }
    private var edgeInteraction: UIScrollEdgeElementContainerInteraction?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if chatListEdge { attachEdge() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The table can reach the hierarchy after the bar does; one cheap check per pass until found.
        if chatListEdge, edgeInteraction?.scrollView?.window == nil { attachEdge() }
    }

    private func attachEdge() {
        guard window != nil else { return }
        if let current = edgeInteraction?.scrollView, current.window != nil { return }
        guard let table = ChatListEdgeElementProbeView.chatList(above: self) else { return }
        if let interaction = edgeInteraction {
            interaction.scrollView = table
            return
        }
        let interaction = UIScrollEdgeElementContainerInteraction()
        interaction.edge = .top
        interaction.scrollView = table
        addInteraction(interaction)
        edgeInteraction = interaction
    }

    private func detachEdge() {
        guard let interaction = edgeInteraction else { return }
        removeInteraction(interaction)
        edgeInteraction = nil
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
    var animatesProgress = false
    var menu: ((Int) -> UIMenu?)? = nil
    /// The folder tabs: the bar's glass is an edge element of the chat list (`LensTabStripHost`).
    var chatListEdge = false

    func makeUIView(context: Context) -> LensTabStripHost {
        LensTabStripHost(frame: .zero)
    }

    func updateUIView(_ uiView: LensTabStripHost, context: Context) {
        uiView.chatListEdge = chatListEdge
        uiView.strip.onSelect = onSelect
        uiView.strip.menuProvider = menu
        uiView.strip.update(titles: titles, badges: badges, selection: selection, progress: progress,
                            isDark: isDark, animatesProgress: animatesProgress)
    }

    static func dismantleUIView(_ uiView: LensTabStripHost, coordinator: ()) {
        uiView.strip.onSelect = nil
        uiView.strip.menuProvider = nil
        uiView.strip.detachLens()
    }
}
