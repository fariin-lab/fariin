import SwiftUI
import UIKit

// ⛔ TEXT ON A VIDEO STICKER — owner 2026-12-01 ("can add text"). Up to 3 words or lines, the story
// faces (`TextStoryStyles.uiFont`), 8 colours, an outline, dragged, pinched and turned by hand.
// The text is still for the whole loop and does not follow the zoom (SPEC 7.2).
//
// ONE RENDERER for what the editor shows and what the encoder burns in: the canvas draws the same
// picture `StickerTextRender.image` makes, at its own size, so the sticker is what was on screen.
// Every size is a share of the square's side, so 345 pt on the phone and 512 px in the file agree.

/// One piece of text on the sticker.
struct StickerTextItem: Identifiable, Equatable, Codable {
    var id = UUID()
    var text: String = ""
    var font: Int = 1                  // TextStoryStyles face
    var color: Int = 0                 // StickerTextRender.colors
    var outline: Bool = true
    /// Font size as a share of the square's side.
    var size: CGFloat = 0.11
    /// Centre, 0...1 of the square (top-left origin).
    var x: CGFloat = 0.5
    var y: CGFloat = 0.78
    var rotation: Double = 0           // radians

    var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

enum StickerTextRender {
    static let maxItems = 3
    /// 28 px at 512: the smallest text that still reads in a chat (SPEC 7.2).
    static let minSize: CGFloat = 28.0 / 512
    static let maxSize: CGFloat = 0.24
    /// Text stays 24 px (at 512) inside the edge.
    static let inset: CGFloat = 24.0 / 512

    /// Plain colours, nothing branded: white, black, yellow, orange, red, pink, blue, green.
    static let colors: [UIColor] = [
        .white, .black,
        UIColor(red: 1.00, green: 0.84, blue: 0.04, alpha: 1),
        UIColor(red: 1.00, green: 0.55, blue: 0.10, alpha: 1),
        UIColor(red: 0.96, green: 0.23, blue: 0.23, alpha: 1),
        UIColor(red: 1.00, green: 0.42, blue: 0.70, alpha: 1),
        UIColor(red: 0.20, green: 0.55, blue: 1.00, alpha: 1),
        UIColor(red: 0.20, green: 0.80, blue: 0.40, alpha: 1),
    ]

    static func color(_ i: Int) -> UIColor { colors[abs(i) % colors.count] }

    /// The outline is the opposite of the ink: black round light letters, white round dark ones.
    static func outlineColor(_ i: Int) -> UIColor {
        var white: CGFloat = 0
        color(i).getWhite(&white, alpha: nil)
        return white > 0.55 ? .black : .white
    }

    private static func paragraph() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .natural          // right-to-left text lines up from the right (SPEC 10 #29)
        p.lineBreakMode = .byWordWrapping
        return p
    }

    private static func strings(_ item: StickerTextItem, side: CGFloat) -> (fill: NSAttributedString, stroke: NSAttributedString?) {
        let font = TextStoryStyles.uiFont(item.font, size: max(1, item.size * side))
        let base: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph()]
        var fill = base
        fill[.foregroundColor] = color(item.color)
        let fillText = NSAttributedString(string: item.text, attributes: fill)
        guard item.outline else { return (fillText, nil) }
        var stroke = base
        stroke[.strokeColor] = outlineColor(item.color)
        stroke[.strokeWidth] = 22   // positive = stroke only, % of the font size; centred on the edge
        return (fillText, NSAttributedString(string: item.text, attributes: stroke))
    }

    /// The text's box before turning, in points of a square `side` wide, with room for the outline.
    static func box(_ item: StickerTextItem, side: CGFloat) -> CGSize {
        let (fill, _) = strings(item, side: side)
        let maxW = side * (1 - 2 * inset)
        let r = fill.boundingRect(with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let pad = item.outline ? item.size * side * 0.14 : 2
        return CGSize(width: ceil(r.width) + 2 * pad, height: ceil(r.height) + 2 * pad)
    }

    /// Keeps the centre where the whole box stays inside the safe inset (turning ignored: a
    /// turned box is kept by its unturned size, which is close enough at the angles used).
    static func clampedCentre(_ item: StickerTextItem, side: CGFloat) -> CGPoint {
        let b = box(item, side: side)
        let hw = b.width / 2 / side, hh = b.height / 2 / side
        func clamp(_ v: CGFloat, _ half: CGFloat) -> CGFloat {
            let lo = inset + half, hi = 1 - inset - half
            return lo > hi ? 0.5 : min(hi, max(lo, v))
        }
        return CGPoint(x: clamp(item.x, hw), y: clamp(item.y, hh))
    }

    /// Draws every item into the current context of a square `side` wide.
    static func draw(_ items: [StickerTextItem], side: CGFloat, in ctx: CGContext) {
        for item in items where !item.isBlank {
            let b = box(item, side: side)
            let (fill, stroke) = strings(item, side: side)
            ctx.saveGState()
            ctx.translateBy(x: item.x * side, y: item.y * side)
            ctx.rotate(by: CGFloat(item.rotation))
            ctx.setLineJoin(.round)
            let rect = CGRect(x: -b.width / 2, y: -b.height / 2, width: b.width, height: b.height)
            let pad = item.outline ? item.size * side * 0.14 : 2
            let textRect = rect.insetBy(dx: pad, dy: pad)
            stroke?.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            fill.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            ctx.restoreGState()
        }
    }

    /// The text picture, transparent around the letters. nil when there is no text.
    static func image(_ items: [StickerTextItem], side: CGFloat, scale: CGFloat) -> UIImage? {
        guard items.contains(where: { !$0.isBlank }), side > 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { r in
            draw(items, side: side, in: r.cgContext)
        }
    }

    /// The 512 x 512 picture the encoder lays over every frame.
    static func overlay(_ items: [StickerTextItem]) -> CGImage? {
        image(items, side: CGFloat(VideoStickerSpec.side), scale: 1)?.cgImage
    }

    /// The first emoji typed in the text, to preselect the sticker's emoji.
    static func firstEmoji(_ items: [StickerTextItem]) -> String? {
        for item in items {
            for c in item.text where c.isStickerEmoji { return String(c) }
        }
        return nil
    }
}

extension Character {
    /// A real emoji (not a digit or # that only CAN be one).
    var isStickerEmoji: Bool {
        guard let first = unicodeScalars.first else { return false }
        if first.properties.isEmojiPresentation { return true }
        return first.properties.isEmoji && unicodeScalars.count > 1
    }
}

// MARK: - Writing one text

/// Full screen over the editor while one text is typed: the field in the middle, the face, colour
/// and outline under it, the size slider on the left edge. Done keeps it; an empty text goes.
struct StickerTextEditorOverlay: View {
    @Binding var item: StickerTextItem
    let onDone: () -> Void
    let onDelete: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .onTapGesture { onDone() }
            TextField("", text: $item.text, prompt: Text("Type something").foregroundStyle(.white.opacity(0.5)),
                      axis: .vertical)
                .font(TextStoryStyles.font(item.font, size: 34))
                .foregroundStyle(Color(uiColor: StickerTextRender.color(item.color)))
                .multilineTextAlignment(.center)
                .lineLimit(1...4)
                .focused($focused)
                .padding(.horizontal, 56)
                .onChange(of: item.text) { _, t in
                    // Short words for a small square: 60 characters is already three lines.
                    if t.count > 60 { item.text = String(t.prefix(60)) }
                }
            VStack {
                HStack {
                    Button(role: .destructive) { onDelete() } label: {
                        Image(systemName: "trash").font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .liquidGlass(Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete text")
                    Spacer()
                    Button { onDone() } label: {
                        Text("Done").font(.body.weight(.semibold)).foregroundStyle(.black)
                            .padding(.horizontal, 18).frame(height: 36)
                            .background(Color.white, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                Spacer()
                styleRow
                    .padding(.bottom, 12)
            }
            sizeSlider
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { focused = true }
    }

    private var styleRow: some View {
        HStack(spacing: 10) {
            Button { item.font = (item.font + 1) % 4 } label: {
                Text("Aa").font(TextStoryStyles.font(item.font, size: 17))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .liquidGlass(Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Change font")
            Button { item.outline.toggle() } label: {
                Text("A").font(.system(size: 19, weight: .heavy))
                    .foregroundStyle(item.outline ? .black : .white)
                    .shadow(color: item.outline ? .white : .clear, radius: 0, x: 1, y: 1)
                    .shadow(color: item.outline ? .white : .clear, radius: 0, x: -1, y: -1)
                    .frame(width: 40, height: 40)
                    .liquidGlass(Circle(), interactive: true, tint: item.outline ? Color.white.opacity(0.9) : nil)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.outline ? "Outline on" : "Outline off")
            ForEach(StickerTextRender.colors.indices, id: \.self) { i in
                Button { item.color = i } label: {
                    Circle().fill(Color(uiColor: StickerTextRender.colors[i]))
                        .frame(width: 24, height: 24)
                        .overlay(Circle().strokeBorder(.white, lineWidth: item.color == i ? 3 : 1))
                        .frame(width: 30, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
    }

    /// Vertical, on the left edge: up is bigger.
    private var sizeSlider: some View {
        Slider(value: $item.size, in: StickerTextRender.minSize...StickerTextRender.maxSize)
            .tint(.white)
            .frame(width: 220)
            .rotationEffect(.degrees(-90))
            .frame(width: 44, height: 220)
            .padding(.leading, 4)
            .accessibilityLabel("Text size")
    }
}
