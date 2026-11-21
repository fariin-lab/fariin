import SwiftUI
import UIKit

// MARK: - Which header a profile draws

/// Profile header style, chosen in Settings ▸ Privacy & Security ▸ Profile Layout.
///
/// Modern is the default AND the fallback for any unrecognised stored value, which is what makes
/// "the default must always be Modern Header" true for accounts that upgrade into this build with
/// nothing written under this key yet.
enum ProfileLayoutStyle: String, CaseIterable, Identifiable {
    case modern, classic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .modern:  return "Modern Header"
        case .classic: return "Classic Circle Profile"
        }
    }

    var blurb: String {
        switch self {
        case .modern:  return "The profile photo fills the top of the page."
        case .classic: return "A round profile picture above the name."
        }
    }

    static let storageKey = "profileLayout"

    /// THE ONLY WAY TO ASK WHICH HEADER TO DRAW. Never read the stored string directly.
    ///
    /// While `Flags.profileLayoutChoice` is off, this answers `.modern` whatever is stored. That is
    /// not belt-and-braces: anyone who picked Classic in build 437 or 439 has "classic" written on
    /// their device, and hiding the row without this would strand them on the old header with the
    /// switch back no longer on screen.
    static func resolved(_ raw: String) -> ProfileLayoutStyle {
        guard Flags.profileLayoutChoice else { return .modern }
        return ProfileLayoutStyle(rawValue: raw) ?? .modern
    }

    /// For code that is not a View. Views should use @AppStorage so they redraw on a change.
    static var current: ProfileLayoutStyle {
        resolved(UserDefaults.standard.string(forKey: storageKey) ?? "")
    }
}

/// The poster's shape, in ONE place, because the header draws it and the cropper has to promise it.
/// If these two ever disagree, what you framed is not what you get.
enum PosterGeometry {
    /// Height as a multiple of width. 4:5 — TALLER THAN THE SCREEN IS WIDE (owner, 2026-08-02:
    /// "update Image Size higher make it how long you need").
    ///
    /// The height is not decoration. The photo now has to reach past the name and behind the round
    /// actions, because there is no second copy of it underneath any more: the picture itself is the
    /// background all the way down. A square stopped at the name and left the rest to a duplicate.
    static let aspect: CGFloat = 1.25

    /// The name rides up over the photo, at this distance above the photo's own square point.
    static let nameLift: CGFloat = 44

    /// Fraction of the photo's HEIGHT where the blur begins — the top of the name, which is where
    /// the owner drew the line. Everything above it stays sharp.
    static func blurStart(width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0.7 }
        return max(0, min(1, (width - nameLift) / (width * aspect)))
    }
}

extension View {
    /// Progressive blur down the bottom of this view — the concept from Variablur
    /// (github.com/daprice/Variablur), run through our own single-purpose shader.
    ///
    /// TWO PASSES, horizontal then vertical, because a Gaussian is separable: a true 2D blur costs
    /// samples squared while two 1D passes cost samples doubled and land on the same picture. That is
    /// what makes it affordable on a header that moves while you scroll.
    ///
    /// - Parameter startFraction: where the blur begins, as a fraction of the view's height.
    /// - Parameter radius: the radius reached at the very bottom.
    func posterFadeBlur(startFraction: CGFloat, radius: CGFloat, maxSamples: Int = 10) -> some View {
        visualEffect { content, geo in
            let startY = Float(geo.size.height * startFraction)
            let r = Float(radius)
            let s = Float(maxSamples)
            let offset = CGSize(width: radius, height: radius)
            return content
                .layerEffect(
                    ShaderLibrary.default.posterFadeBlur(
                        .boundingRect, .float(startY), .float(r), .float(s), .float(0)),
                    maxSampleOffset: offset)
                .layerEffect(
                    ShaderLibrary.default.posterFadeBlur(
                        .boundingRect, .float(startY), .float(r), .float(s), .float(1)),
                    maxSampleOffset: offset)
        }
    }
}

/// The old `PosterPhoto` lived here: a guess about whether a url had a picture behind it, made from
/// whether the bitmap happened to be cached and then corrected by whether the download succeeded. It
/// is gone. Both halves could answer after the page had drawn, so both could rearrange the layout
/// under the reader, and its record of failures was written to disk — where "you were offline once"
/// became "this person has no photo", permanently. The header now asks [ProfilePhotoIndex], which
/// answers from the users document, synchronously, and never changes its mind mid-visit.

// MARK: - What the poster needs to know about a photo

/// A profile photo, sampled once and kept, for the two readings the header needs.
///
/// The luma readings are how bright the photo is where text sits, so the name can be dark on a pale
/// picture and light on a dark one. Guessing white loses badly on a bright photo, and the fix for
/// that must not be a black box behind the text.
///
/// `wash` — a 32×48 downscale — WAS the page background under the name, back when the header was two
/// images: the sharp photo on top of a stretched copy of itself. That is gone; the photo is taller
/// now and is its own background all the way down (owner: "dont use dubblecate image"). The tiny
/// bitmap is kept only because the luma readings are taken from it, and it costs one draw per photo.
final class PosterTone {
    let wash: UIImage
    let nameBandLuma: Double   // brightness of the strip the name sits on, 0 = black, 1 = white
    let topBandLuma: Double    // brightness up where the toolbar sits

    /// The threshold sits above the midpoint deliberately: white text carries a soft shadow and
    /// survives a mid-grey photo, where dark text on the same photo does not.
    var namePrefersDarkText: Bool { nameBandLuma > 0.66 }
    var topPrefersDarkText: Bool { topBandLuma > 0.66 }

    private init(wash: UIImage, nameBandLuma: Double, topBandLuma: Double) {
        self.wash = wash
        self.nameBandLuma = nameBandLuma
        self.topBandLuma = topBandLuma
    }

    private static let cache = NSCache<NSString, PosterTone>()

    /// Already sampled? Any view can ask — the toolbar's story badge needs the reading without
    /// owning the photo. nil until a header has loaded that photo once.
    static func cached(for url: String?) -> PosterTone? {
        guard let url, !url.isEmpty else { return nil }
        return cache.object(forKey: url as NSString)
    }

    static func sample(_ image: UIImage, for url: String) -> PosterTone? {
        if let hit = cache.object(forKey: url as NSString) { return hit }
        guard let tone = build(image) else { return nil }
        cache.setObject(tone, forKey: url as NSString)
        return tone
    }

    private static func build(_ image: UIImage) -> PosterTone? {
        let w = 32, h = 48
        guard let cg = image.cgImage else { return nil }

        // The same centre aspect-fill crop the header draws, so the wash sits under the photo
        // instead of sliding against it.
        let sw = CGFloat(cg.width), sh = CGFloat(cg.height)
        let want = CGFloat(w) / CGFloat(h)
        let src = (sw / sh > want)
            ? CGRect(x: (sw - sh * want) / 2, y: 0, width: sh * want, height: sh)
            : CGRect(x: 0, y: (sh - sw / want) / 2, width: sw, height: sw / want)
        guard let crop = cg.cropping(to: src.integral) else { return nil }

        // Our own buffer, not `&array`: a pointer taken with & is only valid for the call it is
        // passed to, and CGContext keeps it for its whole life.
        let count = w * h * 4
        let px = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        px.initialize(repeating: 0, count: count)
        defer { px.deallocate() }

        guard let ctx = CGContext(data: px, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return nil }

        // Row 0 of a bitmap context's buffer is the TOP row of the image it makes.
        func luma(_ from: Double, _ to: Double) -> Double {
            let a = max(0, Int(Double(h) * from)), b = min(h, Int(Double(h) * to))
            guard b > a else { return 0.5 }
            var sum = 0.0
            for y in a..<b {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    sum += 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
                }
            }
            return sum / (Double((b - a) * w) * 255)
        }

        // The name rides just above the square photo's bottom edge, which is two thirds of the way
        // down this crop; the toolbar sits in the top tenth.
        return PosterTone(wash: UIImage(cgImage: out),
                          nameBandLuma: luma(0.56, 0.72),
                          topBandLuma: luma(0.02, 0.16))
    }
}

// MARK: - The header itself

/// The immersive profile header: the photo edge to edge across the top of the page, dissolving into
/// a soft wash of its own colours, with the name and the round actions sitting on that wash.
///
/// THE JOIN IS THE WHOLE POINT. Three layers, each one gone before the next has to take over:
///   1. the page colour, which the caller already draws behind everything;
///   2. the wash — the same photo, tiny and stretched, solid behind the photo and fading out over
///      the tail below it;
///   3. the sharp photo, solid down to 62% of its height and clear by its own bottom edge.
/// At every height the pixels above and below are the same colours, because layers 2 and 3 are the
/// same picture. A hard-edged image sitting on a flat page is what draws a line across the screen;
/// this cannot, because nothing in it has an edge to draw.
///
/// The caller supplies the text block and the action row, so one header serves a person's profile
/// and a group's without either one bending the other out of shape.
struct ProfilePosterHeader<Caption: View, Actions: View>: View {
    let name: String
    let photoUrl: String?
    /// Coordinate space of the enclosing ScrollView — the pull-to-stretch reads its own offset in it.
    let scrollSpace: String
    /// ⛔ THE PICTURE TO HOLD UP UNTIL THE REAL ONE ARRIVES — a ~30px cover that came down with the
    /// record itself, so it is here before any download starts. Blurred, because it is 30 pixels and
    /// pretending otherwise looks like a broken image; the sharp photo crossfades over it.
    ///
    /// Nil falls back to the silhouette, which is right for an account that genuinely has no photograph
    /// and for one whose picture predates the cover.
    var placeholder: UIImage? = nil
    /// The SQUARE the photo's spacer reserves, in global coordinates. What the nav bar watches.
    var onPhotoRect: (CGRect) -> Void = { _ in }
    /// The rect the picture is ACTUALLY DRAWN IN, in global coordinates — the same square plus the
    /// quarter again that runs on behind the name and the buttons. A viewer that flies out of the
    /// photo has to start here, or it starts on a different crop of the same picture.
    var onArtworkRect: (CGRect) -> Void = { _ in }
    /// Raw scroll offset of the header, for whatever the page fades against it (the nav bar title).
    var onScroll: (CGFloat) -> Void = { _ in }
    var onTap: () -> Void = {}
    /// Drop the sharp photo while a viewer is flying out of it, so there is one picture on screen
    /// and not the same one twice.
    var photoHidden: Bool = false
    /// Run the photo up under the status bar and the nav bar. TRUE inside a ScrollView, where a view
    /// may draw outside its own box. FALSE inside a List, where rows clip — there the photo would be
    /// sliced off at the row's top edge, so it starts below the bars instead.
    var bleedUnderBars: Bool = true
    /// How much page inset to undo so the photo reaches both screen edges. A ScrollView page insets
    /// its content by 16; a List row with `listRowInsets(EdgeInsets())` already has none.
    var edgeBleed: CGFloat = 16
    /// Air between the caption and the action row. ZERO when there is no action row — Settings uses
    /// this header without call, video or mute buttons, and the gap would otherwise sit there as
    /// unexplained empty space under the name.
    var actionsTopSpacing: CGFloat = 18
    /// The colour the photo ARRIVES AT. Every page this header sits on is the grouped background.
    var fadeInto: Color = Color(uiColor: .systemGroupedBackground)
    /// An image to draw INSTEAD of fetching one. For previewing a photo that has been cropped but
    /// not yet saved — there is no url to load, and the whole point of the preview is to show it
    /// before it exists anywhere.
    var localImage: UIImage? = nil
    /// The ROUND photo's url, drawn full size when the tall crop cannot be fetched. Sharp and a
    /// little soft beats a 30px smear that never clears.
    var fallbackUrl: String? = nil
    /// Fariin Plus animatedAvatar: their video profile picture, played muted and looping over the
    /// photo (which stays underneath until the first frame is ready). nil plays nothing.
    var videoUid: String? = nil
    var video: AvatarVideo? = nil
    /// The Fariin Plus feature preview's moving picture, drawn where a video picture plays (over the
    /// still, blurred below the name the same way). Nil everywhere else; nothing is fetched for it.
    var motionArt: AnyView? = nil
    @ViewBuilder var caption: (Color) -> Caption
    @ViewBuilder var actions: () -> Actions

    @State private var image: UIImage?
    /// `image` is the round photo standing in, so the tall crop is still wanted.
    @State private var showingFallback = false
    /// Bumped on coming back to the foreground, so a failed load asks again.
    @State private var attempt = 0
    @State private var tone: PosterTone?
    @State private var width: CGFloat
    @State private var contentTop: CGFloat
    @State private var topLocked = false
    @State private var stretch: CGFloat = 0
    /// A frame of the video covers the poster, so the still under it is hidden (see `photoLayer`).
    @State private var videoShowing = false
    @Environment(\.colorScheme) private var scheme

    init(name: String, photoUrl: String?, scrollSpace: String,
         placeholder: UIImage? = nil,
         onPhotoRect: @escaping (CGRect) -> Void = { _ in },
         onArtworkRect: @escaping (CGRect) -> Void = { _ in },
         onScroll: @escaping (CGFloat) -> Void = { _ in },
         onTap: @escaping () -> Void = {},
         photoHidden: Bool = false,
         bleedUnderBars: Bool = true,
         edgeBleed: CGFloat = 16,
         actionsTopSpacing: CGFloat = 18,
         fadeInto: Color = Color(uiColor: .systemGroupedBackground),
         localImage: UIImage? = nil,
         fallbackUrl: String? = nil,
         videoUid: String? = nil,
         video: AvatarVideo? = nil,
         motionArt: AnyView? = nil,
         @ViewBuilder caption: @escaping (Color) -> Caption,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.videoUid = videoUid
        self.video = video
        self.motionArt = motionArt
        self.name = name
        self.photoUrl = photoUrl
        self.scrollSpace = scrollSpace
        self.placeholder = placeholder
        self.onPhotoRect = onPhotoRect
        self.onArtworkRect = onArtworkRect
        self.onScroll = onScroll
        self.onTap = onTap
        self.photoHidden = photoHidden
        self.bleedUnderBars = bleedUnderBars
        self.edgeBleed = edgeBleed
        self.actionsTopSpacing = actionsTopSpacing
        self.fadeInto = fadeInto
        self.localImage = localImage
        self.fallbackUrl = fallbackUrl
        self.caption = caption
        self.actions = actions

        // FIRST-FRAME SEEDS from the window, corrected by measurement a frame later. Starting both
        // at zero would draw one frame of nothing at the top of a pushed screen, which is the kind
        // of flash this page has been burned by before.
        let win = AppWindow.keyWindow
        // `width` is the CONTENT width this header is handed, which is the screen less the page's
        // inset on both sides — `photoSide` adds the bleed back to reach the screen edges.
        _width = State(initialValue: (win?.bounds.width ?? 393) - edgeBleed * 2)
        _contentTop = State(initialValue: bleedUnderBars ? (win?.safeAreaInsets.top ?? 59) + 44 : 0)

        // The avatar for this person is almost always already decoded (chat list, chat header), so
        // the poster opens holding the real photo rather than a colour that swaps a frame later.
        // Memory AND disk, like AvatarView: memory alone is empty on a cold launch, which left the
        // header showing its fallback colour for a frame before the photo arrived.
        if let localImage {
            // Handed the picture directly — a preview of something not saved yet. Nothing to fetch.
            _image = State(initialValue: localImage)
        } else if let u = photoUrl, !u.isEmpty {
            let warm = DiskImageCache.shared.smallImageSync(u)
            _image = State(initialValue: warm)
            _tone = State(initialValue: PosterTone.cached(for: u)
                          ?? warm.flatMap { PosterTone.sample($0, for: u) })
        }
    }

    /// The name rides up over the photo's bottom edge, as in the reference.
    /// From `PosterGeometry`, so the number that places the name is the same number the blur starts
    /// on and the same number the cropper promises.
    private var nameLift: CGFloat { PosterGeometry.nameLift }

    /// The photo is as wide as the SCREEN: the content width this header was given, plus the page
    /// inset it bleeds back out over on each side.
    private var photoSide: CGFloat { width + edgeBleed * 2 }

    /// And TALLER than it is wide, so one picture can be the background for the whole header —
    /// behind the name and behind the buttons — instead of handing over to a copy of itself.
    private var photoHeight: CGFloat { heroSide * PosterGeometry.aspect }

    /// The photo's square point: where the name rides and how tall the reserved slot is. The width
    /// on an upright iPhone. When the window is wider than tall (an iPad, a phone held sideways), or
    /// this page is a column narrower than the window, it is capped at 60% of the window's height,
    /// or the name and the buttons were pushed below the screen; the photograph still spans the full
    /// width and is cropped to the shorter frame.
    private var heroSide: CGFloat {
        let win = AppWindow.size
        guard win.width > win.height || photoSide < win.width - 1 else { return photoSide }
        return min(photoSide, win.height * 0.6)
    }

    // `initial` is gone with the letter placeholder (2026-09-16, "make one type"). The no-bitmap
    // state draws `AvatarPalette`'s silhouette now, the same one `AvatarView` draws, so the rule it
    // used to keep — the letter here matches the letter in a list — is kept by there being no letter.

    /// White on a dark photo, near-black on a bright one. Not a fixed colour, and not a box.
    private var onPhotoText: Color {
        (tone?.namePrefersDarkText ?? false) ? Color.black.opacity(0.88) : .white
    }

    var body: some View {
        VStack(spacing: 0) {
            photoSpacer
            caption(onPhotoText)
                .padding(.top, -nameLift)
                .padding(.horizontal, 8)
                // A shadow, never a plate: it lifts the text off a busy photo without putting a
                // shape behind it, and it costs nothing on a photo that is already dark.
                .shadow(color: .black.opacity(tone?.namePrefersDarkText == true ? 0 : 0.35), radius: 8, y: 1)
                // The text turns dark (or light) WITH the photo's 0.25 s fade-in, not in the frame
                // the photo lands. A tone already cached on the first frame never changes, so the
                // first frame stays still.
                .animation(.easeOut(duration: 0.25), value: tone?.namePrefersDarkText)
            actions()
                .padding(.top, actionsTopSpacing)
        }
        .padding(.bottom, 6)
        // THE BLEED LIVES ON THE ARTWORK, NEVER ON THIS FRAME. Widening the header itself widens
        // the page's VStack — a stack grows to fit its widest child — and the page's own 16pt inset
        // then pushes everything sideways: a strip of empty page down one edge and the photo running
        // off the other. A background does not change the size of what it sits behind, which is the
        // only reason this can reach both screen edges without moving anything.
        .background(alignment: .top) { layers }
        .task(id: "\(photoUrl ?? "")#\(attempt)") { await load() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            if image == nil || showingFallback { attempt += 1 }
        }
    }

    /// Reserves the square the photo occupies, less the strip that lives behind the bars. Invisible
    /// on purpose: the artwork is drawn in `layers`, so the page's flow layout and the picture can
    /// never fight each other.
    ///
    /// The height is the measured WIDTH, which is what makes it a square on every iPhone with no
    /// hardcoded number. Stated outright rather than left to `aspectRatio`, because scrolling
    /// content is proposed an unspecified height and a ratio has nothing to divide in that case.
    private var photoSpacer: some View {
        Color.clear
            .frame(height: heroSide)           // square: as tall as the page is wide (capped, see heroSide)
            .padding(.top, -contentTop)        // …less the strip that lives behind the bars
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { r in
                guard r.width > 0 else { return }
                // Written only on a CHANGE (owner 2026-10-18, scroll lag): this reader fires on
                // every frame of a scroll, and the width never changes while it does.
                if width != r.width { width = r.width }
                // At rest this is exactly the distance from the top of the SCREEN to the top of the
                // scroll content, which is the amount the photo has to be pulled up by. Captured
                // once: re-reading it while scrolling would drag the photo along with the finger
                // instead of letting it scroll away.
                if bleedUnderBars, !topLocked, r.minY > 0 { contentTop = r.minY; topLocked = true }
                // The photo's full square in global coords — wider than this box by the bleed on
                // each side, and its bottom edge is this box's bottom.
                onPhotoRect(CGRect(x: r.minX - edgeBleed, y: r.maxY - heroSide,
                                   width: photoSide, height: heroSide))
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(scrollSpace)).minY } action: { v in
                // Positive only while the scroll rubber-bands. Written only on a change (owner
                // 2026-10-18): on an ordinary scroll it is 0 every frame, and rewriting 0 re-ran
                // this header — and the two blur passes under it — for nothing.
                let s = max(0, v)
                if s != stretch { stretch = s }
                onScroll(v)
            }
    }

    /// ONE PICTURE. No second copy underneath (owner: "dont use dubblecate image… use orginal").
    ///
    /// There used to be two layers: the sharp photo, and beneath it a tiny stretched copy of the
    /// same photo tinted toward the page colour, to carry the colour down past the name. It worked,
    /// and it was still two images pretending to be one — the copy had none of the detail, so where
    /// the sharp one gave out you were looking at a smear that did not match what was above it.
    ///
    /// Now the photo is simply TALLER than the screen is wide and runs the whole height of the
    /// header, behind the name and behind the buttons, blurring further the lower it goes and giving
    /// out only at the very bottom. The background under the name IS the photograph, not an
    /// impression of it.
    private var layers: some View {
        photoLayer
            // Out over the page's inset to both screen edges. Safe here and nowhere else: this is
            // inside a background, so it cannot change the size of the header or of the page.
            .padding(.horizontal, -edgeBleed)
            .allowsHitTesting(false)   // the spacer owns the tap; the artwork must never swallow one
    }

    private var photoLayer: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    // The cover is underneath until this arrives, so the swap is a crossfade rather
                    // than a letter being replaced by a face.
                    .transition(.opacity)
            } else if let placeholder {
                // ⛔ WHAT THE REFERENCE APP SHOWS AND WE DID NOT. Their profile picture is never
                // absent while it loads: a few hundred bytes of it ride along with the account
                // record, and what you see first is that, blurred, at full size. Then the real file
                // fades in over it. Ours drew the LETTER in that window, so changing your picture
                // and opening the profile showed a giant initial on flat colour and then a
                // photograph — the owner's screenshot.
                //
                // 30px blown up to full width is pure smear, which is exactly the point: it is the
                // right colours in the right places, and it reads as a photograph arriving rather
                // than as a broken one.
                Image(uiImage: placeholder).resizable().scaledToFill()
                    .blur(radius: 18, opaque: true)
            } else {
                // A LARGE AVATAR, NOT A SLAB. This state is reached whenever the bitmap is not here
                // YET (a photo just set on another device, a cold launch, no signal) — and it used to
                // be flat colour, which looked broken enough that the page would rather rearrange its
                // whole layout than show it. That rearranging was the bug. Their letter on their own
                // two colours — the same pair `AvatarView` fills their circle with, so it is the same
                // person either way — is a legitimate thing to look at, so the header can simply hold
                // its shape until the picture arrives.
                // ⛔ THE SILHOUETTE, NOT THEIR LETTER ON THEIR COLOURS — owner, 2026-09-16, "make one
                // type". The paragraph above still explains why this placeholder exists at all and
                // that reasoning is unchanged: the header holds its shape until the picture arrives
                // rather than rearranging the page. Only what it draws has changed, and it now draws
                // what every other faceless avatar in the app draws.
                AvatarPalette.placeholderFill
                    .overlay {
                        Image(systemName: AvatarPalette.placeholderSymbol)
                            .font(.system(size: heroSide * 0.34, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            // It sits where a face would, not in the middle of a frame whose lower
                            // third is behind the name.
                            .offset(y: -photoHeight * 0.12)
                    }
            }
        }
        .frame(width: photoSide, height: photoHeight)
        .clipped()
        // A playing video covers the whole poster and blurs its own bottom, so the still is only its
        // placeholder until the first frame: gone once the clip shows, so it can never show through
        // (owner 2026-11-20: the still's shapes under the name, a different moment of the clip).
        .opacity((video != nil && videoShowing) || motionArt != nil ? 0 : 1)
        // THE PHOTO NEVER STOPS, IT ONLY LOSES ITS DETAIL. Fading a picture to a colour still ends
        // in a colour and the eye finds the line where it quit — reported twice. Blurring means the
        // bottom of the photo IS the background: same colours, same place, without the detail. It
        // begins at the top of the name, where the owner drew the line.
        .posterFadeBlur(startFraction: PosterGeometry.blurStart(width: heroSide), radius: 40)
        // Fariin Plus animatedAvatar: the clip over the photo, AFTER the blur, never inside it.
        // ⛔ The blur is a Metal `layerEffect`, and SwiftUI cannot draw a UIKit view through one: it
        // paints its yellow box with a red no-entry sign instead, full size (owner 2026-11-20, @v's
        // profile). So the clip sits on top and covers the WHOLE poster, sharp down to where the
        // blur begins and blurred below it by a UIKit blur inside the player view (which does work
        // over video), so the bottom behind the name is the same moving picture. It no longer fades
        // out onto the blurred still: the still is a different moment of the clip and its shapes
        // showed under the name (owner 2026-11-20). The page-colour veil below covers the clip as it
        // covered the photo. The palette still comes from the still (`noteAdaptive`), never the clip.
        // Reduce Motion / Low Power: no clip, the still stays as before.
        .overlay {
            if video != nil {
                AvatarVideoLayer(uid: videoUid, video: video,
                                 blurStart: PosterGeometry.blurStart(width: heroSide),
                                 stillWhenReducedMotion: true,
                                 onShowingChange: { videoShowing = $0 })
                    .frame(width: photoSide, height: photoHeight)
                    .allowsHitTesting(false)
            }
        }
        // The Plus preview's moving picture, in the video's place. It is SwiftUI, so the poster's
        // own blur can run over it (the reason the video needs its UIKit blur does not apply).
        .overlay {
            if let motionArt {
                motionArt
                    .frame(width: photoSide, height: photoHeight)
                    .clipped()
                    .posterFadeBlur(startFraction: PosterGeometry.blurStart(width: heroSide), radius: 40)
                    .allowsHitTesting(false)
            }
        }
        // IT ARRIVES AT THE PAGE COLOUR. It used to fade to TRANSPARENT and let the page show
        // through, and a linear alpha ramp has a visible end — the eye finds the point where the
        // change stops, which is the line he could still feel. Painting the page's own colour over
        // the photo instead means the bottom row of pixels IS the page: there is no boundary left to
        // find, because the two are the same colour before they meet.
        //
        // THE CURVE IS SMOOTHERSTEP NOW, SAMPLED, NOT HAND-PLACED STOPS. The old five stops ended
        // with a straight 0.82→1.0 segment whose slope was still nonzero AT the photo's bottom edge
        // — a ramp that stops dead is exactly what the eye catches, and on a dark photo against the
        // light page that was the hard cut he circled. Smootherstep's derivative is ZERO at both
        // ends: the veil starts imperceptibly, does its work in the middle, and has already gone
        // flat before the photo runs out (full page colour at 97% of the run, so the last stretch
        // is pure page and the photo's boundary crosses nothing). Twelve samples keep SwiftUI's
        // between-stop linear interpolation below anything a screen can show.
        //
        // No scrim and no darkening anywhere in this: the veil is the page's own colour, so a dark
        // photo is gently LIFTED toward the page and a pale one barely changes — both ends of his
        // "must work with light and dark photos" for free, in both colour schemes.
        .overlay(
            LinearGradient(stops: {
                let s = PosterGeometry.blurStart(width: heroSide)
                let end = s + max(0.0001, 1 - s) * 0.97
                var stops: [Gradient.Stop] = []
                for i in 0...12 {
                    let t = Double(i) / 12.0
                    let eased = t * t * t * (t * (t * 6 - 15) + 10)   // smootherstep: 6t⁵−15t⁴+10t³
                    stops.append(.init(color: fadeInto.opacity(eased),
                                       location: s + (end - s) * CGFloat(t)))
                }
                stops.append(.init(color: fadeInto, location: 1))
                return stops
            }(), startPoint: .top, endPoint: .bottom)
        )
        // Insurance only: by here the pixels are already the page colour, so this can never show as
        // an edge — it just guarantees the very last row cannot differ if the page is ever repainted.
        .mask(LinearGradient(stops: [
            .init(color: .black, location: 0),
            .init(color: .black, location: 0.96),
            .init(color: .clear, location: 1),
        ], startPoint: .top, endPoint: .bottom))
        // SCALE, never a frame change: resizing re-measures every frame of a pull, scaling is one
        // GPU transform. Anchored at the bottom so the top grows up by exactly the rubber-band
        // distance and fills the gap the scroll just opened above it.
        .scaleEffect(1 + stretch / max(photoHeight, 1), anchor: .bottom)
        // Up behind the status bar and the nav bar, from the top of the SCREEN.
        .offset(y: -contentTop)
        .opacity(photoHidden ? 0 : 1)
        .animation(.easeOut(duration: 0.25), value: image != nil)
        // The cover and the photograph are the same picture, so the change between them is a fade
        // and never a move.
        .animation(.easeOut(duration: 0.28), value: placeholder != nil)
        // ⚠️ WHERE THE PICTURE REALLY IS — and the lift is SUBTRACTED BY HAND, because a reader
        // wrapped around `.offset` does not see it.
        //
        // This used to read `frame(in: .global)` straight and the note claimed it was measuring
        // "after the offset". It was not. `.offset` is a render-time transform: it moves the
        // subtree's pixels and leaves the layout slot exactly where it was, and a modifier attached
        // OUTSIDE it is not in that subtree, so it measures the slot. The rect came back
        // `contentTop` too low — safe-area top plus the nav bar, about 103pt — and that rect is both
        // ends of the flight. Opening, the wrong start was on screen for one frame under a picture
        // that was already growing, so nobody could see it. CLOSING, it was the RESTING frame: the
        // spring settled a whole third of a second early, held the picture 103pt below the header,
        // and then the overlay was torn down and the real photo un-hidden at its true position with
        // nothing animating the difference. That is his "stops lower, then jumps into place".
        //
        // The subtraction is inside the TRANSFORM rather than the action on purpose: the layout slot
        // does not move when `contentTop` locks, so a reader that only watched the slot would never
        // fire again and would keep answering with the seeded value.
        //
        // `onPhotoRect` above reports the SQUARE the spacer reserves, which is what the nav bar
        // watches. The photo is 1.25 of that square tall, and a viewer that grows out of the square
        // starts on a DIFFERENT CROP of the same picture — `scaledToFill` into a 1:1 box shows less
        // of the width than into a 4:5 one. That mismatch is the one-frame jump on opening and
        // closing the photo, reported for months.
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global).offsetBy(dx: 0, dy: -contentTop)
        } action: { onArtworkRect($0) }
    }

    /// FETCH THE PICTURE. It reports nothing back, on purpose.
    ///
    /// There used to be an `onPhotoResolved` here, and the profile page hung its LAYOUT on it: no
    /// picture behind the url meant fall back to the circle. That is the flicker, and it is not
    /// fixable from inside this function, because "the download failed" and "there is no photo" are
    /// not the same fact — the first is usually a train tunnel. Whether somebody has a photo is a
    /// question about their users document, and [ProfilePhotoIndex] answers it before this view is
    /// ever built. All that is left here is loading an image, and holding the person's letter until
    /// it arrives.
    private func load() async {
        if localImage != nil { return }      // handed the picture directly — nothing to fetch
        if let warm = image, !showingFallback {   // already seeded from the cache in init
            noteAdaptive(warm)
            return
        }
        guard let s = photoUrl, !s.isEmpty else { image = nil; tone = nil; return }
        if let cached = await DiskImageCache.shared.image(for: s) {
            show(cached, for: s)
            return
        }
        // ⛔ A FAILED LOAD IS NOT THE END — owner, 2026-09-29, somebody's profile "sometimes blur,
        // sometimes nothing". This used to fetch once and return on any failure, and `.task(id:)`
        // only runs again when the url changes, so the 30px cover stayed smeared across the header
        // for the whole visit. Now: the round photo stands in after the first miss, and the tall
        // crop is asked again at 3s, 10s and 30s while the page is open, and on every return to the
        // foreground (`attempt`). The loader's own retries still run inside each ask.
        //
        // 2026-09-25: the download is `ProfilePhotoLoader.fetch`, shared with every avatar of the
        // same person (one request, not two). Only a real refusal or absence is filed as missing;
        // a network failure used to be filed too, and hid the photo on the next profile opened.
        for (i, wait) in [0.0, 3.0, 10.0, 30.0].enumerated() {
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            if Task.isCancelled { return }
            let result = await ProfilePhotoLoader.shared.fetch(s)
            if Task.isCancelled { return }
            if case .image(let data) = result, let ui = UIImage(data: data) {
                DiskImageCache.shared.store(ui, data: data, for: s)
                show(ui, for: s)
                return
            }
            // A FACT ABOUT A URL, not a signal about this layout. Nothing reads this to decide what
            // THIS view does; it is filed for the next profile that has to answer "circle or big
            // photo" before it draws.
            if case .noPhoto = result { ProfilePhotoIndex.noteLoad(s, ok: false) }
            if i == 0, image == nil { await showFallback(besides: s) }
        }
    }

    private func show(_ ui: UIImage, for s: String) {
        image = ui
        showingFallback = false
        tone = PosterTone.sample(ui, for: s)
        noteAdaptive(ui)
        ProfilePhotoIndex.noteLoad(s, ok: true)
    }

    /// The round photo, full size, while the tall crop is refused or unreachable.
    private func showFallback(besides s: String) async {
        guard let f = fallbackUrl, !f.isEmpty, f != s else { return }
        var ui = await DiskImageCache.shared.image(for: f)
        if ui == nil, case .image(let data) = await ProfilePhotoLoader.shared.fetch(f) {
            ui = UIImage(data: data)
            if let ui { DiskImageCache.shared.store(ui, data: data, for: f) }
        }
        guard let ui, !Task.isCancelled, image == nil else { return }
        image = ui
        showingFallback = true
        tone = PosterTone.sample(ui, for: f)
        ProfilePhotoIndex.noteLoad(f, ok: true)
    }

    /// Hand the page its colours, off the bitmap this header is already holding.
    ///
    /// It lives here because this is the one place in the app that reliably has a profile photo
    /// decoded; the page that wears the colours does not own the download. `extract` returns
    /// immediately — the reading happens on its own queue, is cached per url, and refuses to start
    /// a second read of a photo it is already reading. So this costs a dictionary lookup on every
    /// path except the first sight of a new photo.
    private func noteAdaptive(_ ui: UIImage) {
        guard let s = photoUrl, !s.isEmpty else { return }
        ProfilePalette.extract(ui, for: s)
    }
}

// MARK: - The words on the poster

/// Name, @handle, bio and the link pills, sitting on the photo. Shared by the profile page and the
/// Fariin Plus feature preview, so the two can never drift apart. `marks` are the badges after the
/// name (the verified tick, the Plus star).
///
/// ⛔ WHITE WORDS ON A SOFT DARK FADE (owner 2026-11-09, a black-and-white photo: the name, @handle
/// and bio crossed white and black parts of the picture and could not be read; a glow in the page
/// colour was tried and refused). He picked white text on a dark fade, "the best one, and the user
/// does not feel a big change": the fade is a blurred band behind the words only, light enough that
/// the photo still reads through it, and nothing else on the page moves.
///
/// The @handle line is always reserved (a space while it loads), so the async profile fetch fills it
/// in without pushing the buttons down.
struct ProfilePosterCaption<Marks: View>: View {
    let name: String
    let handle: String
    let about: String
    let links: [ProfileLink]
    let linkTint: Color?
    @ViewBuilder var marks: () -> Marks

    var body: some View {
        let text = Color.white
        VStack(spacing: 3) {
          VStack(spacing: 3) {
            // The poster header draws the same name as the classic hero, so it carries the same
            // mark. Two headers with one of them missing a badge is how a verified account looks
            // unverified to half the people who open it.
            HStack(spacing: 6) {
                Text(name).font(.title.weight(.bold)).foregroundStyle(text)
                    .lineLimit(2).multilineTextAlignment(.center)
                    .holdToCopy(name)
                marks()
            }
            Text(handle.isEmpty ? " " : "@\(handle)")
                .font(.body).foregroundStyle(text.opacity(0.82))   // owner 2026-10-10: one size
                .frame(minHeight: 22)
                .holdToCopy(handle.isEmpty ? "" : "@\(handle)")
            if !about.isEmpty {
                Text(about)
                    .font(.subheadline).foregroundStyle(text.opacity(0.82))
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
          }
          // The text's shadow stays on the words only (owner 2026-11-17: "the buttons have no shadow
          // but the link card does"). It used to sit on this whole stack, so the link pill under
          // the bio got it too.
          .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            ProfileLinkChips(links: links, tint: linkTint)
        }
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(stops: [
                .init(color: .black.opacity(0), location: 0),
                .init(color: .black.opacity(0.34), location: 0.35),
                .init(color: .black.opacity(0.34), location: 0.7),
                .init(color: .black.opacity(0), location: 1),
            ], startPoint: .top, endPoint: .bottom)
            .padding(.vertical, -28)
            .padding(.horizontal, -60)
            .blur(radius: 14)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .animation(.easeOut(duration: 0.22), value: about)
    }
}

// MARK: - The round actions

/// One of the circular actions under the name. Liquid Glass lives HERE and nowhere else on the page
/// (owner's rule), so the buttons read as controls floating on the photo while every card below them
/// stays an ordinary opaque card.
///
/// Each button claims an equal share of the row rather than sitting on a hand-tuned gap, so five
/// stay symmetric and a profile that honestly shows four (no in-chat search when you arrived from a
/// story) or three (your own, which cannot call itself) is still balanced instead of bunched.
struct PosterActionIcon: View {
    let icon: String        // an "ic_*" asset from our own set, or an SF Symbol name
    /// 60pt, the owner's number off a device photo. The glyph is a fraction of it rather than a
    /// second number to remember, so the circle and what is inside it can never fall out of step.
    var diameter: CGFloat = 60
    /// ⛔ IS THERE A PHOTOGRAPH UNDER THIS CIRCLE?
    ///
    /// White is the right glyph on a picture and the wrong one on a page — a profile with no photo
    /// has no wash behind these, so on a light phone they came out white on near-white and vanished
    /// (owner, 2026-08-20, with a photo of five empty circles). The glass is already correct there:
    /// with no palette to tint it, `PosterGlassSchemeFix` hands back plain glass.
    ///
    /// True keeps exactly what a profile with a picture has always had, which is the one thing he
    /// asked not to touch.
    var onPhoto: Bool = true
    /// The action's name under the circle (owner 2026-10-19: group page and person profile).
    var label: String? = nil
    /// The turning ring in place of the glyph while the action runs (channel Follow, 2026-10-29).
    var busy: Bool = false
    /// A colour for the glyph and its name: red for a step that cannot simply be undone, the way
    /// iOS marks a destructive action (channel Leave, owner 2026-10-29). Nil keeps the usual colour.
    var tint: Color? = nil

    var body: some View {
        VStack(spacing: 8) {
            circle
            if let label {
                Text(label).font(.footnote).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? (onPhoto ? AnyShapeStyle(.white) : AnyShapeStyle(.primary)))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var circle: some View {
        Group {
            if busy {
                CreatingRing(label: label ?? "Loading", color: onPhoto ? .white : .primary)
                    .transition(.opacity)
            } else if icon.hasPrefix("ic_") {
                Image(icon).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: diameter * 0.42, height: diameter * 0.42)
            } else {
                Image(systemName: icon).font(.system(size: diameter * 0.36, weight: .medium))
            }
        }
        // ⚠️ `.white`, NOT `.primary`. The modifier below can hand this subtree a LIGHT colour
        // scheme, and `.primary` would follow it straight to black. On this page the two were always
        // the same value anyway: it is pinned dark, so `.primary` has only ever resolved to white
        // here. Nothing about the glyph changes; it just stops depending on a scheme that is now
        // being set for the glass's benefit rather than the icon's.
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? (onPhoto ? AnyShapeStyle(.white) : AnyShapeStyle(.primary)))
        .frame(width: diameter, height: diameter)
        // LIQUID GLASS, AND ONLY HERE. These circles sit on the photograph, where glass has
        // something to refract and where the owner's standing rule puts it; the cards further down
        // the page sit on a flat colour and are flat themselves. One page, two surfaces, and the
        // line between them is "is it on the picture".
        .modifier(PosterGlassSchemeFix())
    }
}

/// ⛔ THE iOS 26 GLASS, MADE TO MATCH iOS 27 — and this is the whole of the difference.
///
/// The profile page pins `\.colorScheme` to dark, because the owner's rule is that this page is
/// never light. `Glass.regular` resolves against that scheme, and on iOS 26 that produces the near
/// black discs in his screenshot: dark glass over a bright pink page, far heavier than anything else
/// on the screen. iOS 27 changed how the material samples its backdrop and comes out light there, so
/// the same code draws two different buttons on two OS versions.
///
/// The fix is inside the modifier below, and it is a TINT rather than a scheme — the scheme was the
/// first two attempts and both missed, dark then white. Only these circles are touched; the page's
/// own scheme, the palette, the sizes and the Liquid Glass style are all left alone.
///
/// iOS 27 and later are left exactly as they are: they are already right, and overriding them would
/// be re-breaking what this exists to match.
private struct PosterGlassSchemeFix: ViewModifier {
    @Environment(\.profilePalette) private var palette

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            // Already right: their glass reads the backdrop itself.
            content.liquidGlass(Circle(), interactive: true)
        } else {
            // ⛔ iOS 26'S GLASS DOES NOT READ THE BACKDROP, SO IT IS HANDED ONE.
            //
            // Two attempts before this, both wrong in opposite directions. The page pins its scheme
            // to dark, so plain `.regular` glass resolved DARK and drew near-black discs on a bright
            // page. Forcing the scheme LIGHT fixed that and overshot: whitish frosted circles that
            // sit on top of the picture instead of in it — his second screenshot.
            //
            // The real difference is not the scheme, it is that 26 has nothing to refract. On 27 the
            // circle takes its colour from what is behind it; here that colour is handed over as a
            // tint, and the source is the page's own extracted palette — the same colour the cards
            // below use, so the row belongs to the page rather than floating over it.
            //
            // No palette (a profile with no photo) falls back to the plain glass, which is correct
            // there: nothing has been extracted, so there is no backdrop colour to imitate.
            content.liquidGlass(Circle(), interactive: true, tint: tint)
        }
    }

    /// The page colour, lifted the way a translucent surface over it would read. `card` is that
    /// exact idea and is already used by every panel on this page, so the circles and the cards
    /// cannot drift apart.
    private var tint: Color? {
        guard let palette else { return nil }
        return Color(palette.card)
    }
}


// MARK: - Stories, on the poster

/// The story indicator for the poster header, in place of the ring the round avatar used to carry.
///
/// Up to three thumbnails overlapping to the right with the first one on top, then the REAL count in
/// words beside them — so seven stories show three circles and "7 Stories" rather than seven circles
/// or a lie about how many there are. It lives in the middle of the toolbar, between Back and Edit,
/// because that is the one strip of the photo nothing else occupies.
struct StoryStackBadge: View {
    let group: StoryGroup
    var textColor: Color = .white
    /// `MediaOpenRects` key for the story flight, or empty for none.
    ///
    /// ⚠️ IT GOES ON THE FIRST CIRCLE, NOT ON THE BADGE. The badge is a row of overlapping circles
    /// PLUS a "3 Stories" label, so its own rectangle is wide and short — registering that would tell
    /// the flight to land the story in a 130x30 stadium and call it a circle, because the radius test
    /// only sees half the SHORT side. The leftmost circle is both a true circle and the story that
    /// actually opens first, which makes it the honest anchor twice over.
    var rectKey: String = ""

    /// The diameter of one circle in the stack. Public because the flight's landing shape is derived
    /// from it and a second copy of this number is how a shape drifts.
    static let circleSize: CGFloat = 30
    @Environment(\.colorScheme) private var scheme
    /// Bumped when any story is marked seen, so the rings go grey as soon as the viewer closes.
    @State private var seenTick = 0

    /// The first three in play order: tapping opens the story, and the leftmost circle on top is the
    /// one that opens first.
    private var shown: [Story] { Array(group.stories.prefix(3)) }

    private var countLabel: String {
        let n = group.stories.count
        return n == 1 ? "1 Story" : "\(n) Stories"
    }

    var body: some View {
        HStack(spacing: 7) {
            HStack(spacing: -11) {   // overlap; each circle covers the left edge of the next
                ForEach(Array(shown.enumerated()), id: \.element.id) { i, s in
                    AvatarView(name: group.name, photoUrl: s.previewUrl, size: Self.circleSize)
                        .overlay { Circle().strokeBorder(ring(for: s), lineWidth: 2) }
                        .modifier(MediaRectReporter(id: i == 0 ? rectKey : "", scope: .storyRow,
                                                    cornerRadius: Self.circleSize / 2))
                        .zIndex(Double(shown.count - i))
                }
            }
            Text(countLabel).font(.subheadline.weight(.semibold)).foregroundStyle(textColor)
        }
        .shadow(color: .black.opacity(0.28), radius: 5, y: 1)
        .onReceive(NotificationCenter.default.publisher(for: .storySeenChanged)) { _ in seenTick &+= 1 }
    }

    /// The app's own story rule, per story rather than per person: watched goes quiet, unwatched
    /// keeps the colour. ⛔ THE SAME COLOURS AS EVERY OTHER RING (owner 2026-11-05): this stack
    /// still wore the old pink-orange-yellow; now it is `StoryRingView`'s gradient and watched grey.
    private func ring(for s: Story) -> AnyShapeStyle {
        let _ = seenTick
        let seen = StoryPrefs.isStorySeen(s.id) || s.createdAt <= (group.lastViewedAt ?? .distantPast)
        return seen
            ? AnyShapeStyle(StoryRingView.seenColor(dark: scheme == .dark))
            : AnyShapeStyle(StoryRingView.unseenGradient)
    }
}
