import SwiftUI
import UIKit

/// ⛔ OUR OWN HEADER BAND, FOR PAGES WHERE THE SYSTEM SOFT EDGE NEVER SHOWED — owner 2026-11-21,
/// build 1251: the chat list (title row + folder tabs) and the Tag Search sheet (title + tabs) both
/// had content running fully sharp under the header after three tries at the system edge. This is
/// the chat's proven header blur (`ChatHeaderBlurView`: a progressive blur under the page colour or
/// the chat's wallpaper, eased out over its bottom `edgeSize`) with a fade in and out: shown only
/// while the content under it is scrolled past its top, clear at rest. Takes no touches.
///
/// Lay it from the top of the screen (or sheet) to a little below the header, above the content
/// and behind the header's controls. Turn the system top edge off on the same scroll view so the
/// two never stack.
final class HeaderBlurBandView: UIView {
    private let blur = ChatHeaderBlurView()
    /// What the band was last told to be (the fade may still be running).
    private(set) var shown = false
    /// The chat whose wallpaper the page shows behind it; "" = the plain page colour.
    private var cid = ""
    /// The box the page's background fills, so a wallpaper copy lines up with it. Zero = the
    /// window's size.
    private var pictureSize: CGSize = .zero

    /// How far up from the bottom the fade starts.
    var edgeSize: CGFloat {
        get { blur.edgeSize }
        set { blur.edgeSize = newValue }
    }
    /// False: the progressive blur only, for a page that lays its own tint over it.
    var tinted: Bool {
        get { blur.showsTint }
        set { blur.showsTint = newValue }
    }
    /// The page colour's strength over the blur (no wallpaper); nil = the chat header's 0.85.
    var plainAlpha: CGFloat? {
        get { blur.plainAlpha }
        set { blur.plainAlpha = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        alpha = 0
        isHidden = true
        blur.frame = bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // The soft curve, flat at both ends, so the band's bottom shows no line (owner 2026-11-22).
        blur.softFade = true
        addSubview(blur)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Cheap to call on every update: the blur redraws only when the chat, the size, the mode or
    /// the wallpaper actually changed.
    func configure(cid: String, pictureSize: CGSize) {
        self.cid = cid
        self.pictureSize = pictureSize
        refresh()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refresh()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refresh()
    }

    private func refresh() {
        let size: CGSize
        if pictureSize.width > 1, pictureSize.height > 1 {
            size = pictureSize
        } else {
            size = window?.bounds.size ?? bounds.size
        }
        blur.update(cid: cid, screenSize: size)
    }

    /// Fades the band in or out (0.15 s), only when the answer changes.
    func setShown(_ on: Bool, animated: Bool) {
        guard on != shown else { return }
        shown = on
        guard animated, window != nil else {
            layer.removeAllAnimations()
            alpha = on ? 1 : 0
            isHidden = !on
            return
        }
        if on { isHidden = false }
        UIView.animate(withDuration: 0.15, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = on ? 1 : 0
        } completion: { _ in
            // A fade-out that was overtaken by a fade-in leaves the band up.
            if !self.shown { self.isHidden = true }
        }
    }
}

/// `HeaderBlurBandView` for a SwiftUI page. Give it its frame (top of the sheet to a little below
/// the header) and say when the content under it is scrolled.
struct HeaderBlurBand: UIViewRepresentable {
    var shown: Bool
    /// The chat whose wallpaper is behind the page; "" = the plain page colour.
    var cid: String = ""
    /// The box the page's wallpaper fills (see `HeaderBlurBandView`); zero = the window's size.
    var pictureSize: CGSize = .zero
    var edgeSize: CGFloat = 64
    /// False: the blur only; the page lays its own tint over it (see `fadeMask`).
    var tinted: Bool = true

    func makeUIView(context: Context) -> HeaderBlurBandView { HeaderBlurBandView() }

    func updateUIView(_ view: HeaderBlurBandView, context: Context) {
        view.edgeSize = edgeSize
        view.tinted = tinted
        view.configure(cid: cid, pictureSize: pictureSize)
        view.setShown(shown, animated: true)
    }

    /// The band's soft bottom as a SwiftUI mask, for a tint the page draws itself: solid, then the
    /// last `edge` points ease to nothing on `HeaderSoftFade`'s curve, the same as the blur's.
    static func fadeMask(height: CGFloat, edge: CGFloat) -> LinearGradient {
        let e = min(edge, height)
        let start = height > 0 ? Double(max(0, (height - e) / height)) : 0
        let stops: [Gradient.Stop] = zip(HeaderSoftFade.locations, HeaderSoftFade.alphas).map { l, a in
            Gradient.Stop(color: Color.black.opacity(Double(a)), location: CGFloat(start + (1 - start) * l))
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

/// The header bands' fade curve: smootherstep from solid to clear, 33 stops. Flat at the top, so the
/// fade has no visible start, and flat at the bottom, so it has no visible end.
enum HeaderSoftFade {
    static let locations: [Double] = (0...32).map { Double($0) / 32 }
    static let alphas: [CGFloat] = HeaderSoftFade.locations.map { (t: Double) -> CGFloat in
        let eased: Double = t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
        return CGFloat(1.0 - eased)
    }
}
