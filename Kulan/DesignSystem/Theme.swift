import SwiftUI
import UIKit

// Design tokens ported from the RN colors.ts (one deep-contrast theme for both modes).
extension Color {
    init(hex: UInt) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xff) / 255,
            green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255,
            opacity: 1
        )
    }

    /// ⛔ THE ONE ACTION COLOUR: BLACK ON LIGHT, WHITE ON DARK — owner 2026-10-31 (reverses 10-26's
    /// blue: "you cannot use two colours, we stay black"). Anything tapped to ACT and anything that
    /// shows loading: main buttons (Save, Continue, Join, Send), links, the compose pen, picked
    /// checkmarks, spinners. Red stays for danger. NOT for chat bubbles, the verified badge, read
    /// ticks, story rings, charts or colour pickers: those keep their own colours.
    static let fariinAction = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .white : .black })
    /// Text and icons ON a filled `fariinAction` button: white on light, black on dark.
    static let onFariinAction = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })
    /// The old Fariin blue, for data only (group statistics charts), never for a control.
    static let chartBlue = Color(hex: 0x2392FE)
}

extension UIColor {
    /// `Color.fariinAction` for UIKit.
    static let fariinAction = UIColor { $0.userInterfaceStyle == .dark ? .white : .black }
    static let onFariinAction = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
}

// App-wide appearance override (persisted in UserDefaults via @AppStorage).
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum Theme {
    static func bg(_ dark: Bool) -> Color { dark ? Color(hex: 0x121214) : Color(hex: 0xFFFFFF) }
    static func bgSecondary(_ dark: Bool) -> Color { dark ? Color(hex: 0x121214) : Color(hex: 0xF2F2F7) }
    static func card(_ dark: Bool) -> Color { dark ? Color(hex: 0x26262B) : Color(hex: 0xFFFFFF) }
    // Light received-bubble = F2F2F2, the owner's exact pick (2026-07-31 screenshot). Must stay in
    // lock-step with BubblePalette.receivedFill or text rows and media rows show two grays.
    static func received(_ dark: Bool) -> Color { dark ? Color(hex: 0x26262B) : Color(hex: 0xF2F2F2) }

    /// THE SURFACE BEHIND A BUBBLE THAT IS NOT MINE, decided once and read by both render paths.
    ///
    /// Without a wallpaper it is `received` and nothing has changed. With one it is `.material` —
    /// **the system's own blur**, `UIBlurEffect` in UIKit and `Material` in SwiftUI. Reduce
    /// Transparency wins over all of it and must be checked first: the plain theme background, not
    /// the received grey, because the grey is a bubble-on-background colour and there is a picture
    /// here instead.
    ///
    /// ⛔ **IT IS THE SLICE AGAIN — OWNER, 2026-09-02: "Plz restore my custom blur i dont like it
    /// apple type". THIS SURFACE HAS NOW FLIPPED THREE TIMES; DO NOT FLIP IT A FOURTH WITHOUT HIS
    /// WORD IN HIS OWN SENTENCE.**
    ///
    /// The slice is an image of the wallpaper rendered once, gaussian-blurred at radius 20, washed
    /// with 80% black in dark / two white passes in light, then vibrance and +0.4 exposure — every
    /// bubble showing its own part of that one picture, repositioned on each scroll tick. Earlier
    /// the same day this returned `.material` (the system blur) on his ask for the Apple look; he
    /// saw it on his phone and wanted this back. **The slice is darker, flatter and more opaque
    /// than a system material, and that is the thing he likes about it.**
    ///
    /// ⚠️ **`.material` IS THE FALLBACK AGAIN, NOT THE SURFACE.** It is what a bubble gets when a
    /// wallpaper is present but no slice could be made for it — a preview platter that is not the
    /// size of the window, or a render that failed. It is an approximation, kept only so those
    /// places still read as "on a wallpaper" rather than going flat.
    ///
    /// ⚠️ **PAIRED WITH `WallpaperBlur.enabled`.** This asks for a slice; that decides whether one
    /// is ever built. Change one without the other and every incoming bubble goes flat grey.
    enum ReceivedSurface: Equatable {
        case flat(Color)
        case slice(WallpaperBlurState)
        case material
    }

    static func receivedSurface(_ dark: Bool, onWallpaper: Bool,
                                blur: WallpaperBlurState?) -> ReceivedSurface {
        guard onWallpaper else { return .flat(received(dark)) }
        if UIAccessibility.isReduceTransparencyEnabled { return .flat(bg(dark)) }
        if let blur { return .slice(blur) }
        return .material
    }

    /// THE FALLBACK SURFACE, for the case where a wallpaper is present and no slice could be built
    /// for it. Since the slice came back (2026-09-02) this is not what an incoming bubble normally
    /// wears — see `receivedSurface`.
    ///
    /// ⚠️ ONE WEIGHT, and it does NOT match the two-weight pair the SwiftUI preview platters use.
    /// That is deliberate and it is only safe because this is a fallback: the UIKit view that reads
    /// it (`BubbleFillView`) has no `dark` to branch on, and inventing a trait lookup for a surface
    /// that should never render would be a mechanism with no user. If this ever becomes the normal
    /// surface again, it has to grow the `dark` argument the preview path already takes, or a chat
    /// will draw two different greys in one conversation — that mismatch has shipped here once.
    ///
    /// ⚠️ `VoicePlayDiscControl` also reads this for the play disc's own blur. The disc turns to a
    /// blur on ANY blurred wallpaper surface (`BubbleFill.isWallpaperBlur` — the slice included),
    /// so on a slice bubble this material samples the slice's pixels and lands as a lighter patch
    /// of it, which is exactly the disc he asked for.
    static var receivedBlurStyle: UIBlurEffect.Style { .systemUltraThinMaterial }
    /// ⛔ THE LIGHT WASH OVER THAT MATERIAL (owner 2026-11-11, build 1149: "when using a live
    /// animation wallpaper, bubbles become dark when using light mode"). A moving wallpaper has no
    /// still picture to cut slices from, so its incoming bubbles wear the material, and an ultra-thin
    /// material over a dark purple theme stays dark purple-grey under the light theme's dark text.
    /// The slice the still wallpapers use is washed white in light mode (40% white, then 16% white
    /// lighten, `WallpaperPictureWork.blurred`); this is the same wash on the live blur, about one
    /// half white. Dark mode adds nothing: the material is already the dark frosted look. A dynamic
    /// colour, so a light/dark switch re-resolves it on the spot.
    static let receivedMaterialWash = UIColor { t in
        t.userInterfaceStyle == .dark ? .clear : UIColor(white: 1, alpha: 0.5)
    }
    static var receivedMaterial: Material { .ultraThin }

    /// THE RIM ON AN INCOMING BUBBLE OVER A WALLPAPER. Incoming only, wallpaper only; outgoing
    /// never gets one. White at 20% in dark, BLACK at 30% in light — the reference app's own pair,
    /// where the light-mode rim is a shadow rather than a highlight, read from their source on
    /// 2026-08-23.
    ///
    /// ⛔ **THIS PAIR IS RESTORED AND THE WHOLE APPLE EXPERIMENT IS NOW UNDONE — owner, 2026-09-02,
    /// ringed in red: "remove my apple white stick line restore my custom white line".** The
    /// morning's Apple-look change (build 724) had two halves, the system-material surface and a
    /// white-in-both-themes rim at 0.35/0.65. He took the surface back the same afternoon and kept
    /// the line; seeing the line on its own over his slice recipe, he took that back too. Surface
    /// and rim are both his originals again, and the only survivor of the Apple day is nothing.
    ///
    /// ⚠️ **THE BUBBLE SURFACE FAMILY HAS NOW FLIPPED FOUR TIMES.** Do not change this function,
    /// `Theme.receivedSurface`, or `WallpaperBlur.enabled` again without his words in his own
    /// sentence and a screenshot. The width (0.30pt, `bubbleRimWidth`) is his 2026-08-28 number and
    /// has never moved through any of it.
    static func bubbleRim(_ dark: Bool) -> Color {
        dark ? Color.white.opacity(0.20) : Color.black.opacity(0.30)
    }

    /// THE RIM'S OWN WIDTH, and it is deliberately not `hairline`.
    ///
    /// Owner, 2026-08-28: 0.30pt. `hairline` is 1/scale — 0.33pt on a 3× phone, one physical pixel
    /// exactly — and it is shared with things that are not rims (the composer banner's divider, the
    /// dividers inside card bubbles). Thinning those was not what was asked for, so the rim gets a
    /// constant of its own and the dividers keep landing on a whole pixel.
    ///
    /// ⚠️ 0.30pt is BELOW one physical pixel at 3× (0.9px), so the line is antialiased across two
    /// rows rather than lighting one. That reads slightly softer than the number suggests, on top
    /// of the opacity coming down in the same change — which is the direction asked for.
    static var bubbleRimWidth: CGFloat { 0.30 }

    /// One physical pixel, in points. What survives of their 2-hairline centred stroke after the
    /// mask eats the outer half — so this is the width to draw INSIDE the edge (`strokeBorder`).
    static var hairline: CGFloat { 1 / UIScreen.main.scale }

    /// The previews' version of the above — the colour-picker platter and the chat peek, which draw
    /// the wallpaper at a size that is not the window's and so cannot take a slice. Same decision,
    /// with the surface drawn as the system material that approximates it.
    ///
    /// ⚠️ TWO WEIGHTS HERE, one above. This is the pair that was in place before the material
    /// briefly became the real surface, and it is what these platters have always drawn; the single
    /// weight above serves a fallback nobody should see. Restored with the slice, 2026-09-02.
    static func receivedStyle(_ dark: Bool, onWallpaper: Bool) -> AnyShapeStyle {
        switch receivedSurface(dark, onWallpaper: onWallpaper, blur: nil) {
        case .flat(let c): return AnyShapeStyle(c)
        case .slice, .material: return AnyShapeStyle(dark ? Material.ultraThin : Material.thin)
        }
    }
    static func accent(_ dark: Bool) -> Color { dark ? .white : .black }
    static func onAccent(_ dark: Bool) -> Color { dark ? .black : .white }
    // Default outgoing-bubble colour when no custom Chat Color is picked. Apple systemBlue, which is a
    // DIFFERENT value in light vs dark mode (brighter in dark so it pops on the dark background). White
    // text/glyphs read well on both.
    static func defaultBubble(_ dark: Bool) -> Color { dark ? Color(hex: 0x0A84FF) : Color(hex: 0x007AFF) }
    static let secondary = Color(hex: 0x8E8E93)

    /// ⚠️ THE TOP CORNER OF A PANEL THAT STANDS IN FOR A SYSTEM SHEET, AND THERE IS ONE OF IT.
    ///
    /// This app draws its own sheets in two places — the viewers panel and the sticker tray — because
    /// the system's own presentation could not do what each needed. Both then have to answer the same
    /// question, "what does an Apple sheet's corner look like", and answering it twice is how they
    /// drifted: the tray was judged at 32 against the device-matched radius the system drew for it,
    /// while the viewers panel kept a 24 from before any of that, which is his 2026-08-18 "story
    /// viewer sheet corners, please use apple rounded corners" with both top corners circled.
    ///
    /// Continuous, not circular, and that is the half the number does not say. Apple's own sheet
    /// corner is a squircle; the STORY CARD's is a circle, measured off his reference the same day —
    /// two different shapes for two different things, both deliberate.
    static let sheetCorner: CGFloat = 32
}

enum AvatarPalette {
    static let gradients: [[Color]] = [
        [Color(hex: 0x2563EB), Color(hex: 0x3B82F6)],
        [Color(hex: 0x7C3AED), Color(hex: 0x8B5CF6)],
        [Color(hex: 0xEC4899), Color(hex: 0xF43F5E)],
        [Color(hex: 0x059669), Color(hex: 0x10B981)],
        [Color(hex: 0xD97706), Color(hex: 0xF59E0B)],
        [Color(hex: 0xDC2626), Color(hex: 0xEF4444)],
        [Color(hex: 0x0891B2), Color(hex: 0x06B6D4)],
        [Color(hex: 0x4F46E5), Color(hex: 0x6366F1)],
    ]
    static func gradient(for name: String) -> [Color] {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return gradients[0] }
        var h = 0
        for ch in clean.unicodeScalars { h = (h &* 31 &+ Int(ch.value)) & 0x7fffffff }
        return gradients[h % gradients.count]
    }

    // ── ⛔ ONE PLACEHOLDER FOR EVERYBODY — owner, 2026-09-16 ──────────────────────────────────────
    //
    // "remove feature profile text name color and make one type… when user doesn't have profile
    // picture make it like image 2, like for apple", with Apple's grey person silhouette.
    //
    // So a person with no photograph is no longer a coloured letter. The gradients above STAY and are
    // still live: `ProfilePalette` derives a profile page's colour from them when there is no photo
    // to sample, and that is a different job from drawing a face. Deleting them would take the
    // page's colour with them.
    //
    // ⚠️ DECLARED ONCE, IN BOTH TOOLKITS, because nine places draw this fallback — the chat list, the
    // message list, the chat header, the stories row, the call PiP placeholder, the profile poster,
    // the contact page, the photo sheet and `AvatarView`. A "one type" that is spelled out nine times
    // is nine types waiting to drift, which is exactly how the letter version ended up with a
    // different corner and weight in half of them.
    //
    // ⚠️ `secondarySystemFill` RATHER THAN A HEX, so it answers dark mode and the accessibility
    // contrast settings on its own. His reference is a desaturated grey disc in dark mode, which is
    // what this resolves to.
    static let placeholderFill = Color(uiColor: .secondarySystemFill)
    static let placeholderFillUI = UIColor.secondarySystemFill
    /// Apple's own glyph, so it is the silhouette the phone already draws everywhere else rather than
    /// our drawing of one.
    static let placeholderSymbol = "person.fill"
    /// The glyph's share of the circle. Apple's own `person.crop.circle.fill` sits at roughly this
    /// proportion, and it is the number every call site below points at instead of guessing.
    static let placeholderGlyphScale: CGFloat = 0.52

    /// The silhouette as an image, for the UIKit avatars. Rendered once per size and cached by
    /// `UIImage`'s own symbol configuration, so this is not a per-cell cost.
    static func placeholderImage(size: CGFloat) -> UIImage? {
        UIImage(systemName: placeholderSymbol)?
            .withConfiguration(UIImage.SymbolConfiguration(pointSize: size * placeholderGlyphScale,
                                                           weight: .medium))
            .withTintColor(.white, renderingMode: .alwaysOriginal)
    }

    /// ⛔ THE SILHOUETTE FLATTENED ONTO A CANVAS THE SIZE OF THE CIRCLE — owner, 2026-09-26, with
    /// the chat header ringed: two grey lines stood either side of the person. They sat on the
    /// glyph's own narrow image edges; a live symbol image with transparent edges inside the iOS 26
    /// bar gets the bar's treatment at those edges. Drawn once into a plain bitmap as wide as the
    /// avatar, there is no symbol left to treat and no edge inside the circle. Set it on a view
    /// framed to the avatar's bounds. `placeholderImage` stays for the PiP, which places the glyph
    /// by its own size.
    static func placeholderCanvas(size: CGFloat) -> UIImage? {
        guard size > 0, let glyph = placeholderImage(size: size) else { return nil }
        let box = CGSize(width: size, height: size)
        return UIGraphicsImageRenderer(size: box).image { _ in
            glyph.draw(at: CGPoint(x: (size - glyph.size.width) / 2, y: (size - glyph.size.height) / 2))
        }
    }

    /// ⛔ THE WHOLE DISC AS ONE FLAT PICTURE — owner, 2026-09-26, the lines reported a third time,
    /// now ringed on a CHAT-LIST row. That row draws `AvatarView`, whose fallback was three layers
    /// the renderer composites separately: a see-through grey, a LIVE symbol image over it, and a
    /// circle clip. The canvas above took the live symbol out of the UIKit avatars only; this takes
    /// every layer out of the SwiftUI one. The fill and the glyph are drawn once into a single
    /// bitmap, so there is no edge inside the circle left for anything to draw. Resolved for the
    /// appearance it is drawn in (a bitmap cannot follow dark mode by itself) and cached per size
    /// and appearance, so a list of rows pays once.
    static func placeholderDisc(size: CGFloat, dark: Bool) -> UIImage? {
        guard size > 0, let glyph = placeholderImage(size: size) else { return nil }
        let key = "\(size)|\(dark)" as NSString
        if let hit = discCache.object(forKey: key) { return hit }
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let fill = placeholderFillUI.resolvedColor(with: traits)
        let box = CGSize(width: size, height: size)
        let disc = UIGraphicsImageRenderer(size: box).image { ctx in
            fill.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(origin: .zero, size: box))
            glyph.draw(at: CGPoint(x: (size - glyph.size.width) / 2, y: (size - glyph.size.height) / 2))
        }
        discCache.setObject(disc, forKey: key)
        return disc
    }
    private static let discCache = NSCache<NSString, UIImage>()

    /// A channel with no photo, for UIKit: the placeholder grey in the channel squircle with the white
    /// megaphone, the picture `AvatarView` draws for a channel (owner 2026-10-29). One drawing for the
    /// chat header and the News rows.
    static func channelPlaceholderImage(size: CGFloat, dark: Bool) -> UIImage {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let fill = placeholderFillUI.resolvedColor(with: traits)
        let box = CGRect(x: 0, y: 0, width: size, height: size)
        return UIGraphicsImageRenderer(size: box.size).image { _ in
            fill.setFill()
            UIBezierPath(cgPath: AvatarShape.cgPath(in: box)).fill()
            let cfg = UIImage.SymbolConfiguration(pointSize: size * 0.35, weight: .medium)
            if let m = UIImage(systemName: "megaphone.fill", withConfiguration: cfg)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                m.draw(at: CGPoint(x: (size - m.size.width) / 2, y: (size - m.size.height) / 2))
            }
        }
    }

    /// The same picture with its light and dark versions in one image asset, so an image view
    /// follows the appearance by itself. Cached per size, for the app's life (a few sizes only).
    /// The ASSET is kept too: an image only holds its run-time `UIImageAsset` weakly, and once the
    /// asset is gone the image stops switching and stays light in Dark Mode.
    @MainActor static func channelPlaceholder(size: CGFloat) -> UIImage? {
        guard size > 0 else { return nil }
        let key = "\(size)"
        if let hit = channelPlaceholders[key] { return hit.image }
        let asset = UIImageAsset()
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        asset.register(channelPlaceholderImage(size: size, dark: false), with: light)
        asset.register(channelPlaceholderImage(size: size, dark: true), with: dark)
        let img = asset.image(with: light)
        channelPlaceholders[key] = (asset, img)
        return img
    }
    @MainActor private static var channelPlaceholders: [String: (asset: UIImageAsset, image: UIImage)] = [:]
}

extension View {
    /// Real iOS 26 Liquid Glass when available; frosted material fallback below it.
    /// `interactive: true` gives the same touch-reactive glass animation as the toolbar buttons.
    /// `tint:` gives a coloured Liquid Glass (e.g. the blue NEXT button) — still translucent glass,
    /// not a flat fill.
    /// `enabled: false` turns the glass OFF without changing the view tree — for views that
    /// must never unmount mid-gesture (e.g. the hold-to-record mic, whose glass would
    /// otherwise melt into the neighbouring composer glass while scaled/dragged).
    @ViewBuilder
    func liquidGlass(_ shape: some Shape = Capsule(), interactive: Bool = false, tint: Color? = nil, enabled: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect({
                guard enabled else { return Glass.identity }   // glass off, view tree unchanged
                var g: Glass = .regular
                if let tint { g = g.tint(tint) }
                return interactive ? g.interactive() : g
            }(), in: shape)
        } else if let tint {
            self.background(tint.opacity(0.85).opacity(enabled ? 1 : 0), in: shape)
                .background(.ultraThinMaterial.opacity(enabled ? 1 : 0), in: shape)
        } else {
            self.background(.ultraThinMaterial.opacity(enabled ? 1 : 0), in: shape)
        }
    }

    /// Composer dock (build-292 model): `safeAreaBar` floats the composer OVER the messages so the content
    /// and the chat wallpaper scroll UNDER it (the big messengers look) — the input reads as floating on top
    /// of the conversation, not sitting on a solid strip. `safeAreaInset` was WRONG here: it reserves a
    /// strip and pushes content ABOVE it, so behind the composer there was only the plain (white) app
    /// background instead of the wallpaper/messages. safeAreaBar still grows the bottom safe area and rides
    /// the keyboard, so the native content-inset (.always) keyboard model is unchanged. safeAreaInset is the
    /// pre-iOS-26 fallback.
    @ViewBuilder
    func floatingBottomBar<C: View>(@ViewBuilder content: () -> C) -> some View {
        if #available(iOS 26.0, *) {
            self.safeAreaBar(edge: .bottom, content: content)
        } else {
            self.safeAreaInset(edge: .bottom, spacing: 0, content: content)
        }
    }

}

/// The app's standard 48pt Liquid Glass close button — a round X, used in toolbars in place of a
/// "Cancel" text button (GIF picker, Edit Profile, wallpaper sheet) so every dismiss looks the same.
struct CloseXButton: View {
    /// 48 everywhere by default. The GIF picker asks for 44 (owner, 2026-08-25) because its X sits
    /// on a hidden bar directly above the mood pills, where a 48 circle crowds the row beneath it.
    /// A parameter rather than a second copy of the button, so there is still one X in the app.
    var diameter: CGFloat = 48
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: diameter, height: diameter)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// A toolbar's "Cancel" as the round glass X (owner 2026-11-20: every top-bar Cancel in the app
/// becomes this X). Same action and same leading place as the word it replaces; VoiceOver still
/// says "Cancel". The item's own glass is hidden, or the X is drawn as a circle inside a circle.
struct CloseXToolbarItem: ToolbarContent {
    var placement: ToolbarItemPlacement = .topBarLeading
    var disabled = false
    let action: () -> Void
    var body: some ToolbarContent {
        ToolbarItem(placement: placement) {
            CloseXButton(action: action)
                .accessibilityLabel("Cancel")
                .disabled(disabled)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

/// One of our own icons inside a MENU row or a swipe button, sized to sit level with the system's
/// SF Symbols beside it.
///
/// ONE NUMBER, MEASURED AGAINST THREE REPORTS RATHER THAN REASONED FROM THE FONT:
///
///  · **64pt** — the artwork's natural size. Every SVG in the set declares `width="64"` over a
///    24-unit viewBox, so with no size applied at all that is what UIKit drew, and it towered.
///  · **17pt** — the body font's point size. Too small, reported on build 448: "you made all of
///    them too small. Use the same dimensions as the other icons". A symbol's point size is not
///    its image size; UIKit gives an SF Symbol an image box around a quarter taller than the text
///    it is measured from, and our artwork fills its box edge to edge where a symbol's glyph sits
///    inside its own with room around it.
///  · **22pt** — that image box. Ours drawn to the same box is the same size on screen, which is
///    what "the same dimensions as the other icons" asks for.
///
/// Kept in one place. Nine call sites each carrying a copy is how the first sweep fixed some and
/// missed others, and how a wrong number then had to be found nine times.
/// THE THIRD REPORT SAYS BOX SIZE IS NOT WHAT ANYONE SEES (owner, chat-list menu, 2026-08-03:
/// "mute and pin delete that icons… use same size like other icons coz now looks small", with Unread
/// and Archive circled as the right size).
///
/// Everything above was about the BOX. A drawing does not fill its box by the same amount as the
/// next drawing: an SF Symbol is designed with air around its glyph so it can sit beside text, and
/// his own pin is a slim shape inside a 24-unit square. Give those the same 22pt box and they still
/// come out visibly smaller than an envelope or an archive tray that reaches its edges.
///
/// So the number is applied to the INK — the actual marked pixels — and not to the canvas around it.
/// Each icon is measured once, trimmed to what it actually draws, and scaled so its longest side is
/// `standard`. Icons then match each other by construction rather than by a number picked to suit
/// whichever one was reported last, which is what the three previous rounds each did.
struct MenuIcon: View {
    let name: String
    var size: CGFloat = MenuIcon.standard
    /// An Apple symbol rather than one of ours. Same treatment: symbols carry the most air of all.
    var system = false
    /// ⚠️ A COLOUR BAKED INTO THE BITMAP, INSTEAD OF A TEMPLATE THAT TAKES THE TINT — and nil, which
    /// is every existing caller, is exactly the behaviour there has always been.
    ///
    /// It exists for the two LONG-PRESS MENUS (his 2026-08-16 report: "the context menu icons is
    /// blue"). A SwiftUI `.contextMenu` is handed to UIKit, which builds a real `UIMenu` and tints
    /// its images with the PRESENTING VIEW'S `tintColor` — somewhere the app's `.tint(.primary)`
    /// never reaches, because that is a SwiftUI environment value. So those menus came out with
    /// `label` lettering and system-blue glyphs. A non-template image has no tint to take.
    ///
    /// ⚠️ NOT SET ON SWIPE ACTIONS, and that is deliberate rather than an omission: a swipe button
    /// paints its own background (`.tint(.orange)`, `.tint(.red)`) and draws its glyph white on top,
    /// so baking the ink there would put black on orange in light mode.
    ///
    /// Resolved against the CURRENT SCHEME rather than handed a dynamic colour, because a bitmap
    /// cannot be dynamic — reading `colorScheme` is what makes SwiftUI redraw it when the phone
    /// changes appearance.
    var ink: UIColor? = nil
    @Environment(\.colorScheme) private var scheme

    /// The size of an SF Symbol's image box at body size. Menus and swipe buttons both use it, so
    /// our icons are the same size as each other as well as the same size as the system's.
    static let standard: CGFloat = 22

    /// ROUND FOUR, AND THE ANSWER IS THAT INK IS NOT WEIGHT (owner, on Archive, Add Story and Change
    /// Wallpaper: "make it small, not too much small. It should be slightly reduced in size").
    ///
    /// Round three normalised every icon to the same amount of INK, which is why they now measure
    /// the same. But our drawings are solid, closed shapes and an SF Symbol is a thin outline, and
    /// the same square of ink carries far more weight filled than stroked — so ours still read as
    /// bigger even though they are not. Two points off closes it without making them small.
    ///
    /// Applied to OUR artwork only. The system's symbols stay at `standard`, because the complaint
    /// has never once been that a symbol looked too big, and shrinking those is what started this.
    static let custom: CGFloat = 20

    /// Our own artwork. Defaults to `custom`, two points under a symbol's box — see the note there.
    init(_ name: String, size: CGFloat = MenuIcon.custom, ink: UIColor? = nil) {
        self.name = name
        self.size = size
        self.ink = ink
    }

    init(system name: String, size: CGFloat = MenuIcon.standard, ink: UIColor? = nil) {
        self.name = name
        self.size = size
        self.system = true
        self.ink = ink
    }

    // A PRE-RENDERED UIImage at the target point size, NOT a frame-modified Image. Menus and
    // swipe actions convert their SwiftUI labels into native UIKit elements, and that conversion
    // DROPS view modifiers — .resizable().frame(17) simply never applied, so every custom asset
    // rendered at its intrinsic size and towered over the SF Symbols beside it (owner's Unread /
    // Archive / Add Story / swipe-Pin screenshots, the second time this symptom came back).
    // Baking the size into the bitmap is the one thing the conversion cannot ignore.
    var body: some View {
        if let ink {
            let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
            Image(uiImage: Self.rendered(name, size, system)
                    .withTintColor(ink.resolvedColor(with: traits), renderingMode: .alwaysOriginal))
        } else {
            Image(uiImage: Self.rendered(name, size, system)).renderingMode(.template)
        }
    }

    private static var cache: [String: UIImage] = [:]
    /// ⛔ THE SAME RENDERER, FOR A UIKit BAR BUTTON. His screenshot of the official chat: the bell
    /// in the header came out as a black blob overflowing its own pill.
    ///
    /// `ChatNavigationItem` built its items with `UIImage(named:)` at NATURAL SIZE, and nearly every
    /// `ic_*` asset in this app declares an intrinsic 64 — they are drawn for `MenuIcon`, which
    /// measures the ink at that size and re-renders. The three that looked correct (`ic_chat` at 27,
    /// the two call glyphs at 24) were correct by accident, which is why this went unnoticed.
    ///
    /// ⚠️ THE SAME BUG AS THE STORIES TAB, hours earlier and one layer over. Any place that hands a
    /// UIKit control one of our assets has to come through here; UIKit will not scale it and, in a
    /// bar item or a tab item, view modifiers are dropped on the way.
    static func barImage(_ name: String, size: CGFloat = 22) -> UIImage {
        rendered(name, size, false)
    }

    /// The bitmap `body` draws with `ink`, for a menu built in UIKit (`TabMenuItem`, the folder
    /// tabs' long-press menu): the same size rules, the ink baked in for the given scheme.
    static func menuImage(_ name: String, system: Bool = false, ink: UIColor, dark: Bool) -> UIImage {
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        return rendered(name, system ? standard : custom, system)
            .withTintColor(ink.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
    }

    private static func rendered(_ name: String, _ size: CGFloat, _ system: Bool) -> UIImage {
        let key = "\(system ? "sf:" : "")\(name)|\(size)"
        if let hit = cache[key] { return hit }
        // Symbols are asked for at a large point size for the same reason the SVGs are 64pt: the ink
        // is measured on something big, so the measurement does not turn on a few edge pixels.
        let source: UIImage? = system
            ? UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 64))
            : UIImage(named: name)
        guard let src = source, src.size.width > 0, src.size.height > 0 else { return UIImage() }
        let ink = inkRect(src) ?? CGRect(origin: .zero, size: src.size)
        let scale = min(size / ink.width, size / ink.height)
        let target = CGSize(width: ink.width * scale, height: ink.height * scale)
        let img = UIGraphicsImageRenderer(size: target).image { _ in
            // Draw the WHOLE icon, shifted so the ink lands at the origin; what falls outside the
            // target is exactly the air being trimmed.
            src.draw(in: CGRect(x: -ink.minX * scale, y: -ink.minY * scale,
                                width: src.size.width * scale, height: src.size.height * scale))
        }.withRenderingMode(.alwaysTemplate)
        cache[key] = img
        return img
    }

    /// Where an icon actually marks, in its own point coordinates. Rasterised at a fixed 64pt so a
    /// vector asset measures the same as a bitmap one, then read once down the alpha channel. Cached
    /// with the rendered image above, so this runs once per icon per launch.
    private static func inkRect(_ src: UIImage) -> CGRect? {
        let side: CGFloat = 64
        let s = min(side / src.size.width, side / src.size.height)
        let box = CGSize(width: max(1, src.size.width * s), height: max(1, src.size.height * s))
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        let raster = UIGraphicsImageRenderer(size: box, format: fmt).image { _ in
            src.draw(in: CGRect(origin: .zero, size: box))
        }
        guard let cg = raster.cgImage else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        var alpha = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &alpha, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            let row = y * w
            for x in 0..<w where alpha[row + x] > 8 {   // 8, not 0: antialiasing leaves a faint halo
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: CGFloat(minX) / s, y: CGFloat(minY) / s,
                      width: CGFloat(maxX - minX + 1) / s, height: CGFloat(maxY - minY + 1) / s)
    }
}

// `RowPressFill` and `ScrollTouchDelayOff` lived here and are gone on the owner's word (2026-08-19):
// "remove the highlight grey we added when you tap a chat list row, back the way it was before."
//
// ⚠️ READ THIS BEFORE BUILDING IT AGAIN. The grey was asked for on 2026-08-13, and it took three
// attempts to make it appear at all, because the signal it was built on (`configuration.isPressed`
// on a plain ButtonStyle) never fired for a list row. What finally made it visible was driving the
// row from a gesture instead of a Button, and that is where the cost landed:
//   · 612 shipped with chat rows that could not be opened at all — the gesture took the tap.
//   · a ringed avatar then opened the story AND the chat together, leaving the story frozen.
//   · turning off `delaysContentTouches` app-wide, to make the gesture feel as quick as the Button
//     had, broke the story viewer's corner morph. He bisected that one to the build himself.
// Every one of those is a bug this app did not have while the row was a plain `Button`.
//
// If it is ever wanted again, the honest routes are a `NavigationLink` row (which gets UIKit's own
// cell highlight for free, and costs a disclosure chevron he has already rejected) or a UIKit list.
// Not a gesture over a Button.

/// ⛔ A CHANNEL'S PHOTO IS A SQUIRCLE (owner 2026-10-29): it tells a channel from a person or a
/// group at a glance, in the list, the header, the page and search. People and groups stay round;
/// the action circles stay round everywhere.
///
/// ⛔ A TRUE SQUIRCLE, AREA-MATCHED (owner 2026-10-29, second look: "looks like square, make it real
/// squircle, size looks big"). The first cut was a continuous rounded rect at 28%, which reads as a
/// square, and it filled its whole frame, so beside the circles it looked a size up. Now a
/// superellipse (his curve, n and size in `SquircleShape`) drawn smaller than its frame, at the side
/// where its area equals the circle's, so a channel sits at the same visual weight as a person.
/// The frame (and so every layout) is unchanged; the shape is centred inside it.
enum AvatarShape {
    static func squircle(_ side: CGFloat) -> SquircleShape { SquircleShape() }
    /// The same outline for UIKit masks and drawn placeholders.
    static func cgPath(in rect: CGRect) -> CGPath { SquircleShape().path(in: rect).cgPath }
}

/// A superellipse, |x|ⁿ + |y|ⁿ = 1 (n = `exponent`), at `scale` of the rect and centred.
/// The path starts at the top centre and runs clockwise, so a `trim` of it starts at the top the way
/// the story ring's rotated circle does.
struct SquircleShape: InsettableShape {
    /// ⛔ n = 3 AT 0.90, MEASURED OFF HIS PICTURE (owner 2026-10-29, third look: "still not the real
    /// squircle, use exactly this", a 200 px black squircle). Read pixel by pixel: the shape spans 10…189
    /// (0.90 of the box), and a least-squares fit of |x|ⁿ + |y|ⁿ = 1 over its outline gives n = 3.05
    /// (rms error under 1%); the corner crosses the diagonal at 0.80 of the half-side, n = 3.1. The
    /// n = 6 before came from his earlier axis plot, which was squarer than the shape he means.
    /// SIZE: 0.94, not the picture's 0.90 (owner 2026-10-29, the chat list: "user and channel image
    /// size not looks same"). At 0.94 the n = 3 squircle covers the same area as the round avatars in
    /// the same box (4·Γ(4/3)²/Γ(5/3) · 0.94² ≈ π), so the two read as one size. Shape unchanged.
    static let exponent: CGFloat = 3
    static let scale: CGFloat = 0.94
    var insetAmount: CGFloat = 0
    /// The photo viewer morphs the avatar's squircle into the square photo by raising these
    /// (n → ~64 is a square to the eye, scale → 1 fills the frame). Everyone else keeps the defaults.
    var n: CGFloat = SquircleShape.exponent
    var fill: CGFloat = SquircleShape.scale

    func path(in rect: CGRect) -> Path {
        // A non-square rect (the viewer's photo mid-flight) gets an x and a y radius of its own.
        let ax = max(0, rect.width * fill / 2 - insetAmount)
        let ay = max(0, rect.height * fill / 2 - insetAmount)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let p = 2 / n
        let steps = 120
        var path = Path()
        for i in 0...steps {
            let t = -CGFloat.pi / 2 + 2 * .pi * CGFloat(i) / CGFloat(steps)
            let ct = cos(t), st = sin(t)
            let x = c.x + ax * (ct < 0 ? -1 : 1) * pow(abs(ct), p)
            let y = c.y + ay * (st < 0 ? -1 : 1) * pow(abs(st), p)
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> SquircleShape {
        var s = self; s.insetAmount += amount; return s
    }
}

extension EnvironmentValues {
    /// Set on a channel's avatar: `.avatarSquircle(conv.isChannel)`.
    @Entry var avatarSquircle: Bool = false
}

extension View {
    func avatarSquircle(_ on: Bool) -> some View { environment(\.avatarSquircle, on) }
}

struct AvatarView: View {
    let name: String
    var photoUrl: String?
    var size: CGFloat = 48
    /// Reports whether a REAL photo is on screen, as opposed to the silhouette fallback. A non-empty
    /// photoUrl is NOT the same thing: a removed or stale url still loads nothing, and a caller that
    /// trusted the string made the avatar "openable" into an empty circle (owner's screenshot).
    var onPhotoResolved: ((Bool) -> Void)?

    @State private var image: UIImage?
    /// The flat placeholder is a bitmap, so it is drawn for the appearance it is shown in.
    @Environment(\.colorScheme) private var scheme
    /// A channel's photo is a squircle, a person's and a group's a circle (owner 2026-10-29).
    @Environment(\.avatarSquircle) private var squircle

    init(name: String, photoUrl: String? = nil, size: CGFloat = 48,
         onPhotoResolved: ((Bool) -> Void)? = nil) {
        self.name = name
        self.photoUrl = photoUrl
        self.size = size
        self.onPhotoResolved = onPhotoResolved
        // FIRST-FRAME seed. Memory, then DISK if memory has not been warmed yet.
        //
        // Memory alone was not enough: it starts empty on every launch and is dropped on every
        // backgrounding, so on a cold start EVERY avatar fell through to its coloured letter and
        // cross-faded to the real photo a frame later, even though the file had been on disk for
        // days. That is the flash of letters the owner photographed on the chat list.
        //
        // The disk read is synchronous and that is deliberate: an avatar is a few KB, it is gated on
        // the cache's in-memory index so a miss never touches the filesystem, and the result is
        // promoted to memory so each photo pays once per launch.
        // 2026-09-25: through `ProfilePhotoLoader`, the one avatar pipeline.
        if let warm = ProfilePhotoLoader.shared.cachedAvatar(photoUrl) {
            _image = State(initialValue: warm)
        }
    }

    private var hasPhoto: Bool { (photoUrl?.isEmpty == false) }
    // `initial` is gone with the letter fallback (2026-09-16). `name` stays: callers pass it, and it
    // is still what the accessibility label and the profile page's colour are derived from.

    var body: some View {
        Group {
            if let image {
                // Cached image -> instant, no AsyncImage reload flash; scaledToFill before clip.
                // `.original`: a toolbar button (the Settings visitors faces) would otherwise
                // draw the photo as a flat tinted shape.
                Image(uiImage: image).renderingMode(.original).resizable().scaledToFill()
                    .transition(.opacity)
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(squircle ? AnyShape(AvatarShape.squircle(size)) : AnyShape(Circle()))
        .animation(.easeOut(duration: 0.25), value: image != nil)   // cross-fade in on load (no blink)
        .task(id: photoUrl) { await load() }
        // Fires on the first frame (memory-cache seed) and again when a load resolves or fails.
        .onChange(of: image != nil, initial: true) { _, has in onPhotoResolved?(has) }
    }

    /// ⛔ ONE PIPELINE — 2026-09-25 photo audit. Memory, disk, the shared download, the retry rule and
    /// the ProfilePhotoIndex bookkeeping all live in `ProfilePhotoLoader` now; this view only draws.
    /// A failed load leaves the placeholder and the next appearance (or a new url) asks again.
    private func load() async {
        guard hasPhoto, let s = photoUrl else { image = nil; return }
        let img = await ProfilePhotoLoader.shared.avatar(s)
        guard !Task.isCancelled else { return }
        if let img {
            image = img
        } else if ProfilePhotoIndex.knownMissing(s) {
            // The url changed and the new one is refused or gone (the person hid or removed their
            // photo): the picture from the OLD url must not stay up. A plain network failure keeps
            // whatever is drawn.
            image = nil
        }
    }

    /// ⛔ ONE SILHOUETTE, NOT A COLOURED LETTER — owner, 2026-09-16. See `AvatarPalette.placeholderFill`
    /// for the ruling and for why the gradients are kept rather than deleted.
    /// One flat picture, not a fill with a live symbol over it — see `AvatarPalette.placeholderDisc`
    /// (2026-09-26, the two grey lines beside the silhouette on chat-list rows).
    private var fallback: some View {
        Group {
            if squircle {
                // A channel with no photo: the same grey, a megaphone, not a person's silhouette.
                ZStack {
                    AvatarPalette.placeholderFill
                    Image(systemName: "megaphone.fill").font(.system(size: size * 0.35, weight: .medium))
                        .foregroundStyle(.white)
                }
            } else if let disc = AvatarPalette.placeholderDisc(size: size, dark: scheme == .dark) {
                Image(uiImage: disc).renderingMode(.original).resizable().scaledToFill()
            } else {
                AvatarPalette.placeholderFill
            }
        }
    }
}

/// Google's multi-colour "G" mark, for the Google sign-in and connect rows. A plain letter "G" read
/// as a placeholder next to Apple's real glyph, and there is no SF Symbol for it - Apple does not
/// ship third-party brand logos, so this has to be a bundled image.
///
/// It lives in the ASSET CATALOG. It was previously a loose PNG in Resources/Brand, and
/// `Image("google-g")` does not search subfolders, so it silently resolved to nothing and the row
/// drew an empty gap where the logo should be.
struct GoogleGIcon: View {
    var size: CGFloat = 20
    var body: some View {
        Image("google-g")
            .renderingMode(.original)   // keep Google's four colours, never tinted by the row
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }
}

/// The SwiftUI surface behind an incoming bubble. Draws whatever `Theme.receivedSurface` decided;
/// the bubble's own `clipShape` after it is what gives it the bubble's shape.
struct ReceivedBubbleSurface: View {
    let dark: Bool
    let onWallpaper: Bool
    let blur: WallpaperBlurState?

    var body: some View {
        switch Theme.receivedSurface(dark, onWallpaper: onWallpaper, blur: blur) {
        case .flat(let c): c
        case .slice(let s): WallpaperBlurSlice(state: s)
        // The fallback, and it keeps the preview pair's two weights rather than the single one —
        // this is a SwiftUI surface and it has `dark` in hand, so it can. See `receivedStyle`.
        case .material:
            // The light-mode wash the UIKit bubbles wear too (`receivedMaterialWash`).
            Rectangle().fill(dark ? Material.ultraThin : Material.thin)
                .overlay(Color(uiColor: Theme.receivedMaterialWash))
        }
    }
}

extension Image {
    /// "ic_" names one of the owner's drawings (drawn as a template, in the text colour); anything
    /// else is an SF Symbol. Lets one helper take either (owner 2026-10-21: his share icon everywhere).
    init(glyph name: String) {
        if name.hasPrefix("ic_") { self = Image(name).renderingMode(.template) } else { self.init(systemName: name) }
    }
}
