import SwiftUI
import UIKit
import CryptoKit
import ImageIO

extension Notification.Name {
    // Posted with the cid as `object` when "Change Wallpaper" is tapped in a profile; the open
    // ThreadView for that cid catches it and presents the picker.
    static let openChatWallpaper = Notification.Name("openChatWallpaper")
}

// A per-chat wallpaper the user sets for THEMSELVES (the standard behavior) — stored locally, never
// synced to the other person and never uploaded. Three kinds: none (default app background),
// one of the built-in gradients, or a photo from the user's LIBRARY (see WallpaperStore):
// every gallery image ever applied is kept locally and reusable, so `.photo` carries the
// library photo's ID — identity, not a per-chat singleton. (The old identity-less `.photo`
// was the root of the "Apply button never reappears for a new photo" bug: a new pick compared
// equal to the old one.)
enum ChatWallpaper: Equatable {
    case none
    case gradient(String)   // gradient id (ChatWallpapers.all)
    case photo(String)      // library photo id (WallpaperStore.libraryIds)
    case color(UInt)        // a plain solid-colour background (hex)
    case preset(String)     // legacy id for a built-in theme (see WallpaperPreset.theme)
    /// A moving wallpaper (owner 2026-11-06): an id in `AnimatedWallpapers.all`, drawn live by a
    /// shader. Builds before this one read "a:" as no wallpaper.
    case animated(String)

    // Compact string form for UserDefaults.
    var stored: String {
        switch self {
        case .none:            return "none"
        case .gradient(let g): return "g:\(g)"
        case .photo(let id):   return "p:\(id)"
        case .color(let hex):  return "c:\(String(format: "%06X", hex))"
        case .preset(let id):  return "b:\(id)"
        case .animated(let id): return "a:\(id)"
        }
    }
    init(stored: String?) {
        switch stored {
        case "photo": self = .photo(Self.legacyMarker)   // pre-library format → migrated in wallpaper(for:)
        case let s? where s.hasPrefix("g:"): self = .gradient(String(s.dropFirst(2)))
        case let s? where s.hasPrefix("p:"): self = .photo(String(s.dropFirst(2)))
        case let s? where s.hasPrefix("c:"): self = .color(UInt(s.dropFirst(2), radix: 16) ?? 0)
        case let s? where s.hasPrefix("b:"): self = .preset(String(s.dropFirst(2)))
        case let s? where s.hasPrefix("a:"):
            let id = String(s.dropFirst(2))
            self = AnimatedWallpapers.find(id) == nil ? .none : .animated(id)
        default: self = .none
        }
    }

    /// A moving wallpaper: bubbles and pills over it take a live blur, not a still picture of it.
    var isAnimated: Bool { if case .animated = self { return true } else { return false } }
    static let legacyMarker = "__legacy__"

    /// The bubble colour Auto uses on this wallpaper — its theme's `bubbleHex`, the reference app's
    /// `defaultChatColor`. A photo, a plain colour and None have none (see `ChatColorStore.autoColor`).
    var pairedColor: ChatColorSpec? {
        switch self {
        case .gradient(let id): return ChatWallpapers.themeColor(id)
        case .preset(let id):   return WallpaperPreset(id: id).theme?.autoColor
        case .none, .photo, .color, .animated: return nil
        }
    }
}

/// THE DOODLE SHEET, ONCE. It is an ALPHA MASK — white ink on transparent — so this single file
/// serves every theme in both appearances: the shape comes from here, the colour comes from the
/// theme. It is the whole reason a theme is a row of numbers below instead of a pair of 300 KB
/// photographs, and it is how the reference app ships dozens of themes without shipping dozens of
/// pictures.
///
/// It was extracted from the art we already had rather than redrawn, so the six themes render
/// exactly what they rendered before — their grounds and inks were measured out of the same files.
enum ChatPattern {
    static let sheet: UIImage? = Bundle.main.url(forResource: "wp-pattern", withExtension: "png")
        .flatMap { UIImage(contentsOfFile: $0.path) }?
        .withRenderingMode(.alwaysTemplate)
}

/// A `.preset(id)` stored on a chat. It is NOT a second kind of wallpaper any more — it resolves to
/// a theme in `ChatWallpapers` and renders through the same view. The type survives only because
/// chats have these ids written into UserDefaults; nothing new is ever stored as one.
///
/// The list of them is gone with the `WallpaperPresets` enum: it named the same six themes a second
/// time, from when a preset was a bundled JPEG and a gradient was the fallback palette for it.
struct WallpaperPreset: Identifiable, Equatable {
    let id: String        // e.g. "wp-paper"
}

extension WallpaperPreset {
    /// The theme this preset draws. Two ids kept their original names when the art was introduced
    /// (`sunset` is Paper, `mono` is Graphite) and chats have those strings stored, so the mapping is
    /// a table rather than a string operation — a chat set two months ago must still resolve.
    private static let themeIds: [String: String] = [
        "wp-paper": "sunset", "wp-ocean": "ocean", "wp-forest": "forest",
        "wp-dusk": "dusk", "wp-rose": "rose", "wp-graphite": "mono",
    ]
    var theme: WallpaperGradient? { Self.themeIds[id].flatMap { ChatWallpapers.gradient($0) } }
}

// Solid-colour wallpaper choices (the "Wallpaper Color" grid).
enum WallpaperColors {
    static let all: [UInt] = [
        0x0A0A0A, 0x1C1C1E, 0x2C2C2E, 0x3A3A3C,
        0x0E2A47, 0x123B24, 0x3A1E2E, 0x2A2340,
        0xE9E9EE, 0xD6ECFF, 0xDCF3D8, 0xFFE1E6,
    ]
}

/// A built-in theme, stored as NUMBERS. Four corner colours per appearance plus the bubble colour
/// it is paired with. That is the entire definition — there is no artwork for a theme, because
/// `ChatPattern` is shared by all of them and everything else here is a colour. Adding a theme is
/// adding one of these; it costs no app size and no App Store review.
///
/// The hexes USED to be measured rather than chosen: every ground was read out of the JPEG it
/// replaced, three stops a few digits apart, and the narrowness was described here as the design.
/// It is not the design any more — see the rule above `ChatWallpapers.all` for what replaced it and
/// why the readability it was buying does not actually cost the colour.
struct WallpaperGradient: Identifiable, Equatable {
    let id: String
    let name: String
    /// FOUR CORNERS, not a top-to-bottom ramp: top-left, top-right, bottom-left, bottom-right.
    let lightCorners: [UInt]
    let darkCorners: [UInt]
    let tint: Color        // vivid representative colour → the "Apply Wallpaper" button tint
    let bubbleHex: UInt    // the bubble colour this wallpaper is PAIRED with (a "theme" = both)
    /// The doodle sheet over the colour. The nine gradients taken from the reference app are plain,
    /// as they are there; the six of our own keep the pattern.
    var pattern: Bool = true
    /// ⛔ THE REFERENCE APP'S PAIRING, WHERE IT HAS ONE — owner, 2026-09-27: "use their Auto colour
    /// logic, including the matching colour for each wallpaper". Its `Wallpaper.defaultChatColor`
    /// pairs each of its nine gradients with one of its gradient palette colours (Sunset/Blaze →
    /// Ember, Noir → Midnight, Heatmap → Infrared, Aqua → Lagoon, Iridescent → Fluorescent,
    /// Monstera → Basil, Bliss → Sublime, Sky → Sea, Peach → Tangerine), the same values as in
    /// `ChatColors.presets`. Those nine carry it here; our own six have no counterpart there and keep
    /// `bubbleHex`. `bubbleHex` on the nine was their average tint, pale enough on Sky, Bliss and
    /// Peach that white text on it was hard to read.
    var paired: ChatColorSpec? = nil

    /// The bubble colour Auto uses on this wallpaper.
    ///
    /// ⛔ THE REFERENCE'S PAIRING EXACTLY, NEVER A COLOUR OF OUR OWN — owner, 2026-09-27: "for the 9
    /// wallpapers, use the exact chat colour the reference app uses with each; do not create new
    /// colours or change the pairings", and asked, he chose the exact gradient. Its `defaultChatColor`
    /// maps each of its nine gradient wallpapers to a two-stop gradient chat colour (Ember, Midnight,
    /// Infrared, Lagoon, Fluorescent, Basil, Sublime, Sea, Tangerine), and `paired` holds those stops
    /// as its source gives them. An earlier build blended each pair into one flat middle colour on his
    /// "use just one flat colour"; that middle was a colour the reference does not have, so it is gone.
    var autoColor: ChatColorSpec {
        paired ?? ChatColorSpec(colors: [bubbleHex])
    }

    /// The nine colours a 3×3 mesh needs, from the four we store: corners as given, edges as the
    /// blend of the two corners they sit between, centre as the blend of all four. Nine hand-picked
    /// numbers per appearance per theme would be 108 numbers nobody could keep consistent; four
    /// corners is the smallest thing a person can actually design, and the rest is arithmetic.
    func meshColors(_ isDark: Bool) -> [Color] {
        let c = isDark ? darkCorners : lightCorners
        guard c.count == 4 else { return c.map { Color(hex: $0) } }
        let tl = c[0], tr = c[1], bl = c[2], br = c[3]
        let hexes = [tl,               Self.mix(tl, tr), tr,
                     Self.mix(tl, bl), Self.mix(Self.mix(tl, br), Self.mix(tr, bl)), Self.mix(tr, br),
                     bl,               Self.mix(bl, br), br]
        return hexes.map { Color(hex: $0) }
    }

    /// The single colour this theme is "about" — used where one flat colour is all there is room
    /// for (a tiny swatch, a blurred stand-in). The blend of its four corners.
    func flat(_ isDark: Bool) -> Color {
        let c = isDark ? darkCorners : lightCorners
        guard c.count == 4 else { return Color(hex: c.first ?? 0) }
        return Color(hex: Self.mix(Self.mix(c[0], c[1]), Self.mix(c[2], c[3])))
    }

    private static func mix(_ a: UInt, _ b: UInt) -> UInt {
        let r = (((a >> 16) & 0xFF) + ((b >> 16) & 0xFF)) / 2
        let g = (((a >> 8) & 0xFF) + ((b >> 8) & 0xFF)) / 2
        let bl = ((a & 0xFF) + (b & 0xFF)) / 2
        return (r << 16) | (g << 8) | bl
    }

    /// The grid the mesh is drawn on. The interior point is deliberately OFF centre: on a perfect
    /// grid the four colours meet in a symmetrical cross and the result reads as a manufactured
    /// gradient. Moved a little up and to the right, the colours pool unevenly and it reads as
    /// something that was painted.
    static let meshPoints: [SIMD2<Float>] = [
        [0, 0],   [0.5, 0],     [1, 0],
        [0, 0.5], [0.58, 0.42], [1, 0.5],
        [0, 1],   [0.5, 1],     [1, 1],
    ]
}

/// The one place a built-in theme becomes pixels: the ground gradient, with the shared pattern inked
/// over it. Every tile, preview and chat background goes through here, so none of them can drift
/// from the others — which is what the old two-path version (bundled image, else gradient) could not
/// promise, since the two paths did not look alike.
struct GradientWallpaperView: View {
    let g: WallpaperGradient
    let dark: Bool
    var blur: CGFloat = 0

    var body: some View {
        ground
            .overlay { if g.pattern { ink } }
            .blur(radius: blur)
    }

    /// A MESH, not a ramp. The old one was a three-stop LinearGradient between colours a few hex
    /// digits apart, which is a solid colour with extra steps — owner 2026-08-19, holding ours up
    /// against a picker full of colour: "ours looks dead".
    ///
    /// Colour arrives in a wallpaper from two places, and we were using neither. It moves DIAGONALLY
    /// (four corners bleeding into each other, so no two parts of the screen are the same), and it
    /// is SATURATED but even in brightness. That second half is the whole trick and it is the
    /// opposite of what this file used to do: we bought a readable background by draining the colour
    /// out of it, when the way to buy it is to keep every corner at the same lightness and let hue
    /// do the work. A bubble wins against a loud background as long as the background does not also
    /// go light and dark underneath it.
    private var ground: some View {
        MeshGradient(width: 3, height: 3,
                     points: WallpaperGradient.meshPoints,
                     colors: g.meshColors(dark))
    }

    /// The doodles are the GROUND AGAIN, darkened, showing through the pattern's own shape — so a
    /// doodle over the pink corner is pink and the same doodle over the blue corner is blue, and the
    /// texture moves with the colour instead of lying on top of it as one flat grey. That flat grey
    /// ink is the other half of why ours read as dead.
    ///
    /// Color.clear is the layout-defining view and the sheet rides as a CLIPPED overlay, the same
    /// shape the photo wallpaper uses: a bare scaledToFill re-flows when the container height
    /// changes (keyboard open/close) and nudges the composer.
    @ViewBuilder private var ink: some View {
        if let sheet = ChatPattern.sheet {
            ground
                .overlay(dark ? Color.white.opacity(0.10) : Color.black.opacity(0.15))
                .mask {
                    Color.clear
                        .overlay { Image(uiImage: sheet).resizable().scaledToFill() }
                        .clipped()
                }
        }
    }
}

enum ChatWallpapers {
    // BUILT-IN themes: never deletable (they aren't part of the user library at all).
    /// ONE PATTERN, SIX GROUNDS, A LIGHT AND A DARK OF EACH — his instruction, and how the reference
    /// apps actually ship this. Their picker is not a row of different drawings; it is the same
    /// doodle sheet over a row of colours, which is why it reads as one set rather than a collection
    /// somebody accumulated. Ours is now built that way for real: the sheet is `ChatPattern` and
    /// everything below is colour.
    ///
    /// The trick is the contrast, not the drawing. The ground carries the colour, the hairline
    /// doodles carry the texture, and the gap between them is small enough that a message bubble
    /// always wins — which is the whole job of a chat background.
    ///
    /// `sunset` and `mono` kept their ids — a chat that stored either still resolves — and are the
    /// Sunset and Graphite grounds. (`sunset` was called Paper while it was the drained one.)
    /// ⚠️ THE RULE THESE ARE BUILT ON, and it replaces the one that was here.
    ///
    /// The old six were measured out of the JPEGs they replaced, and those had been drained on
    /// purpose so a bubble could win: three stops a few hex digits apart, plus one flat grey ink.
    /// That bought readability by removing the colour, and it looked exactly like that.
    ///
    /// The trade is not real. A background stays readable when its BRIGHTNESS is even, not when its
    /// colour is gone — a bubble loses only where the ground goes light under one half of it and
    /// dark under the other. So every corner of a palette sits inside a narrow lightness band
    /// (about 216-234 in light, 35-47 in dark, on the usual 0.299/0.587/0.114 weighting) while the
    /// HUES are pushed as far apart as they can go. Loud and flat is the target; pale and flat was
    /// the mistake.
    ///
    /// Four corners each, top-left, top-right, bottom-left, bottom-right; the mesh fills in the
    /// rest. Adding a theme is still adding one row here — no asset, no app-size cost, no review.
    /// Graphite deliberately breaks the loudness half and not the flatness half: someone who wants
    /// a quiet chat should have one, and it is the only palette here whose corners are neutral.
    /// What the pickers list: `all` minus the ones the admin panel hid. Read from a view, so the
    /// picker redraws when the panel flips one. A chat already using a hidden one keeps it.
    static var listed: [WallpaperGradient] {
        let hidden = LiveFeatures.shared.wallpapersHidden
        return all.filter { !hidden.contains($0.id) }
    }
    /// ⛔ THE NINE GRADIENTS FIRST, THE SIX PATTERNED ONES AFTER — owner, 2026-09-27: "my new
    /// wallpapers make it first, the old ones make back". Order only; every id is unchanged, so a
    /// chat that already uses one keeps it.
    static let all: [WallpaperGradient] = [
        // ⛔ THE REFERENCE APP'S NINE GRADIENTS — owner, 2026-09-27, with its Set Wallpaper page:
        // "take the nine multi-colour wallpapers and put them in my presets". Read from its source
        // (`Wallpaper+Constants.swift`): each is two colours, a light and a dark pair, on an angle.
        // Converted to our four corners by projecting each corner of a portrait screen onto that
        // angle, so the mesh draws the same ramp. Their names, except "Sunset", which we already
        // have (ours keeps it; theirs is "Blaze"). No doodles, as there.
        .init(id: "g-blaze", name: "Blaze",
              lightCorners: [0xF3DC47, 0xF2CD46, 0xE54F41, 0xE44040],
              darkCorners:  [0xE6CA0F, 0xDEB80F, 0x9F2311, 0x971111],
              tint: Color(hex: 0xEC8E44), bubbleHex: 0xEC8E44, pattern: false,
              paired: .init(colors: [0xE57C00, 0x5E0000])),   // Ember
        .init(id: "g-noir", name: "Noir",
              lightCorners: [0x434356, 0x434356, 0xA5A5B6, 0xA5A5B6],
              darkCorners:  [0x121217, 0x121217, 0x535365, 0x535365],
              tint: Color(hex: 0x747486), bubbleHex: 0x747486, pattern: false,
              paired: .init(colors: [0x2C2C3A, 0x787891])),   // Midnight
        .init(id: "g-heatmap", name: "Heatmap",
              lightCorners: [0xE4384B, 0xF53844, 0x42378F, 0x533788],
              darkCorners:  [0xAA2131, 0xB6202A, 0x362D76, 0x422C6F],
              tint: Color(hex: 0x9C386A), bubbleHex: 0x9C386A, pattern: false,
              paired: .init(colors: [0xF65560, 0x442CED])),   // Infrared
        .init(id: "g-aqua", name: "Aqua",
              lightCorners: [0x0093E9, 0x0093E9, 0x80D0C7, 0x80D0C7],
              darkCorners:  [0x006199, 0x006199, 0x3FAB9F, 0x3FAB9F],
              tint: Color(hex: 0x40B2D8), bubbleHex: 0x40B2D8, pattern: false,
              paired: .init(colors: [0x004066, 0x32867D])),   // Lagoon
        .init(id: "g-iridescent", name: "Iridescent",
              lightCorners: [0xDC7DE6, 0xED82E6, 0x3753E6, 0x4858E6],
              darkCorners:  [0xA010A2, 0xAF0EA4, 0x142790, 0x232592],
              tint: Color(hex: 0x926AE6), bubbleHex: 0x926AE6, pattern: false,
              paired: .init(colors: [0xEC13DD, 0x1B36C6])),   // Fluorescent
        .init(id: "g-monstera", name: "Monstera",
              lightCorners: [0x65CDAC, 0x65CDAC, 0x0A995A, 0x0A995A],
              darkCorners:  [0x236C54, 0x236C54, 0x065632, 0x065632],
              tint: Color(hex: 0x38B383), bubbleHex: 0x38B383, pattern: false,
              paired: .init(colors: [0x2F9373, 0x077343])),   // Basil
        .init(id: "g-bliss", name: "Bliss",
              lightCorners: [0xD8E1FA, 0xD8E1FA, 0xD6A4B5, 0xD6A4B5],
              darkCorners:  [0x8AA1E0, 0x8AA1E0, 0xB65D7B, 0xB65D7B],
              tint: Color(hex: 0xD7C2D8), bubbleHex: 0xD7C2D8, pattern: false,
              paired: .init(colors: [0x6281D5, 0x974460])),   // Sublime
        .init(id: "g-sky", name: "Sky",
              lightCorners: [0xD8EBFD, 0xD8EBFD, 0x9DCCFB, 0x9DCCFB],
              darkCorners:  [0xA0C4E9, 0xA0C4E9, 0x478ACD, 0x478ACD],
              tint: Color(hex: 0xBBDCFC), bubbleHex: 0xBBDCFC, pattern: false,
              paired: .init(colors: [0x498FD4, 0x2C66A0])),   // Sea
        .init(id: "g-peach", name: "Peach",
              lightCorners: [0xFFE0BD, 0xFFE5C2, 0xFCAC92, 0xFCB197],
              darkCorners:  [0xE5B983, 0xEAC28A, 0xBB6144, 0xC06A4B],
              tint: Color(hex: 0xFEC9AA), bubbleHex: 0xFEC9AA, pattern: false,
              paired: .init(colors: [0xDB7133, 0x911231])),   // Tangerine
        .init(id: "sunset", name: "Sunset",
              lightCorners: [0xFFD9C2, 0xFFE7B0, 0xFFC6D4, 0xEBC9F0],
              darkCorners:  [0x3C2119, 0x372A12, 0x361A28, 0x2C1C33],
              tint: Color(hex: 0xF08A5D), bubbleHex: 0xF08A5D),
        .init(id: "ocean", name: "Ocean",
              lightCorners: [0xBEE3FF, 0xC6F1EA, 0xD3DCFF, 0xAFDDF6],
              darkCorners:  [0x12314F, 0x113638, 0x1A2A55, 0x0F2D46],
              tint: Color(hex: 0x3DA1FD), bubbleHex: 0x2E8BF0),
        .init(id: "dusk", name: "Dusk",
              lightCorners: [0xE2CCFA, 0xF6CDEA, 0xCED4FA, 0xEBD2FF],
              darkCorners:  [0x2C1F4E, 0x3E1F44, 0x22224E, 0x341C4A],
              tint: Color(hex: 0x9B6DF3), bubbleHex: 0x8A5CF0),
        .init(id: "forest", name: "Forest",
              lightCorners: [0xCFEFCB, 0xE7F4C2, 0xC4EEDD, 0xDCF2CE],
              darkCorners:  [0x143A25, 0x1E3C1B, 0x113A33, 0x1A3A1F],
              tint: Color(hex: 0x34C76F), bubbleHex: 0x1FA85A),
        .init(id: "mono", name: "Graphite",
              lightCorners: [0xEFEFF2, 0xE6E6EB, 0xF2F1F5, 0xE9E8EE],
              darkCorners:  [0x18181B, 0x131316, 0x1C1C20, 0x141417],
              tint: Color(hex: 0x8E8E93), bubbleHex: 0x3A3A3C),
        .init(id: "rose", name: "Rose",
              lightCorners: [0xFFD2DB, 0xFFE2CE, 0xF9CBE7, 0xFFD8E9],
              darkCorners:  [0x3E1E2B, 0x40261E, 0x351A33, 0x3A1F3C],
              tint: Color(hex: 0xF06792), bubbleHex: 0xE84D86),
    ]

    /// A theme = the paired wallpaper + bubble colour, applied together by a Chat Theme card.
    static func themeColor(_ id: String) -> ChatColorSpec? { gradient(id)?.autoColor }
    static func gradient(_ id: String) -> WallpaperGradient? { all.first { $0.id == id } }
}

// Wallpaper management system (all LOCAL, nothing ever uploaded):
//   • Per-chat ACTIVE wallpaper (UserDefaults "wallpaper.<cid>").
//   • A persistent USER LIBRARY of every gallery photo ever imported — files in
//     ApplicationSupport/Wallpapers/library/<id>.jpg + the ordered id list in UserDefaults.
//     Applying a different wallpaper never deletes library photos; Reset only clears the ACTIVE
//     wallpaper; only an explicit Delete (long-press) removes a library photo.
//   • Deduplication: imports are hashed (SHA256 of the encoded JPEG) — re-importing the same image
//     returns the existing library id instead of a duplicate tile.
//   • Migration: the pre-library per-chat photo ("photo" + Wallpapers/<cid>.jpg) is imported into
//     the library on first read, so nothing the user had disappears.
// Observable so setting a wallpaper re-renders the open chat instantly (live preview in the picker).
// Caches are observation-IGNORED; re-renders are driven by the observed `version` / `libraryIds`.
@Observable final class WallpaperStore {
    static let shared = WallpaperStore()
    private(set) var version = 0
    /// Bubbles, plain messages, or Auto (owner 2026-12-25, `MessageStyle`). Kept here because the
    /// style decides whether a chat's wallpaper is drawn, and everything that draws one already
    /// follows `version`: a switch in Settings reaches every open chat at once.
    private(set) var messageStyle = MessageStyle.stored
    private(set) var libraryIds: [String]                       // user-imported photo ids, newest FIRST
    @ObservationIgnored private var cache: [String: ChatWallpaper] = [:]
    /// ⛔ BOUNDED (perf audit 2026-11-11 S6). A plain dictionary kept every library photo anyone
    /// opened (about 10 MB each, decoded) for the life of the process. A few full pictures fit;
    /// the picker grids use `thumbCache` instead.
    @ObservationIgnored private let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 8
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()
    /// Small decoded copies for picker tiles, made off the main thread (`loadLibraryThumb`).
    @ObservationIgnored private let thumbCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 200
        return c
    }()
    @ObservationIgnored private var hashes: [String: String]   // photo id -> content hash (dedup)
    // GROUP WALLPAPER (owner 2026-10-18), see "Shared group wallpaper" below.
    @ObservationIgnored private var groupShared: [String: String]          // cid -> the group's `wallpaper` field
    @ObservationIgnored private var groupUrlIds: [String: String]          // download link -> local photo id
    @ObservationIgnored private var groupPreview: [String: ChatWallpaper] = [:]
    @ObservationIgnored private var groupPending: [String: ChatWallpaper] = [:]
    @ObservationIgnored private var groupEditing: Set<String> = []
    @ObservationIgnored private var groupLastShown: [String: ChatWallpaper] = [:]
    @ObservationIgnored private var groupFetching: Set<String> = []
    /// S10 (perf audit 2026-11-11): link -> local id, so the SHA256 is made once per link, and the
    /// ids already seen in the photo folder (or being checked) this run, so a chat-list snapshot does
    /// not hash and stat every group photo on the main thread each time a flag changes.
    @ObservationIgnored private var groupPhotoIds: [String: String] = [:]
    @ObservationIgnored private var groupPhotoKnown: Set<String> = []
    // Photos this run imported as NEW files and nothing has kept yet. Only these may be taken back
    // when a picker closes without Apply (a dedup hit returns an older photo that may be in use).
    @ObservationIgnored private var freshImports: Set<String> = []
    // SHARED ONE-TO-ONE WALLPAPER (Fariin Plus sharedWallpaper, owner 2026-11-19), see
    // "Shared one-to-one wallpaper" below.
    @ObservationIgnored private var pairShared: [String: PairWallpaper] = [:]   // cid -> the chat's field
    @ObservationIgnored private var pairOwn: [String: Int64] = [:]              // cid -> `at` this phone chose its own over
    @ObservationIgnored private var pairNoteSeen: [String: Int64] = [:]         // cid -> `at` whose note was shown
    @ObservationIgnored private var pairNoteVisit: [String: Int64] = [:]        // the note stays for this open of the chat
    @ObservationIgnored private var pairPending: [String: ChatWallpaper] = [:]
    @ObservationIgnored private var pairLastShown: [String: ChatWallpaper] = [:]
    @ObservationIgnored private var pairFetching: Set<String> = []

    // (The brightness slider of build 796 is gone, on his word the same day: "low and high is not
    // working, change it completely". The preview has a dark/light button instead, which saves
    // nothing. A stored "wallpaper.brightness.v1" from 796 is simply never read.)

    private init() {
        libraryIds = UserDefaults.standard.stringArray(forKey: "wallpaper.library.v1") ?? []
        hashes = (UserDefaults.standard.dictionary(forKey: "wallpaper.libraryHashes.v1") as? [String: String]) ?? [:]
        groupShared = (UserDefaults.standard.dictionary(forKey: Self.groupSharedKey) as? [String: String]) ?? [:]
        groupUrlIds = (UserDefaults.standard.dictionary(forKey: Self.groupUrlIdsKey) as? [String: String]) ?? [:]
        loadPairs()
    }

    // MARK: - Message style (owner 2026-12-25)

    func setMessageStyle(_ s: MessageStyle) {
        guard s != messageStyle else { return }
        messageStyle = s
        UserDefaults.standard.set(s.rawValue, forKey: MessageStyle.key)
        version &+= 1
    }

    /// Does this chat draw its messages plain? Auto follows the chat's own page: a wallpaper keeps
    /// the bubbles. The official Fariin chat is made of its own cards and keeps them.
    func isPlain(_ cid: String) -> Bool {
        if OfficialChannel.isOfficial(cid) { return false }
        switch messageStyle {
        case .bubbles: return false
        case .plain: return true
        case .auto: return !hasChosenWallpaper(for: cid)
        }
    }

    // MARK: - Active wallpaper (per chat)

    /// Is there anything behind this chat's messages other than the plain app background?
    ///
    /// Read by the bubbles, not by the background: an incoming bubble is a flat colour on the plain
    /// background and a blur material on anything else (see `Theme.receivedStyle`). A solid `.color`
    /// wallpaper counts — it is still a surface the bubble can pick light off, and treating it as
    /// "no wallpaper" would give a chat two different bubble treatments for two things the user
    /// picked from the same screen.
    func hasWallpaper(for cid: String) -> Bool {
        // `isPlain` first: Plain hides every wallpaper, and Auto is only plain where there is none.
        !isPlain(cid) && hasChosenWallpaper(for: cid)
    }

    private func hasChosenWallpaper(for cid: String) -> Bool {
        let w = chosenWallpaper(for: cid)
        // A photo whose file is gone draws as the plain page, so it is no wallpaper here either.
        if case .photo(let id) = w { return photoExists(id) }
        return w != .none
    }

    private func photoExists(_ id: String) -> Bool {
        imageCache.object(forKey: id as NSString) != nil || FileManager.default.fileExists(atPath: Self.libraryURL(id).path)
    }

    /// The wallpaper this chat DRAWS: the chosen one, or none while its messages are plain.
    func wallpaper(for cid: String) -> ChatWallpaper {
        messageStyle == .plain && !OfficialChannel.isOfficial(cid) ? .none : chosenWallpaper(for: cid)
    }

    /// The wallpaper picked for this chat, drawn or not. The picker and the chat colour's Auto read
    /// this one, so turning Plain on and off loses nothing and never changes the chat's colour.
    func chosenWallpaper(for cid: String) -> ChatWallpaper {
        // ⛔ THE FARIIN CHAT NEVER HAS A WALLPAPER — owner, 2026-09-29: "change the wallpaper in
        // Settings and Fariin changes too; the official chat never uses a wallpaper, always the
        // default light/dark". It fell back to the all-chats default like any chat. Answered here,
        // at the one source, so the background, the bubble surfaces, the blur slices and the chat
        // colour's Auto all agree it is the plain page.
        if OfficialChannel.isOfficial(cid) { return .none }
        // owner 2026-10-18: A GROUP'S SHARED WALLPAPER BEATS THIS PHONE'S OWN PICK. While an admin
        // has the picker open, what they are trying comes first; then a change still uploading;
        // then the group's own `wallpaper` field. A group without that field falls through to the
        // per-phone logic below, exactly as before.
        if let p = groupPreview[cid] { return p }
        if let s = groupResolved(cid) { return s }
        // owner 2026-11-19: a ONE-TO-ONE chat's wallpaper set for both people beats this phone's own
        // pick too, unless this phone chose "Use My Own Wallpaper" for that one (pairResolved).
        if let s = pairResolved(cid) { return s }
        if let c = cache[cid] { return c }
        // No per-chat pick → fall back to the all-chats default ("Apply For All Chats").
        // An explicit per-chat "none" is stored as the string "none", so it does NOT fall through.
        // ⛔ THE SETTINGS WALLPAPER IS FOR ONE-TO-ONE CHATS ONLY (owner 2026-11-09): a group or a
        // channel has many people in it, so its wallpaper is set from inside it and nowhere else.
        // Without its own pick (or the group's shared one above) it is the plain page.
        let raw = UserDefaults.standard.string(forKey: Self.key(cid))
            ?? (Self.followsSettings(cid) ? UserDefaults.standard.string(forKey: Self.defaultKey) : nil)
        var w = ChatWallpaper(stored: raw)
        // MIGRATION: legacy per-chat photo → import into the library, rewrite the stored value.
        if case .photo(ChatWallpaper.legacyMarker) = w {
            if let img = UIImage(contentsOfFile: Self.legacyPhotoURL(cid).path),
               let id = addToLibrary(img) {
                w = .photo(id)
                UserDefaults.standard.set(w.stored, forKey: Self.key(cid))
                try? FileManager.default.removeItem(at: Self.legacyPhotoURL(cid))
            } else {
                w = .none
            }
        }
        cache[cid] = w
        return w
    }

    func set(_ w: ChatWallpaper, for cid: String) {
        // A group being edited in the picker: this is a PREVIEW, held in memory only. Apply
        // publishes it to everyone (`publishGroupWallpaper`); closing drops it (`endGroupEdit`).
        if groupEditing.contains(cid) {
            groupPreview[cid] = w
            version &+= 1
            return
        }
        cache[cid] = w
        UserDefaults.standard.set(w.stored, forKey: Self.key(cid))
        if case .photo(let id) = w { freshImports.remove(id) }  // kept now
        version &+= 1                                           // observed → live re-render
    }

    /// Only a one-to-one chat (its id joins two uids with "_") follows the Settings wallpaper.
    static func followsSettings(_ cid: String) -> Bool { cid.contains("_") }

    /// The Settings wallpaper every one-to-one chat without its own falls back to.
    var defaultWallpaper: ChatWallpaper {
        ChatWallpaper(stored: UserDefaults.standard.string(forKey: Self.defaultKey))
    }

    /// Does this chat have its OWN stored pick (vs inheriting the all-chats default)?
    /// The picker needs the raw answer, which `wallpaper(for:)` hides behind its fallback.
    func hasOverride(for cid: String) -> Bool {
        groupShared[cid] != nil || pairApplying(cid) != nil || UserDefaults.standard.string(forKey: Self.key(cid)) != nil
    }

    /// This phone's own stored pick only, not the group's shared one. The chat sheet uses it to
    /// decide what Cancel restores, so it never copies a group's wallpaper into the phone's key.
    func hasOwnPick(for cid: String) -> Bool {
        UserDefaults.standard.string(forKey: Self.key(cid)) != nil
    }

    /// Remove the per-chat pick so this chat follows the all-chats default again.
    func clearOverride(for cid: String) {
        if groupEditing.contains(cid) {
            groupPreview[cid] = nil
            version &+= 1
            return
        }
        cache[cid] = nil
        UserDefaults.standard.removeObject(forKey: Self.key(cid))
        version &+= 1
    }

    /// "Apply For All Chats": the pick becomes the default every chat falls back to.
    ///
    /// ⛔ A CHAT'S OWN WALLPAPER BEATS THE DEFAULT — owner, 2026-09-27: "per-chat custom wallpaper >
    /// global Settings wallpaper; only chats without their own should follow Settings". This used to
    /// delete every chat's own pick, so changing the wallpaper in Settings wiped the one he had set
    /// for one person. Now only the default changes; chats with their own pick keep it.
    ///
    /// `alsoFor`: the chat the button was pressed in, which joins the default rather than keeping a
    /// copy of it. `clearingChatPicks`: the explicit Reset in Settings, which is "plain look
    /// everywhere" and so the one path that still clears every chat's own pick.
    func applyToAllChats(_ w: ChatWallpaper, alsoFor cid: String? = nil, clearingChatPicks: Bool = false) {
        let d = UserDefaults.standard
        if clearingChatPicks {
            for k in d.dictionaryRepresentation().keys
                where k.hasPrefix("wallpaper.") && !k.hasPrefix("wallpaper.library") && k != Self.defaultKey
                    && !k.hasPrefix("wallpaper.group")     // the groups' shared copies are not this phone's picks
                    && !k.hasPrefix("wallpaper.pair") {    // nor the one-to-one shared ones (or this phone's answers to them)
                d.removeObject(forKey: k)
            }
        } else if let cid {
            d.removeObject(forKey: Self.key(cid))
        }
        cache = [:]
        d.set(w.stored, forKey: Self.defaultKey)
        if case .photo(let id) = w { freshImports.remove(id) }  // kept now
        version &+= 1
    }

    // MARK: - Shared group wallpaper
    //
    // ⛔ ONE WALLPAPER FOR THE WHOLE GROUP — owner, 2026-10-18: "only the owner or an admin can
    // change it. When an admin changes it, everyone sees that wallpaper when they enter the group."
    // The group's conversation carries `wallpaper` (firestore.rules: change-info right, or members
    // while "members can edit info" is on). Its value is `ChatWallpaper.stored` for a theme, colour
    // or none, and "u:<download link>" for a photo, which each phone fetches ONCE into the photo
    // folder under an id made from the link (`sharedPhotoId`) and then draws as `.photo(id)`.
    // Until the photo lands the chat keeps what it showed before, then it changes in place.
    // A group that never had one set follows each phone's own pick, as every chat did before.
    // 1:1 chats never read any of this. The bubble colour stays each phone's own.

    /// Called with every chat-list snapshot (`ConversationsRepository`). Groups only.
    func syncGroupWallpapers(_ convs: [Conversation]) {
        // The one-to-one chats' shared wallpapers ride on the same snapshots (owner 2026-11-19).
        syncPairWallpapers(convs)
        var changed = false
        for c in convs where c.isGroup && groupShared[c.id] != c.groupWallpaper {
            groupShared[c.id] = c.groupWallpaper
            changed = true
        }
        // ⛔ FETCHED BEFORE THE CHAT OPENS (owner 2026-11-05: a group or channel with a photo
        // wallpaper opened bare and the photo came a second later). The photo was only fetched by
        // the chat's own first draw, so every open after a sign-in (which wipes the photo folder)
        // or on a new phone waited for the download. Every group photo missing from the folder is
        // asked for here, when the chat list lands; a file check, no decode.
        // S10: each id is looked for on disk once per run, off the main thread; only a missing one
        // is fetched. A fetch that fails forgets the id, so the next snapshot tries again as before.
        var toCheck: [(link: String, id: String)] = []
        for c in convs where c.isGroup {
            guard let raw = c.groupWallpaper, raw.hasPrefix("u:") else { continue }
            let link = String(raw.dropFirst(2))
            let id = groupPhotoId(link)
            guard imageCache.object(forKey: id as NSString) == nil, groupPhotoKnown.insert(id).inserted else { continue }
            toCheck.append((link, id))
        }
        if !toCheck.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                let missing = toCheck.filter { !FileManager.default.fileExists(atPath: Self.libraryURL($0.id).path) }
                guard !missing.isEmpty else { return }
                DispatchQueue.main.async {
                    let store = WallpaperStore.shared
                    for m in missing { store.fetchGroupPhoto(m.link, id: m.id) }
                }
            }
        }
        guard changed else { return }
        UserDefaults.standard.set(groupShared, forKey: Self.groupSharedKey)
        bumpVersionArrived()   // an admin's change, from the snapshot: the open chat crossfades
    }

    /// A VISITOR'S PAGE (owner 2026-11-30: "the visitor page has no wallpaper"). Someone who has not
    /// joined a public group or channel cannot read its document, so its `wallpaper` never reaches
    /// `syncGroupWallpapers`; `publicGroupPreview` carries the same value instead. Taken in exactly
    /// as a chat-list snapshot would, so the page draws it through `groupResolved` like a member's
    /// chat. nil = an older server said nothing: nothing changes. "" = the group has none.
    func noteVisitorWallpaper(_ raw: String?, for cid: String) {
        guard let raw else { return }
        let value: String? = raw.isEmpty ? nil : raw
        guard groupShared[cid] != value else { return }
        groupShared[cid] = value
        UserDefaults.standard.set(groupShared, forKey: Self.groupSharedKey)
        bumpVersionArrived()
    }

    /// A wallpaper that arrives on its own: an admin's or the other person's change from a snapshot,
    /// or a shared photo that finished downloading while the chat is open. Bumped plainly, with no
    /// transaction: `ChatWallpaperBackground` crossfades its own picture, and the "set a wallpaper
    /// for both of you" note animates itself (`ThreadView.sharedWallpaperNotice`), so nothing else
    /// that reads `version` animates with it.
    private func bumpVersionArrived() {
        version &+= 1
    }

    /// The group's wallpaper as this phone can draw it now, or nil to use this phone's own pick.
    private func groupResolved(_ cid: String) -> ChatWallpaper? {
        if let p = groupPending[cid] { return p }
        guard let raw = groupShared[cid] else { return nil }
        guard raw.hasPrefix("u:") else {
            // "p:" names a photo on SOMEBODY ELSE'S phone, meaningless here; never written by the
            // app (a photo goes up as "u:"), so it reads as plain.
            if raw.hasPrefix("p:") || raw == "photo" { return ChatWallpaper.none }
            return ChatWallpaper(stored: raw)
        }
        let link = String(raw.dropFirst(2))
        let id = groupPhotoId(link)
        if libraryImage(id) != nil {
            groupLastShown[cid] = .photo(id)
            return .photo(id)
        }
        fetchGroupPhoto(link, id: id)
        // Still downloading: show the plain page, not this phone's own pick, so the group's photo
        // does not replace a different wallpaper a moment later.
        return groupLastShown[cid] ?? ChatWallpaper.none
    }

    /// The picker is open on a group whose wallpaper this person may change: `set` and
    /// `clearOverride` become a live preview held in memory, nothing saved on the phone.
    func beginGroupEdit(_ cid: String) { groupEditing.insert(cid) }

    /// The picker closed. Any preview goes; Apply has already published what it keeps.
    func endGroupEdit(_ cid: String) {
        groupEditing.remove(cid)
        if groupPreview.removeValue(forKey: cid) != nil { version &+= 1 }
    }

    /// Apply in a group: shown at once on this phone, then (a photo is uploaded first) written to
    /// the group for everyone. On failure the chat goes back to the group's previous wallpaper.
    func publishGroupWallpaper(_ w: ChatWallpaper, for cid: String) {
        let previous = groupShared[cid]
        var image: UIImage? = nil
        if case .photo(let id) = w {
            // The same photo the group already has: nothing to send.
            if let prev = previous, prev.hasPrefix("u:") {
                let link = String(prev.dropFirst(2))
                if (groupUrlIds[link] ?? Self.sharedPhotoId(link)) == id { return }
            }
            guard let img = libraryImage(id) else {
                DiagLog.add("GROUPWP# photo missing id=\(id)")
                Task { @MainActor in ToastNotice.show("Could not set the wallpaper. Try choosing the photo again.") }
                return
            }
            image = img
        } else if previous == w.stored {
            return
        }
        groupPending[cid] = w
        version &+= 1
        Task { @MainActor in
            do {
                var stored = w.stored
                if case .photo(let id) = w, let image {
                    let jpeg = await Task.detached(priority: .userInitiated) {
                        WallpaperStore.sharedUploadJPEG(image)
                    }.value
                    guard let jpeg else { throw CocoaError(.fileWriteUnknown) }
                    let link = try await ChatService.uploadGroupWallpaper(cid: cid, jpeg: jpeg)
                    self.groupUrlIds[link] = id        // this phone already has the picture
                    UserDefaults.standard.set(self.groupUrlIds, forKey: Self.groupUrlIdsKey)
                    stored = "u:" + link
                }
                try await ChatService.setGroupWallpaper(cid: cid, stored: stored, previous: previous)
                self.groupShared[cid] = stored
                UserDefaults.standard.set(self.groupShared, forKey: Self.groupSharedKey)
            } catch {
                // Said, not silent (owner 2026-10-20: the wallpaper just vanished), and the log goes
                // up so the reason can be read.
                let ns = error as NSError
                DiagLog.add("GROUPWP# publish failed cid=\(cid): \(ns.domain) \(ns.code) \(error.localizedDescription)")
                DiagUpload.flag()
                ToastNotice.show("Could not set the wallpaper: \(error.localizedDescription)")
            }
            self.groupPending[cid] = nil
            self.version &+= 1
        }
    }

    /// Fetch a group's photo once into the photo folder (NOT the person's own library list, so
    /// their picker shows only photos they chose). Only Firebase Storage links are fetched.
    private func fetchGroupPhoto(_ link: String, id: String) {
        guard !groupFetching.contains(link), let u = URL(string: link), u.scheme == "https",
              u.host?.lowercased() == "firebasestorage.googleapis.com" else { return }
        groupFetching.insert(link)
        let file = Self.libraryURL(id)
        Task.detached(priority: .utility) {
            // Re-encoded small before it is kept: the photo comes from another person, and its
            // header can claim any size.
            let data = (try? await URLSession.shared.data(from: u).0).flatMap { WallpaperStore.boundedJPEG($0) }
            var saved = false
            if let data {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                saved = (try? data.write(to: file, options: .atomic)) != nil
            }
            await MainActor.run {
                let store = WallpaperStore.shared
                store.groupFetching.remove(link)
                if saved { store.bumpVersionArrived() }   // observed: the open chat crossfades to it
                else {
                    store.groupPhotoKnown.remove(id)   // S10: the next snapshot asks again
                    DiagLog.add("GROUPWP# fetch failed id=\(id)")
                }
            }
        }
    }

    /// ~2000 px JPEG at 0.8 for the shared upload (storage.rules caps it at 8 MB).
    static func sharedUploadJPEG(_ image: UIImage) -> Data? {
        downscale(image, maxDimension: 2000).jpegData(compressionQuality: 0.8)
    }

    /// The local id for a group photo link, hashed once per link per run (S10).
    private func groupPhotoId(_ link: String) -> String {
        if let known = groupUrlIds[link] { return known }
        if let made = groupPhotoIds[link] { return made }
        let made = Self.sharedPhotoId(link)
        groupPhotoIds[link] = made
        return made
    }

    /// A stable local id for a group photo link, the same on every launch.
    private static func sharedPhotoId(_ link: String) -> String {
        "grp-" + SHA256.hash(data: Data(link.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static let groupSharedKey = "wallpaper.groupShared.v1"
    private static let groupUrlIdsKey = "wallpaper.groupUrlIds.v1"

    // MARK: - Shared one-to-one wallpaper (Fariin Plus sharedWallpaper)
    //
    // ⛔ "SET FOR BOTH", owner 2026-11-19. A person with Fariin Plus may give a one-to-one chat ONE
    // wallpaper that both of them see. The chat carries it as `sharedWallpaper` (server-written, see
    // `PairWallpaper` for the shape and why a photo stays end-to-end encrypted). On this phone:
    //   • it beats this phone's own pick, exactly as a group's shared wallpaper does;
    //   • unless this phone chose "Use My Own Wallpaper" (or applied its own) for THAT one: `pairOwn`
    //     holds its `at`, so a newer one set later applies again;
    //   • a photo is fetched once, opened with the chat's keys and kept in the photo folder under an
    //     id made from the chat and the file ("pwp-..."), never in the person's own library list;
    //   • the person who did NOT set it sees one small note in the chat, once per new wallpaper.
    // Anyone may receive one, Plus or not, and sees nothing of Plus. When the setter's Plus ends it
    // stays until someone changes or removes it. The bubble colour stays each phone's own.

    private static let pairSharedKey = "wallpaper.pairShared.v1"
    private static let pairOwnKey = "wallpaper.pairOwn.v1"
    private static let pairNoteKey = "wallpaper.pairNoteSeen.v1"

    private func loadPairs() {
        let d = UserDefaults.standard
        let raw = (d.dictionary(forKey: Self.pairSharedKey) as? [String: [String: Any]]) ?? [:]
        pairShared = raw.compactMapValues { PairWallpaper($0) }
        pairOwn = ((d.dictionary(forKey: Self.pairOwnKey) as? [String: NSNumber]) ?? [:]).mapValues { $0.int64Value }
        pairNoteSeen = ((d.dictionary(forKey: Self.pairNoteKey) as? [String: NSNumber]) ?? [:]).mapValues { $0.int64Value }
    }

    private func persistPairs() {
        let d = UserDefaults.standard
        d.set(pairShared.mapValues { $0.asDict }, forKey: Self.pairSharedKey)
        d.set(pairOwn.mapValues { NSNumber(value: $0) }, forKey: Self.pairOwnKey)
        d.set(pairNoteSeen.mapValues { NSNumber(value: $0) }, forKey: Self.pairNoteKey)
    }

    /// From every chat-list snapshot, with the groups' (`syncGroupWallpapers`). One-to-one chats only.
    /// A chat that is not in this snapshot keeps what was known; one that is, without the field, has
    /// none any more.
    private func syncPairWallpapers(_ convs: [Conversation]) {
        var changed = false
        // A message request never draws, or fetches, the stranger's shared wallpaper (bug hunt J-13).
        // Accepting it makes the next snapshot take the wallpaper as usual.
        func shared(_ c: Conversation) -> PairWallpaper? {
            MessageRequests.stance(c) == .incoming ? nil : c.pairWallpaper
        }
        for c in convs where !c.isGroup && SharedWallpaperService.isPairChat(c.id) && pairShared[c.id] != shared(c) {
            // A shared photo replaced or removed: its opened copy does not stay on the phone.
            if let old = pairShared[c.id], old.isPhoto, old.w != shared(c)?.w {
                let oldId = Self.pairPhotoId(c.id, old.w)
                imageCache.removeObject(forKey: oldId as NSString)
                try? FileManager.default.removeItem(at: Self.libraryURL(oldId))
            }
            if let s = shared(c) {
                pairShared[c.id] = s
                // A new photo that this phone will show: fetched now, before the chat is opened.
                if s.isPhoto, pairOwn[c.id] != s.at,
                   !FileManager.default.fileExists(atPath: Self.libraryURL(Self.pairPhotoId(c.id, s.w)).path) {
                    fetchPairPhoto(c.id, s)
                }
            } else {
                pairShared.removeValue(forKey: c.id)
                pairOwn.removeValue(forKey: c.id)
                pairNoteVisit.removeValue(forKey: c.id)
            }
            pairLastShown.removeValue(forKey: c.id)
            changed = true
        }
        guard changed else { return }
        persistPairs()
        bumpVersionArrived()   // the other person's change, from the snapshot
    }

    /// The chat's shared wallpaper as this phone can draw it now, or nil to use this phone's own.
    private func pairResolved(_ cid: String) -> ChatWallpaper? {
        if let p = pairPending[cid] { return p }
        guard let s = pairApplying(cid) else { return nil }
        guard s.isPhoto else {
            // A theme, colour or animated wallpaper: the same id draws the same on both phones. An
            // id this version does not know reads as plain, as a group's does.
            return ChatWallpaper(stored: s.w)
        }
        let id = Self.pairPhotoId(cid, s.w)
        if libraryImage(id) != nil {
            pairLastShown[cid] = .photo(id)
            return .photo(id)
        }
        fetchPairPhoto(cid, s)
        // Still on its way: what the chat showed before (this phone's own the first time), then the
        // photo in place when it lands.
        return pairLastShown[cid]
    }

    /// The shared wallpaper this phone shows in this chat now (not one it chose its own over).
    func pairApplying(_ cid: String) -> PairWallpaper? {
        guard let s = pairShared[cid], pairOwn[cid] != s.at else { return nil }
        return s
    }

    /// The chat's shared wallpaper, whether or not this phone shows it (the setter's Remove for Both).
    func pairSharedInfo(_ cid: String) -> PairWallpaper? { pairShared[cid] }

    /// The note "<Name> set a wallpaper for both of you": for the person who did not set it, once
    /// per new wallpaper. Shown for the whole of the open in which it first appears.
    func pairNote(_ cid: String, me: String) -> PairWallpaper? {
        guard !me.isEmpty, let s = pairApplying(cid), s.by != me else { return nil }
        if pairNoteVisit[cid] == s.at { return s }
        return pairNoteSeen[cid] == s.at ? nil : s
    }

    /// The note is on screen: it counts as seen, and stays until this chat is left.
    func pairNoteShown(_ cid: String, at: Int64) {
        guard pairNoteVisit[cid] != at else { return }
        pairNoteVisit[cid] = at
        pairNoteSeen[cid] = at
        persistPairs()
    }

    /// The chat was left: a note already seen does not come back.
    func endPairNoteVisit(_ cid: String) {
        if pairNoteVisit.removeValue(forKey: cid) != nil { version &+= 1 }
    }

    /// "Use My Own Wallpaper" (and applying one's own in the picker): this phone shows its own pick
    /// in this chat until somebody sets a new one for both.
    func useOwnWallpaper(for cid: String) {
        guard let s = pairShared[cid] else { return }
        pairOwn[cid] = s.at
        pairNoteSeen[cid] = s.at
        pairNoteVisit.removeValue(forKey: cid)
        pairLastShown.removeValue(forKey: cid)
        persistPairs()
        version &+= 1
    }

    /// "Set for Both": shown here at once, then (a photo sealed and uploaded first) written to the
    /// chat for both by the server. On failure the chat goes back to what it showed and says so.
    func publishPairWallpaper(_ w: ChatWallpaper, for cid: String, me: String) {
        var image: UIImage? = nil
        switch w {
        case .none: return
        case .photo(let id):
            guard let img = libraryImage(id) else {
                DiagLog.add("PAIRWP# photo missing id=\(id)")
                Task { @MainActor in ToastNotice.show("Could not set the wallpaper. Try choosing the photo again.") }
                return
            }
            image = img
            freshImports.remove(id)   // kept now
        default: break
        }
        pairPending[cid] = w
        version &+= 1
        Task { @MainActor in
            // What the chat carried before, so setting the same wallpaper again writes no notice.
            let before = self.pairShared[cid]?.w
            do {
                var jpeg: Data? = nil
                if let image {
                    jpeg = await Task.detached(priority: .userInitiated) { WallpaperStore.sharedUploadJPEG(image) }.value
                    guard jpeg != nil else { throw CocoaError(.fileWriteUnknown) }
                }
                let s = try await SharedWallpaperService.set(stored: w.stored, jpeg: jpeg, cid: cid, me: me)
                if let jpeg, s.isPhoto {
                    // This phone has the picture already: kept under the shared id, nothing to fetch.
                    let file = Self.libraryURL(Self.pairPhotoId(cid, s.w))
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                             withIntermediateDirectories: true)
                    try? jpeg.write(to: file, options: .atomic)
                }
                self.pairShared[cid] = s
                self.pairOwn.removeValue(forKey: cid)
                self.pairNoteSeen[cid] = s.at
                self.pairLastShown.removeValue(forKey: cid)
                self.persistPairs()
                // The pill both people see ("You set a new wallpaper for this chat"), owner 2026-11-20.
                if before != s.w {
                    Task { await ChatService.notePairWallpaper(cid: cid, removed: false) }
                }
            } catch {
                let ns = error as NSError
                DiagLog.add("PAIRWP# set failed: \(ns.domain) \(ns.code) \(error.localizedDescription)")
                ToastNotice.show("Could not set the wallpaper for both of you. Try again.")
            }
            self.pairPending[cid] = nil
            self.version &+= 1
        }
    }

    /// "Remove for Both", the setter only: the chat goes back to each phone's own wallpaper.
    func removePairWallpaper(for cid: String) {
        Task { @MainActor in
            do {
                if try await SharedWallpaperService.remove(cid: cid) {
                    self.pairShared.removeValue(forKey: cid)
                    self.pairOwn.removeValue(forKey: cid)
                    self.pairLastShown.removeValue(forKey: cid)
                    self.persistPairs()
                    self.version &+= 1
                    // Only when the server took one off: one notice per change (owner 2026-11-20).
                    Task { await ChatService.notePairWallpaper(cid: cid, removed: true) }
                }
            } catch {
                let ns = error as NSError
                DiagLog.add("PAIRWP# remove failed: \(ns.domain) \(ns.code) \(error.localizedDescription)")
                ToastNotice.show("Could not remove the wallpaper. Try again.")
            }
        }
    }

    /// Fetch the sealed photo once, open it with the chat's keys, keep it in the photo folder. A
    /// fetch that fails is not tried again for a minute (the chat asks on every draw).
    private func fetchPairPhoto(_ cid: String, _ s: PairWallpaper) {
        let id = Self.pairPhotoId(cid, s.w)
        guard let meta = s.encMeta, let path = s.storagePath(cid), pairFetching.insert(id).inserted else { return }
        let file = Self.libraryURL(id)
        Task.detached(priority: .utility) {
            // Re-encoded small before it is kept: the other person chose this photo.
            let plain = await SharedWallpaperService.fetchPhoto(path: path, cid: cid, meta: meta)
                .flatMap { WallpaperStore.boundedJPEG($0) }
            var saved = false
            if let plain {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                saved = (try? plain.write(to: file, options: .atomic)) != nil
                // The other person's photo, opened: never into an iCloud backup (bug hunt J-35).
                if saved {
                    var u = file
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try? u.setResourceValues(values)
                }
            }
            await MainActor.run {
                let store = WallpaperStore.shared
                if saved {
                    store.pairFetching.remove(id)
                    store.bumpVersionArrived()   // observed: the open chat crossfades to it
                } else {
                    DiagLog.add("PAIRWP# fetch failed id=\(id)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { WallpaperStore.shared.pairFetching.remove(id) }
                }
            }
        }
    }

    /// A stable local id for a chat's shared photo, the same on every launch.
    private static func pairPhotoId(_ cid: String, _ w: String) -> String {
        "pwp-" + SHA256.hash(data: Data((cid + "|" + w).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - User photo library (persistent history; local only)

    func libraryImage(_ id: String) -> UIImage? {
        if let c = imageCache.object(forKey: id as NSString) { return c }
        guard let src = CGImageSourceCreateWithURL(Self.libraryURL(id) as CFURL, nil),
              let img = Self.boundedDecode(src, maxPixel: 2000) else { return nil }
        imageCache.setObject(img, forKey: id as NSString, cost: Self.cost(img))
        return img
    }

    /// Decode a wallpaper photo no larger than `maxPixel` on its long side. Shared photos come
    /// from other people, so a header claiming 30000x30000 must never reach a full decode: those
    /// are refused, the rest are downsampled by ImageIO straight to screen size.
    static func boundedDecode(_ src: CGImageSource, maxPixel: Int) -> UIImage? {
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            guard w > 0, h > 0, w * h <= 80_000_000 else { return nil }
        }
        let opts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts).map { UIImage(cgImage: $0) }
    }

    /// A fetched shared photo as a 1600 px JPEG (the size our own imports are kept at), or nil
    /// when it is not a picture or claims a silly size.
    static func boundedJPEG(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = boundedDecode(src, maxPixel: 1600) else { return nil }
        return img.jpegData(compressionQuality: 0.85)
    }

    private static func cost(_ img: UIImage) -> Int {
        Int(img.size.width * img.scale * img.size.height * img.scale * 4)
    }

    /// A tile's picture if it was made already. See `loadLibraryThumb`.
    func libraryThumb(_ id: String) -> UIImage? { thumbCache.object(forKey: id as NSString) }

    /// A small copy of a library photo for a picker tile: decoded by ImageIO straight from the
    /// stored file at tile size, off the main thread, never the 1600 px picture drawn into a square.
    func loadLibraryThumb(_ id: String, maxPixel: Int = 360) async -> UIImage? {
        if let hit = libraryThumb(id) { return hit }
        let url = Self.libraryURL(id)
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            let opts = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ] as CFDictionary
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts).map { UIImage(cgImage: $0) }
        }.value
        if let img { thumbCache.setObject(img, forKey: id as NSString) }
        return img
    }

    // Import a gallery photo into the library (downscaled JPEG). Content-hash dedup: importing the
    // same image again returns the EXISTING id — no duplicate tiles, and the id (identity) is what
    // makes "same photo re-applied" and "different photo picked" distinguishable.
    @discardableResult
    func addToLibrary(_ image: UIImage) -> String? {
        guard let p = Self.prepareForLibrary(image) else { return nil }
        return addPrepared(p)
    }

    /// 2026-09-24 audit: THE HEAVY HALF OF AN IMPORT, callable off the main thread. Decode,
    /// downscale, JPEG encode and hash of a full-size camera photo ran inside `MainActor.run` and
    /// froze the picker on a 48MP image. The pickers now run this in a detached task (as the profile
    /// photo pipeline does) and hop to the main actor only for `addPrepared`, which touches state.
    /// Immutable once built, so handing it from the detached task to the main actor is safe.
    struct LibraryImport: @unchecked Sendable { let scaled: UIImage; let data: Data; let hash: String }

    static func prepareForLibrary(_ image: UIImage) -> LibraryImport? {
        let scaled = downscale(image, maxDimension: 1600)
        guard let data = scaled.jpegData(compressionQuality: 0.85) else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return LibraryImport(scaled: scaled, data: data, hash: hash)
    }

    func addPrepared(_ p: LibraryImport) -> String? {
        let scaled = p.scaled, data = p.data, hash = p.hash
        if let existing = hashes.first(where: { $0.value == hash })?.key,
           libraryIds.contains(existing) {
            return existing                                      // duplicate import → reuse
        }
        let id = UUID().uuidString
        let url = Self.libraryURL(id)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        imageCache.setObject(scaled, forKey: id as NSString, cost: Self.cost(scaled))
        hashes[id] = hash
        libraryIds.insert(id, at: 0)                             // newest first (observed → picker updates)
        freshImports.insert(id)
        persistLibrary()
        return id
    }

    // Delete a USER-IMPORTED wallpaper from the library (built-ins are not in the library and can
    // never be deleted). Chats still pointing at it fall back gracefully to the default background.
    func deleteFromLibrary(_ id: String) {
        // Every chat and the default that used this photo go back to no wallpaper, so none keeps
        // pointing at a missing file. A chat's own pick becomes "none"; the default key is removed.
        let d = UserDefaults.standard
        let p = ChatWallpaper.photo(id).stored
        for (k, v) in d.dictionaryRepresentation() where k.hasPrefix("wallpaper.") && (v as? String) == p {
            if k == Self.defaultKey { d.removeObject(forKey: k) } else { d.set(ChatWallpaper.none.stored, forKey: k) }
        }
        cache = [:]
        freshImports.remove(id)
        libraryIds.removeAll { $0 == id }
        hashes.removeValue(forKey: id)
        imageCache.removeObject(forKey: id as NSString)
        thumbCache.removeObject(forKey: id as NSString)
        try? FileManager.default.removeItem(at: Self.libraryURL(id))
        persistLibrary()
        version &+= 1
    }

    /// Is this photo stored anywhere: a chat's own pick, the default, or a group photo this phone sent?
    func isInUse(_ id: String) -> Bool {
        let p = ChatWallpaper.photo(id).stored
        for (k, v) in UserDefaults.standard.dictionaryRepresentation()
            where k.hasPrefix("wallpaper.") && (v as? String) == p { return true }
        return groupUrlIds.values.contains(id)
    }

    /// Take back a photo a picker imported but did not keep: only one this run newly created and
    /// that nothing stored points at.
    func discardUnkept(_ id: String) {
        guard freshImports.contains(id), !isInUse(id) else { return }
        deleteFromLibrary(id)
    }

    /// SIGN-OUT (audit 2026-09-24). Everything here is a plain device-wide key or file, so the next
    /// account to sign in on this phone got the last one's imported photos in its picker and the
    /// last one's wallpaper behind its chats. Clears the per-chat picks, the all-chats default, the
    /// library list and the library files. Called from `SessionWipe`.
    func reset() {
        let d = UserDefaults.standard
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("wallpaper.") {
            d.removeObject(forKey: k)
        }
        try? FileManager.default.removeItem(at: Self.base.appendingPathComponent("Wallpapers"))
        cache = [:]
        imageCache.removeAllObjects()
        thumbCache.removeAllObjects()
        hashes = [:]
        libraryIds = []
        groupShared = [:]; groupUrlIds = [:]; groupPreview = [:]; groupPending = [:]
        groupEditing = []; groupLastShown = [:]; freshImports = []
        groupPhotoKnown = []   // S10: the photo folder is gone, so every id is looked for again
        pairShared = [:]; pairOwn = [:]; pairNoteSeen = [:]; pairNoteVisit = [:]
        pairPending = [:]; pairLastShown = [:]; pairFetching = []
        version &+= 1
    }

    private func persistLibrary() {
        UserDefaults.standard.set(libraryIds, forKey: "wallpaper.library.v1")
        UserDefaults.standard.set(hashes, forKey: "wallpaper.libraryHashes.v1")
    }

    // MARK: - Paths / helpers

    private static func key(_ cid: String) -> String { "wallpaper.\(cid)" }
    static let defaultKey = "wallpaper.__default__"   // the all-chats fallback
    private static var base: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    private static func libraryURL(_ id: String) -> URL {
        base.appendingPathComponent("Wallpapers/library/\(id).jpg")
    }
    private static func legacyPhotoURL(_ cid: String) -> URL {
        let safe = cid.replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent("Wallpapers/\(safe).jpg")
    }
    private static func downscale(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let w = image.size.width, h = image.size.height
        let m = max(w, h)
        guard m > maxDimension else { return image }
        let scale = maxDimension / m
        let size = CGSize(width: w * scale, height: h * scale)
        let fmt = UIGraphicsImageRendererFormat.default()
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// The wallpaper layer that sits behind a chat's messages. `.none` renders the plain app
// background (so nothing changes for chats without a wallpaper). A photo is dimmed in DARK MODE
// ONLY, by the reference app's 0.20 — see the overlay below for both numbers and why light mode
// now gets nothing.
/// ⛔ HOW DARK THE WALLPAPER IS (owner 2026-11-07: "a feature so the user can make the wallpaper
/// low brightness"). One amount for every chat's wallpaper on this phone, set from the wallpaper
/// preview's slider: 0 = as it is, up to `max` = black laid over it at that opacity.
enum WallpaperDim {
    static let key = "wallpaperDim.v1"
    static let max: Double = 0.7
}

struct ChatWallpaperBackground: View {
    let cid: String
    @AppStorage(WallpaperDim.key) private var dim: Double = 0
    /// False only when this is being RENDERED TO AN IMAGE as the source for the incoming-bubble
    /// blur (see `WallpaperBlur`): the reference app blurs the undimmed wallpaper and does all its
    /// darkening in the wash, so blurring our photo scrim in first would darken a bubble twice.
    /// On screen this is always true and nothing about the picture changes.
    var includesScrim: Bool = true
    /// The box the photo solves its fill against, when it must not be the container's.
    ///
    /// nil keeps the old behaviour — fill whatever you are given — which is right for the places
    /// that draw this at their own size: the colour picker's preview, the chat peek platter, the
    /// announcements channel. Only the full-screen chat passes a size, and it passes the window's.
    var pictureSize: CGSize? = nil
    @Environment(\.colorScheme) private var scheme
    private var store: WallpaperStore { .shared }

    var body: some View {
        // The owner's dimness on top of any real wallpaper (not the plain background); never on the
        // copy rendered for the bubble blur, which is dimmed by the wash instead.
        let isNone: Bool = { if case .none = store.wallpaper(for: cid) { return true }; return false }()
        let key = pictureKey
        // ⛔ A NEW PICTURE CROSSFADES OVER THE OLD ONE (0.3s), keyed on WHICH picture is drawn, so a
        // version bump for another chat, a light ↔ dark switch or the first frame move nothing.
        ZStack {
            picture
                .id(key)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.3), value: key)
        .overlay(includesScrim && !isNone && dim > 0
                 ? Color.black.opacity(min(WallpaperDim.max, dim)) : Color.clear)
    }

    /// Which picture `picture` draws, as a value: the wallpaper, and for a photo whether its file
    /// has landed (it draws the plain background until it has).
    private var pictureKey: String {
        let _ = store.version
        let w = store.wallpaper(for: cid)
        if store.isPlain(cid) { return "plain" }   // its own page colour; a change of style crossfades too
        if case .photo(let id) = w { return "photo:\(id):\(store.libraryImage(id) != nil)" }
        return String(describing: w)
    }

    @ViewBuilder private var picture: some View {
        let dark = scheme == .dark
        let _ = store.version   // observe: re-render when the wallpaper is changed live from the picker
        switch store.wallpaper(for: cid) {
        case .none:
            if store.isPlain(cid) { Color(hex: PlainMetrics.page(dark: dark)) } else { Theme.bg(dark) }
        case .gradient(let id):
            if let g = ChatWallpapers.gradient(id) {
                GradientWallpaperView(g: g, dark: dark)
            } else {
                Theme.bg(dark)
            }
        case .photo(let id):
            if let img = store.libraryImage(id) {
                // Color.clear is the layout-defining view (size-neutral, fills like the .none color
                // case) and the photo rides as a CLIPPED overlay. A bare scaledToFill Image re-flows
                // when the container height changes (keyboard open/close), which nudged the composer;
                // clipping the overlay keeps the fill from ever feeding layout back, so it's rock-stable.
                //
                // ⛔ AND THE PICTURE IS SOLVED AGAINST THE WINDOW, TOP-ANCHORED — owner, 2026-08-26:
                // with the keyboard up, tapping "+" or the GIF button made the wallpaper jump.
                //
                // Clipping stopped the photo feeding layout back OUT, but it did not stop layout
                // feeding IN. `scaledToFill` solves against the box it is offered, and that box was
                // the container — so every time the container's height changed (the keyboard
                // leaving while the attach panel arrives is two height changes in one transition)
                // the fill re-solved and the visible crop slid. Nothing was animating it; it was a
                // different crop of the same photo each pass.
                //
                // ⚠️ IT WAS ALSO A DISAGREEMENT WITH THE BUBBLES. `WallpaperBlur.renderWallpaper`
                // makes the blurred picture at `windowFrame` size, and every incoming bubble shows a
                // SLICE of that picture positioned in window coordinates. While the on-screen photo
                // was cropped to a shorter container, the bubbles were cut from a crop that was not
                // the one on screen. One constant box fixes both: the picture is the window's, so
                // the slices and the wallpaper are the same picture again.
                //
                // Top-anchored because the container is pinned to the window's top edge and only its
                // BOTTOM moves; centring would push the photo up by half of every height change.
                Color.clear
                    .overlay(alignment: .top) {
                        let picture = Image(uiImage: img).resizable().scaledToFill()
                        if let pictureSize {
                            picture.frame(width: pictureSize.width, height: pictureSize.height)
                        } else {
                            picture
                        }
                    }
                    .clipped()
                    // ⛔ THEIR NUMBERS, READ FROM THEIR SOURCE — his order 2026-08-24 after asking for
                    // the exact amounts rather than for an eyeball match.
                    //
                    //   light   nothing at all
                    //   dark    black at 0.20   (`dimmingView.backgroundColor = .ows_blackAlpha20`,
                    //                            applied only when the dark theme is on)
                    //
                    // ⚠️ THE LIGHT-MODE CHANGE IS NOT A BRIGHTNESS CHANGE, IT IS A REMOVAL. Ours laid
                    // white at 0.14 over a light-mode photo, which does not darken a picture, it fades
                    // it — the washed-out look in daylight. They lay nothing over it, so the photo is
                    // the photo. The old comment justified the scrim by bubble readability; theirs
                    // solves that in the BUBBLE instead, which is the wallpaper-slice wash we already
                    // ported, so the same job is not wanted twice.
                    //
                    // Dark goes 0.28 → 0.20, so the picture is 40% less dimmed than it was.
                    //
                    // ⚠️ Theirs is also a per-chat switch the user can turn off, defaulting on. Not
                    // built here — he asked for the amount, not the setting.
                    .overlay(includesScrim && dark ? Color.black.opacity(0.20) : Color.clear)
            } else {
                Theme.bg(dark)   // photo deleted from the library → fall back gracefully
            }
        case .color(let hex):
            Color(hex: hex)
        case .animated(let id):
            // A moving wallpaper (owner 2026-11-06). Nothing over it uses a still picture of it:
            // `WallpaperBlur` hands out none, so incoming bubbles and pills take the live blur.
            if let a = AnimatedWallpapers.find(id) {
                AnimatedWallpaperView(wallpaper: a, dark: dark)
            } else {
                Theme.bg(dark)
            }
        case .preset(let id):
            // ⚠️ NO SCRIM ON A BUILT-IN, and that is a decision rather than an omission.
            // The scrim exists because an imported gallery photo can be anything — a white
            // beach, a face, a screenshot — and bubbles have to survive it. A built-in is
            // not anything: it is a flat ground with hairline doodles at a contrast chosen
            // so the bubbles already win, and it carries a light AND a dark palette so it
            // never needs correcting toward the scheme. Washing 28% black over that only
            // removes the pattern it was made for. See `ChatWallpapers`.
            if let g = WallpaperPreset(id: id).theme {
                GradientWallpaperView(g: g, dark: dark)
            } else {
                Theme.bg(dark)
            }
        }
    }
}
