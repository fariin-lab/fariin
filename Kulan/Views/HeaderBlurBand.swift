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

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        alpha = 0
        isHidden = true
        blur.frame = bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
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
    var edgeSize: CGFloat = 40

    func makeUIView(context: Context) -> HeaderBlurBandView { HeaderBlurBandView() }

    func updateUIView(_ view: HeaderBlurBandView, context: Context) {
        view.edgeSize = edgeSize
        view.configure(cid: cid, pictureSize: pictureSize)
        view.setShown(shown, animated: true)
    }
}
