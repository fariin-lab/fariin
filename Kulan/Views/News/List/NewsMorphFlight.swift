import CoreImage
import UIKit

// THE MODE MORPH'S FLIGHT (newsfeed SPEC 8.5 "full flight", ANIMATIONS 2.5-2.21, stage 5).
//
// The list swaps every row to the other mode in one pass (the controller), then this file makes the
// change travel: each row slides from where it was to where it lands, the shared pieces (avatar,
// name, time, views, text, the first picture and its video label) fly between their two places as
// pictures of themselves, the parts that only one mode has fade (and blur) out or in. Numbers:
//   • the pass: the system spring, exactly 0.5 s (NewsMotion.systemSpring*);
//   • the blur: min(pass, 0.45) = 0.45 s, easeInEaseOut, 0 to 8 pt (here a crossfade with a blurred
//     copy: iOS has no public per-view blur filter);
//   • the thumbnail into gallery photo 1: its alpha keyframes [1, 1, 0] at [0, 0.55, 1] over the pass;
//     the video label's [1, 1, 0] at [0, 0.97, 1];
//   • corners 10 (thumbnail) <-> 16 (gallery photo); avatar 16 <-> 46, both round.
// Rows of No Screenshots channels never become pictures: they only slide and fade (the crossfade
// fallback), so nothing protected is ever drawn outside the secure canvas.

/// The pieces a row shares between its two modes.
enum NewsMorphPart: CaseIterable {
    case avatar, name, age, views, text, picture, video
}

/// A post row that can take part in the morph (both row kinds).
@MainActor protocol NewsMorphRow: NewsSwipeRow {
    /// The views one piece is drawn with in this row (empty when the row does not show it).
    func morphViews(_ part: NewsMorphPart) -> [UIView]
    /// The picture the row's first media shows now (nil before it loaded).
    var morphPictureImage: UIImage? { get }
    /// False when the gallery is scrolled away from its first photo (no flight then).
    var morphGalleryAtRest: Bool { get }
    /// Back to the plain row: every piece shown, no cover, no clip.
    func endMorph()
}

/// One piece of an old row: where it was (content coordinates of the NEW layout) and its pictures.
struct NewsMorphPiece {
    var frame: CGRect
    var images: [(image: UIImage?, frame: CGRect)]
}

/// A row as it looked before the change.
struct NewsMorphOldRow {
    /// The row's drawing (`motionView`) in content coordinates, a swipe's offset included.
    var root: CGRect
    var pieces: [NewsMorphPart: NewsMorphPiece]
    var pictureImage: UIImage?
    var galleryAtRest: Bool
    var avatarImage: UIImage?
    /// The row without its shared pieces, sharp and blurred.
    var leaving: UIImage?
    var leavingBlur: UIImage?

    func shifted(_ dy: CGFloat) -> NewsMorphOldRow {
        guard dy != 0 else { return self }
        var o = self
        o.root = root.offsetBy(dx: 0, dy: dy)
        for (k, p) in pieces {
            o.pieces[k] = NewsMorphPiece(frame: p.frame.offsetBy(dx: 0, dy: dy),
                                         images: p.images.map { (image: $0.image, frame: $0.frame.offsetBy(dx: 0, dy: dy)) })
        }
        return o
    }
}

// MARK: - Pictures

@MainActor enum NewsMorphRender {
    /// The blurred cover a row carries while it arrives.
    static let coverTag = 0x4E_4D_46
    /// Tags every view a mode change adds over the list (the crossfade picture, the flight's overlay):
    /// one still there with no change running is a leftover, and the list removes it.
    static let overlayTag = 0x4E_4D_4F
    /// ANIMATIONS 2.13: leaving parts blur 0 to 8 pt, arriving parts 8 to 0.
    static let blurRadius: CGFloat = 8
    /// min(pass, 0.45) at the 0.5 s pass.
    static let blurDuration: TimeInterval = 0.45

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The view's own drawing with its subviews (hidden and alpha-0 ones left out), at `scale`
    /// (0 = the screen's).
    static func image(of view: UIView, scale: CGFloat = 0) -> UIImage? {
        let b = view.bounds
        guard b.width >= 1, b.height >= 1, b.width * b.height < 4_000_000 else { return nil }
        let format = UIGraphicsImageRendererFormat.preferred()
        if scale > 0 { format.scale = scale }
        format.opaque = false
        return UIGraphicsImageRenderer(bounds: b, format: format).image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
    }

    /// `image` blurred by `radius` points.
    static func blurred(_ image: UIImage?, radius: CGFloat = blurRadius) -> UIImage? {
        guard let image, let cg = image.cgImage, let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        let input = CIImage(cgImage: cg)
        filter.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(radius * image.scale, forKey: kCIInputRadiusKey)
        guard let out = filter.outputImage?.cropped(to: input.extent),
              let res = context.createCGImage(out, from: input.extent) else { return nil }
        return UIImage(cgImage: res, scale: image.scale, orientation: .up)
    }

    /// A blurred picture of `view` (drawn small first: a blur needs no detail).
    static func blurredImage(of view: UIView) -> UIImage? {
        blurred(image(of: view, scale: 1))
    }

    /// Undo everything a flight did to a row's drawing.
    static func reset(root: UIView, pieces: [UIView]) {
        root.mask = nil
        root.viewWithTag(coverTag)?.removeFromSuperview()
        for v in pieces where v.alpha != 1 { v.alpha = 1 }
    }

    /// `view`'s frame in the collection view's content coordinates (`cell.frame` is in them).
    static func frame(of view: UIView, in cell: UIView) -> CGRect {
        view.convert(view.bounds, to: cell).offsetBy(dx: cell.frame.minX, dy: cell.frame.minY)
    }

    static func union(_ frames: [CGRect]) -> CGRect {
        frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
    }
}

// MARK: - Capture (before the change)

@MainActor enum NewsMorphCapture {
    /// A row on screen before the change: its pieces as pictures, and the rest of it (sharp and
    /// blurred) without them. The row is left exactly as it was.
    static func old(_ row: NewsMorphRow, cell: UICollectionViewCell) -> NewsMorphOldRow {
        let root = row.motionView
        var pieces: [NewsMorphPart: NewsMorphPiece] = [:]
        var hidden: [UIView] = []
        for part in NewsMorphPart.allCases {
            let views = row.morphViews(part).filter {
                !$0.isHidden && $0.alpha > 0.01 && $0.bounds.width >= 1 && $0.bounds.height >= 1
            }
            guard !views.isEmpty else { continue }
            var images: [(image: UIImage?, frame: CGRect)] = []
            for v in views {
                // Avatar and picture fly as their image (scaled, clipped); the rest as drawn.
                let img: UIImage? = (part == .avatar || part == .picture) ? nil : NewsMorphRender.image(of: v)
                images.append((image: img, frame: NewsMorphRender.frame(of: v, in: cell)))
            }
            pieces[part] = NewsMorphPiece(frame: NewsMorphRender.union(images.map { $0.frame }), images: images)
            hidden.append(contentsOf: views)
        }
        let saved = hidden.map { $0.alpha }
        for v in hidden { v.alpha = 0 }
        // At most 2x: a tall expanded row is a big picture, and it only fades.
        let leaving = NewsMorphRender.image(of: root, scale: min(2, max(1, root.traitCollection.displayScale)))
        let leavingBlur = NewsMorphRender.blurredImage(of: root)
        for (v, a) in zip(hidden, saved) { v.alpha = a }
        return NewsMorphOldRow(
            root: NewsMorphRender.frame(of: root, in: cell),
            pieces: pieces,
            pictureImage: row.morphPictureImage,
            galleryAtRest: row.morphGalleryAtRest,
            avatarImage: (row.morphViews(.avatar).first as? UIImageView)?.image,
            leaving: leaving,
            leavingBlur: leavingBlur)
    }
}

// MARK: - The flight

@MainActor final class NewsMorphFlight {
    /// Above the rows, in the collection view's content coordinates (it scrolls and pinches with them).
    let overlay = UIView()
    /// Stand-in rows (the raised preload margin) sit under the flying pieces.
    private let ghostLayer = UIView()
    private let pieceLayer = UIView()
    private var springs: [() -> Void] = []
    private var blurs: [() -> Void] = []
    private var frameAnims: [(layer: CALayer, values: [CGFloat], times: [NSNumber])] = []
    private var cleanups: [() -> Void] = []
    private var animated: [CALayer] = []
    private var done = false

    init(in cv: UICollectionView) {
        for v in [overlay, ghostLayer, pieceLayer] {
            v.isUserInteractionEnabled = false
            v.backgroundColor = .clear
            v.frame = CGRect(x: 0, y: 0, width: cv.bounds.width, height: 1)
        }
        overlay.accessibilityElementsHidden = true
        overlay.tag = NewsMorphRender.overlayTag
        // Under the floating avatars (10), over every row.
        overlay.layer.zPosition = 9
        overlay.addSubview(ghostLayer)
        overlay.addSubview(pieceLayer)
        cv.addSubview(overlay)
    }

    // MARK: Building

    /// A stand-in row: in the overlay at its new frame, removed when the flight ends.
    func addGhost(_ cell: UICollectionViewCell, frame: CGRect) {
        cell.frame = frame
        cell.isUserInteractionEnabled = false
        ghostLayer.addSubview(cell)
        cell.layoutIfNeeded()
    }

    /// A non-post row (divider, status, interests, hidden panel) travels from `dy` back home.
    func slide(_ view: UIView, dy: CGFloat) {
        guard abs(dy) > 0.5 else { return }
        view.transform = CGAffineTransform(translationX: 0, y: dy)
        animated.append(view.layer)
        springs.append { view.transform = .identity }
        cleanups.append { view.transform = .identity }
    }

    /// A post row in its new mode arrives: it starts where the old row was (`from`, its old drawing
    /// frame in content coordinates) and travels home; its content fades in on the pass under a
    /// blurred copy that clears in 0.45 s; a growing row is clipped to its animating height (2.19).
    /// `fade` false: only the travel (a row on its way out keeps its own fade).
    func arrive(_ row: NewsMorphRow, cell: UICollectionViewCell, from: CGRect, fade: Bool, cover: Bool) {
        let root = row.motionView
        let home = NewsMorphRender.frame(of: root, in: cell)
        let dx = from.minX - home.minX
        let dy = from.minY - home.minY
        if cover, let img = NewsMorphRender.blurredImage(of: root) {
            let c = UIImageView(image: img)
            c.tag = NewsMorphRender.coverTag
            c.contentMode = .scaleToFill
            c.frame = root.bounds
            c.isUserInteractionEnabled = false
            root.addSubview(c)
            blurs.append { c.alpha = 0 }
        }
        if from.height + 0.5 < home.height {
            let mask = UIView(frame: CGRect(x: 0, y: 0, width: root.bounds.width, height: from.height))
            mask.backgroundColor = .black
            root.mask = mask
            let full = root.bounds
            springs.append { mask.frame = full }
        }
        if abs(dx) > 0.5 || abs(dy) > 0.5 { root.transform = CGAffineTransform(translationX: dx, y: dy) }
        if fade { root.alpha = 0 }
        animated.append(root.layer)
        springs.append {
            root.transform = .identity
            if fade { root.alpha = 1 }
        }
        // A row the list reused mid-flight was already reset by its prepareForReuse.
        let postId = row.post?.id
        cleanups.append { [weak row] in
            guard let row, row.post?.id == postId else { return }
            let r = row.motionView
            r.layer.removeAllAnimations()
            r.transform = .identity
            if fade { r.alpha = 1 }
            row.endMorph()
        }
    }

    /// Hides a piece of an arriving row for the flight (a flyer stands in for it).
    func hide(_ views: [UIView]) {
        for v in views { v.alpha = 0 }
    }

    enum Blur { case sharp, out, into }

    /// A picture flying from `a` to `b` (content coordinates) on the pass.
    /// `fill`: aspect fill (avatars, pictures), else stretched (text scales with its frame).
    /// `blur`: `.out` crossfades to a blurred copy in 0.45 s (leaving), `.into` from one (arriving).
    @discardableResult
    func fly(_ image: UIImage?, from a: CGRect, to b: CGRect, fill: Bool = false,
             alpha: (from: CGFloat, to: CGFloat) = (from: 1, to: 1), corner: (from: CGFloat, to: CGFloat)? = nil,
             blur: Blur = .sharp) -> UIView? {
        guard let image, a.width >= 0.5, a.height >= 0.5, b.width >= 0.5, b.height >= 0.5 else { return nil }
        let box = UIView(frame: a)
        box.isUserInteractionEnabled = false
        box.alpha = alpha.from
        if let corner {
            box.layer.cornerRadius = corner.from
            box.layer.cornerCurve = .continuous
        }
        box.clipsToBounds = fill || corner != nil
        let sharp = UIImageView(image: image)
        sharp.contentMode = fill ? .scaleAspectFill : .scaleToFill
        sharp.clipsToBounds = fill
        sharp.frame = box.bounds
        sharp.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        box.addSubview(sharp)
        if blur != .sharp, let soft = NewsMorphRender.blurred(image) {
            let s = UIImageView(image: soft)
            s.contentMode = sharp.contentMode
            s.frame = box.bounds
            s.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            let out = blur == .out
            s.alpha = out ? 0 : 1
            sharp.alpha = out ? 1 : 0
            box.addSubview(s)
            blurs.append {
                s.alpha = out ? 1 : 0
                sharp.alpha = out ? 0 : 1
            }
        }
        pieceLayer.addSubview(box)
        let changesAlpha = alpha.from != alpha.to
        springs.append {
            box.frame = b
            if changesAlpha { box.alpha = alpha.to }
            if let corner { box.layer.cornerRadius = corner.to }
        }
        return box
    }

    /// The leaving row's own drawing: rides with its row to its new place, fades out on the pass and
    /// blurs out in 0.45 s.
    func leave(_ old: NewsMorphOldRow, by d: CGVector) {
        guard let img = old.leaving else { return }
        let box = UIView(frame: old.root)
        box.isUserInteractionEnabled = false
        let sharp = UIImageView(image: img)
        sharp.contentMode = .scaleToFill
        sharp.frame = box.bounds
        sharp.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        box.addSubview(sharp)
        if let soft = old.leavingBlur {
            let s = UIImageView(image: soft)
            s.contentMode = .scaleToFill
            s.frame = box.bounds
            s.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            s.alpha = 0
            box.addSubview(s)
            blurs.append {
                s.alpha = 1
                sharp.alpha = 0
            }
        }
        // Under the stand-in rows' pieces, over the rows.
        pieceLayer.insertSubview(box, at: 0)
        let to = old.root.offsetBy(dx: d.dx, dy: d.dy)
        springs.append {
            box.frame = to
            box.alpha = 0
        }
    }

    /// Opacity keyframes over the whole pass (ANIMATIONS 2.15, 2.16).
    func keyframes(_ view: UIView?, values: [CGFloat], times: [NSNumber]) {
        guard let view, values.count == times.count, let last = values.last else { return }
        view.alpha = last
        frameAnims.append((layer: view.layer, values: values, times: times))
    }

    // MARK: Running

    /// Plays the flight; `landed` runs when the pass ends (not when it is cut short by `finish`).
    func run(landed: @escaping () -> Void) {
        let s = springs
        let b = blurs
        for k in frameAnims {
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = k.values.map { NSNumber(value: Float($0)) }
            a.keyTimes = k.times
            a.duration = NewsMotion.systemSpringDuration
            a.calculationMode = .linear
            k.layer.add(a, forKey: "newsMorphKeyframes")
        }
        UIView.animate(withDuration: NewsMorphRender.blurDuration, delay: 0,
                       options: [.curveEaseInOut, .allowUserInteraction],
                       animations: { for f in b { f() } }, completion: nil)
        UIView.animate(withDuration: NewsMotion.systemSpringDuration, delay: 0,
                       options: [NewsMotion.systemSpringOptions, .allowUserInteraction],
                       animations: { for f in s { f() } },
                       completion: { [weak self] _ in
                           guard let self, !self.done else { return }
                           landed()
                       })
    }

    /// Ends the flight at once (landing, a new change, a data update, teardown): every row back to
    /// its plain self, every stand-in and flyer gone.
    func finish() {
        guard !done else { return }
        done = true
        for l in animated { l.removeAllAnimations() }
        for c in cleanups { c() }
        cleanups.removeAll()
        springs.removeAll()
        blurs.removeAll()
        frameAnims.removeAll()
        overlay.removeFromSuperview()
    }
}

extension NewsCompactCell: NewsMorphRow {}
extension NewsExpandedCell: NewsMorphRow {}
