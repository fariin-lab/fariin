import UIKit
import Observation

// THE FARIIN ARTICLE LOOK (SPEC.md 4.0), shared by the reader, the editor and the card, so the three
// cannot drift. New York titles and headings over SF body text, three page themes (Paper, Warm, Ink),
// the channel's accent running through quote marks, bullets, the reading ring and links.
//
// `ArticleTheme` is an immutable value: fonts and colours are resolved once when it is made, so it
// may be handed to a background queue (the height measurer) without any locking.

// MARK: - Page themes and tokens

enum ArticlePageTheme: String, CaseIterable, Codable {
    case paper, warm, ink

    var isDark: Bool { self == .ink }
    var title: String {
        switch self {
        case .paper: return "Paper"
        case .warm: return "Warm"
        case .ink: return "Ink"
        }
    }
}

enum ArticleBodyFont: String, CaseIterable, Codable {
    case sans, serif
}

/// The colour tokens of one page theme (4.0 table).
struct ArticlePalette {
    let page: UIColor
    let text: UIColor
    let secondary: UIColor
    let hairline: UIColor
    let codePanel: UIColor
    /// Warm uses a fixed brown for links; Paper and Ink use the channel accent.
    let fixedLink: UIColor?
    /// Warm uses a fixed selection colour; the others take the accent at this alpha.
    let fixedSelection: UIColor?
    let selectionAlpha: CGFloat

    static func of(_ t: ArticlePageTheme) -> ArticlePalette {
        switch t {
        case .paper:
            let text = ArticleColor.rgb(0x1D1E20)
            return ArticlePalette(page: ArticleColor.rgb(0xFBFAF7), text: text, secondary: ArticleColor.rgb(0x6E7176),
                                  hairline: text.withAlphaComponent(0.10), codePanel: ArticleColor.rgb(0xF0EEE8),
                                  fixedLink: nil, fixedSelection: nil, selectionAlpha: 0.22)
        case .warm:
            let text = ArticleColor.rgb(0x3A2E22)
            return ArticlePalette(page: ArticleColor.rgb(0xF3ECDF), text: text, secondary: ArticleColor.rgb(0x7B6A57),
                                  hairline: text.withAlphaComponent(0.12), codePanel: ArticleColor.rgb(0xEAE1D0),
                                  fixedLink: ArticleColor.rgb(0x8A5A2B), fixedSelection: ArticleColor.rgb(0xE2C9A0),
                                  selectionAlpha: 1)
        case .ink:
            return ArticlePalette(page: ArticleColor.rgb(0x121316), text: ArticleColor.rgb(0xD9DCE1),
                                  secondary: ArticleColor.rgb(0x8C9096), hairline: UIColor.white.withAlphaComponent(0.10),
                                  codePanel: ArticleColor.rgb(0x1B1D21), fixedLink: nil, fixedSelection: nil,
                                  selectionAlpha: 0.30)
        }
    }
}

/// Every piece of text the article draws, with its place in the type scale (4.0).
enum ArticleTextRole: CaseIterable {
    case title, dek, byline, h1, h2, body, quote, quoteBy, pull, caption, credit, code
}

// MARK: - The theme

struct ArticleTheme {
    /// Side margin (plus the safe area) and the widest text column (iPad, landscape).
    static let sideMargin: CGFloat = 20
    static let maxColumn: CGFloat = 640
    /// The four text steps on top of Dynamic Type (4.0 decision table).
    static let steps: [CGFloat] = [1.0, 1.12, 1.28, 1.45]
    /// The step never pushes body text past this; Dynamic Type alone may.
    static let bodyCap: CGFloat = 34

    let page: ArticlePageTheme
    let palette: ArticlePalette
    /// The channel accent, contrast-checked against this page (>= 4.5:1).
    let accent: UIColor
    let link: UIColor
    let selection: UIColor
    let step: CGFloat
    let bodyFont: ArticleBodyFont
    let contentSize: UIContentSizeCategory
    /// Dynamic Type x step, after the body cap: every size and line height is multiplied by it.
    let scale: CGFloat
    /// Gaps scale with the text step only (4.0).
    let gapScale: CGFloat

    private let fonts: [ArticleTextRole: UIFont]

    /// `accent` = the channel's avatar tint (nil = the Fariin accent). `stepIndex` 0...3.
    init(page: ArticlePageTheme, accent rawAccent: UIColor?, stepIndex: Int = 0, bodyFont: ArticleBodyFont = .sans,
         contentSize: UIContentSizeCategory = .large) {
        self.page = page
        let palette = ArticlePalette.of(page)
        self.palette = palette
        let base = ArticleColor.resolved(rawAccent ?? ArticleColor.fariinAccent, dark: page.isDark)
        let accent = ArticleColor.ensureContrast(base, on: palette.page, lighten: page.isDark)
        self.accent = accent
        self.link = palette.fixedLink ?? accent
        self.selection = palette.fixedSelection ?? accent.withAlphaComponent(palette.selectionAlpha)
        let s = Self.steps[min(max(stepIndex, 0), Self.steps.count - 1)]
        self.step = s
        self.bodyFont = bodyFont
        self.contentSize = contentSize
        let traits = UITraitCollection(preferredContentSizeCategory: contentSize)
        let dt = UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traits) / 17
        let bodyDT = 17 * dt
        let scaled = bodyDT >= Self.bodyCap ? bodyDT : min(bodyDT * s, Self.bodyCap)
        let sc = max(dt, scaled / 17)
        self.scale = sc
        self.gapScale = s
        var f: [ArticleTextRole: UIFont] = [:]
        for role in ArticleTextRole.allCases {
            f[role] = Self.makeFont(role, scale: sc, bodyFont: bodyFont)
        }
        self.fonts = f
    }

    /// For tests and previews: one cache key per look (aid@rev and width are added by the cache).
    /// The accent and link colours are part of it: links and bullets are baked into a layout, so a
    /// channel with another accent must not reuse it.
    var cacheKey: String {
        "\(page.rawValue)|\(step)|\(bodyFont.rawValue)|\(contentSize.rawValue)|"
            + ArticleColor.hexString(accent) + ArticleColor.hexString(link)
    }

    func font(_ role: ArticleTextRole) -> UIFont { fonts[role] ?? .systemFont(ofSize: 17) }

    /// Line height in points for this role (size / line height pairs of the 4.0 table).
    func lineHeight(_ role: ArticleTextRole) -> CGFloat { (Self.metrics(role, bodyFont: bodyFont).line * scale).rounded() }

    /// Tracking (kern) in points.
    func tracking(_ role: ArticleTextRole) -> CGFloat { Self.metrics(role, bodyFont: bodyFont).tracking * scale }

    func color(_ role: ArticleTextRole) -> UIColor {
        switch role {
        case .dek, .quoteBy, .caption: return palette.secondary
        case .credit: return palette.secondary.withAlphaComponent(0.7)
        default: return palette.text
        }
    }

    /// The column for a screen width: margins on both sides, never wider than 640 pt.
    static func columnWidth(for width: CGFloat, safeInsets: UIEdgeInsets = .zero) -> CGFloat {
        let avail = width - safeInsets.left - safeInsets.right - 2 * sideMargin
        return max(100, min(maxColumn, avail))
    }

    // MARK: Gaps between blocks (4.0 table)

    private enum GapClass: Int { case p = 0, h1, h2, list, quote, img, code, hr }

    private static func gapClass(_ b: ArticleBlock) -> GapClass {
        switch b.kind {
        case .paragraph, .unknown: return .p
        case .heading: return .h1
        case .subheading: return .h2
        case .bullet, .numbered: return .list
        case .quote, .pull: return .quote
        case .image: return .img
        case .code: return .code
        case .divider: return .hr
        }
    }

    // Rows: from p, h1, h2, list run, quote/pull, img, code, hr.
    // Columns: to p/list, h1, h2, quote/pull, img, code, hr.
    private static let gapTable: [[CGFloat]] = [
        [18, 36, 28, 28, 28, 22, 28],
        [12, 12, 12, 20, 20, 16, 20],
        [8, 28, 12, 16, 16, 12, 16],
        [18, 36, 28, 28, 28, 22, 28],
        [28, 36, 28, 24, 28, 28, 28],
        [28, 36, 28, 28, 16, 28, 28],
        [22, 36, 28, 28, 28, 16, 28],
        [28, 28, 28, 28, 28, 28, 28],
    ]

    /// Space between the bottom of `previous` and the top of `next`, already scaled.
    func gap(from previous: ArticleBlock, to next: ArticleBlock) -> CGFloat {
        let a = Self.gapClass(previous), b = Self.gapClass(next)
        if a == .list, b == .list { return (8 * gapScale).rounded() }   // items inside one list run
        let col: Int
        switch b {
        case .p, .list: col = 0
        case .h1: col = 1
        case .h2: col = 2
        case .quote: col = 3
        case .img: col = 4
        case .code: col = 5
        case .hr: col = 6
        }
        return (Self.gapTable[a.rawValue][col] * gapScale).rounded()
    }

    // MARK: Type scale

    private struct Metric {
        let size: CGFloat
        let line: CGFloat
        let tracking: CGFloat
        let weight: UIFont.Weight
        let serif: Bool
        let italic: Bool
        let mono: Bool
    }

    private static func metrics(_ role: ArticleTextRole, bodyFont: ArticleBodyFont) -> Metric {
        switch role {
        case .title: return Metric(size: 30, line: 36, tracking: -0.3, weight: .bold, serif: true, italic: false, mono: false)
        case .dek: return Metric(size: 19, line: 27, tracking: 0, weight: .regular, serif: false, italic: false, mono: false)
        case .byline: return Metric(size: 14, line: 18, tracking: 0, weight: .regular, serif: false, italic: false, mono: false)
        // Owner override 2026-12-01 (SPEC 11.1): section headings in SF Pro Display Bold 24/29, not New York.
        case .h1: return Metric(size: 24, line: 29, tracking: -0.2, weight: .bold, serif: false, italic: false, mono: false)
        case .h2: return Metric(size: 18, line: 24, tracking: 0, weight: .semibold, serif: false, italic: false, mono: false)
        case .body:
            if bodyFont == .serif {
                return Metric(size: 17.5, line: 27, tracking: 0, weight: .regular, serif: true, italic: false, mono: false)
            }
            return Metric(size: 17, line: 26, tracking: 0, weight: .regular, serif: false, italic: false, mono: false)
        case .quote: return Metric(size: 19, line: 28, tracking: 0, weight: .regular, serif: true, italic: true, mono: false)
        case .quoteBy: return Metric(size: 14, line: 18, tracking: 0, weight: .regular, serif: false, italic: false, mono: false)
        case .pull: return Metric(size: 24, line: 31, tracking: -0.3, weight: .medium, serif: true, italic: true, mono: false)
        case .caption: return Metric(size: 13, line: 18, tracking: 0, weight: .regular, serif: false, italic: false, mono: false)
        case .credit: return Metric(size: 12, line: 16, tracking: 0, weight: .regular, serif: false, italic: false, mono: false)
        case .code: return Metric(size: 14, line: 20, tracking: 0, weight: .regular, serif: false, italic: false, mono: true)
        }
    }

    private static func makeFont(_ role: ArticleTextRole, scale: CGFloat, bodyFont: ArticleBodyFont) -> UIFont {
        let m = metrics(role, bodyFont: bodyFont)
        let size = (m.size * scale * 2).rounded() / 2
        if m.mono { return UIFont.monospacedSystemFont(ofSize: size, weight: m.weight) }
        return ArticleFonts.make(size: size, weight: m.weight, serif: m.serif, italic: m.italic)
    }
}

// MARK: - Fonts

enum ArticleFonts {
    /// SF or New York at a size and weight, italic when asked. Falls back to SF quietly.
    static func make(size: CGFloat, weight: UIFont.Weight, serif: Bool, italic: Bool) -> UIFont {
        var descriptor = UIFont.systemFont(ofSize: size, weight: weight).fontDescriptor
        if serif, let d = descriptor.withDesign(.serif) { descriptor = d }
        if italic, let d = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) { descriptor = d }
        return UIFont(descriptor: descriptor, size: size)
    }

    /// The same face, semibold (the `b` mark is drawn semibold, 4.0).
    static func bold(_ font: UIFont) -> UIFont {
        let traits = font.fontDescriptor.symbolicTraits
        if traits.contains(.traitMonoSpace) {
            return UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
        }
        return make(size: font.pointSize, weight: .semibold, serif: isSerif(font), italic: traits.contains(.traitItalic))
    }

    static func italic(_ font: UIFont) -> UIFont {
        if let d = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            return UIFont(descriptor: d, size: font.pointSize)
        }
        return font
    }

    /// Inline code: SF Mono at 0.92x (4.0).
    static func inlineCode(_ font: UIFont) -> UIFont {
        UIFont.monospacedSystemFont(ofSize: (font.pointSize * 0.92 * 2).rounded() / 2, weight: .regular)
    }

    static func isSerif(_ font: UIFont) -> Bool {
        let name = font.fontName.lowercased() + font.familyName.lowercased()
        return name.contains("newyork") || name.contains("new york") || name.contains("serif")
    }
}

// MARK: - Colour helpers

enum ArticleColor {
    /// The Fariin accent when a channel has no tint of its own (the app's system tint).
    static var fariinAccent: UIColor { UIColor(red: 0x2E / 255, green: 0x7C / 255, blue: 0xF6 / 255, alpha: 1) }

    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// "#5B6E7A" -> colour, nil when not of that shape.
    static func hex(_ s: String?) -> UIColor? {
        guard let s, let tint = ArticleCoding.tint(s), let v = UInt32(tint.dropFirst(), radix: 16) else { return nil }
        return rgb(v)
    }

    /// "#RRGGBB" of a colour (the cover's average tint the app sends).
    static func hexString(_ c: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }

    /// A dynamic colour resolved for a light or dark page.
    static func resolved(_ c: UIColor, dark: Bool) -> UIColor {
        c.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
    }

    /// WCAG contrast ratio of two opaque colours.
    static func contrast(_ a: UIColor, _ b: UIColor) -> CGFloat {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func luminance(_ c: UIColor) -> CGFloat {
        let (r, g, b) = components(c)
        return CGFloat(0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b))
    }

    /// Darkens (light pages) or lightens (Ink) the accent in OKLCH, keeping its hue, until it reads at
    /// 4.5:1 on the page (4.0 "Accent").
    static func ensureContrast(_ c: UIColor, on page: UIColor, lighten: Bool, ratio: CGFloat = 4.5) -> UIColor {
        if contrast(c, page) >= ratio { return c }
        let (r, g, b) = components(c)
        let lch = oklch(r: linear(r), g: linear(g), b: linear(b))
        var L = lch.0
        var C = lch.1
        let H = lch.2
        var best = c
        for _ in 0..<60 {
            L += lighten ? 0.02 : -0.02
            if L <= 0 || L >= 1 { break }
            var chroma = C
            var rgb = fromOklch(L: L, C: chroma, H: H)
            var tries = 0
            while !inGamut(rgb), tries < 30 {
                chroma *= 0.9
                rgb = fromOklch(L: L, C: chroma, H: H)
                tries += 1
            }
            best = UIColor(red: CGFloat(gamma(clamp(rgb.0))), green: CGFloat(gamma(clamp(rgb.1))),
                           blue: CGFloat(gamma(clamp(rgb.2))), alpha: 1)
            if contrast(best, page) >= ratio { return best }
            C = chroma
        }
        return lighten ? UIColor(white: 0.92, alpha: 1) : UIColor(white: 0.2, alpha: 1)
    }

    // MARK: OKLab (Ottosson 2020), in Double

    private static func components(_ c: UIColor) -> (Double, Double, Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
    }

    private static func linear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : Foundation.pow((v + 0.055) / 1.055, 2.4)
    }

    private static func gamma(_ v: Double) -> Double {
        v <= 0.0031308 ? 12.92 * v : 1.055 * Foundation.pow(v, 1 / 2.4) - 0.055
    }

    private static func clamp(_ v: Double) -> Double { Swift.min(Swift.max(v, 0), 1) }

    private static func inGamut(_ c: (Double, Double, Double)) -> Bool {
        let e = 0.0001
        return c.0 >= -e && c.0 <= 1 + e && c.1 >= -e && c.1 <= 1 + e && c.2 >= -e && c.2 <= 1 + e
    }

    private static func oklch(r: Double, g: Double, b: Double) -> (Double, Double, Double) {
        let l = Foundation.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = Foundation.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = Foundation.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        return (L, (A * A + B * B).squareRoot(), Foundation.atan2(B, A))
    }

    private static func fromOklch(L: Double, C: Double, H: Double) -> (Double, Double, Double) {
        let A = C * Foundation.cos(H), B = C * Foundation.sin(H)
        let l = Foundation.pow(L + 0.3963377774 * A + 0.2158037573 * B, 3)
        let m = Foundation.pow(L - 0.1055613458 * A - 0.0638541728 * B, 3)
        let s = Foundation.pow(L - 0.0894841775 * A - 1.2914855480 * B, 3)
        return (4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }
}

// MARK: - Reader preferences (4.2.4)

/// The reader's Aa settings: text step, body font, page theme, "Match app appearance", keep the
/// screen awake. Read ONCE from UserDefaults into memory; written only from the settings UI.
@MainActor @Observable final class ArticleReaderPrefs {
    static let shared = ArticleReaderPrefs()

    private enum Key {
        static let step = "article.step"
        static let font = "article.font"
        static let theme = "article.theme"
        static let matchApp = "article.matchApp"
        static let keepAwake = "article.keepAwake"
    }

    // Written through the setters below, never by `didSet`: `@Observable` rewrites stored
    // properties into computed ones, and an observer on top of that is at best undefined (the same
    // rule as StoryAudienceStore.select).
    /// 0...3, index into `ArticleTheme.steps`.
    private(set) var stepIndex: Int
    private(set) var bodyFont: ArticleBodyFont
    /// The page picked by hand; used when `matchApp` is off.
    private(set) var page: ArticlePageTheme
    /// On (default) = Paper in light mode, Ink in dark mode.
    private(set) var matchApp: Bool
    private(set) var keepAwake: Bool

    private init() {
        let d = UserDefaults.standard
        stepIndex = min(max(d.integer(forKey: Key.step), 0), ArticleTheme.steps.count - 1)
        bodyFont = ArticleBodyFont(rawValue: d.string(forKey: Key.font) ?? "") ?? .sans
        page = ArticlePageTheme(rawValue: d.string(forKey: Key.theme) ?? "") ?? .paper
        matchApp = d.object(forKey: Key.matchApp) as? Bool ?? true
        keepAwake = d.object(forKey: Key.keepAwake) as? Bool ?? false
    }

    func setStep(_ index: Int) {
        stepIndex = min(max(index, 0), ArticleTheme.steps.count - 1)
        UserDefaults.standard.set(stepIndex, forKey: Key.step)
    }
    func setBodyFont(_ f: ArticleBodyFont) {
        bodyFont = f
        UserDefaults.standard.set(f.rawValue, forKey: Key.font)
    }
    /// Picking a page by hand turns "Match app appearance" off (4.2.4).
    func setPage(_ p: ArticlePageTheme) {
        page = p
        matchApp = false
        UserDefaults.standard.set(p.rawValue, forKey: Key.theme)
        UserDefaults.standard.set(false, forKey: Key.matchApp)
    }
    func setMatchApp(_ on: Bool) {
        matchApp = on
        UserDefaults.standard.set(on, forKey: Key.matchApp)
    }
    func setKeepAwake(_ on: Bool) {
        keepAwake = on
        UserDefaults.standard.set(on, forKey: Key.keepAwake)
    }

    /// The page to draw for the app's current appearance.
    func resolvedPage(for style: UIUserInterfaceStyle) -> ArticlePageTheme {
        guard matchApp else { return page }
        return style == .dark ? .ink : .paper
    }

    /// The theme for the reader right now. `accent` = the channel's tint.
    func theme(accent: UIColor?, traits: UITraitCollection) -> ArticleTheme {
        ArticleTheme(page: resolvedPage(for: traits.userInterfaceStyle), accent: accent, stepIndex: stepIndex,
                     bodyFont: bodyFont, contentSize: traits.preferredContentSizeCategory)
    }

    /// The editor is WYSIWYG at step 1.0 and the sans body (4.3.3), in the app's appearance.
    static func editorTheme(accent: UIColor?, traits: UITraitCollection) -> ArticleTheme {
        ArticleTheme(page: traits.userInterfaceStyle == .dark ? .ink : .paper, accent: accent, stepIndex: 0,
                     bodyFont: .sans, contentSize: traits.preferredContentSizeCategory)
    }

    /// Sign-out: the next account starts from the defaults.
    func reset() {
        stepIndex = 0
        bodyFont = .sans
        page = .paper
        matchApp = true
        keepAwake = false
        for k in [Key.step, Key.font, Key.theme, Key.matchApp, Key.keepAwake] {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }
}
