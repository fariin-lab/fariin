import SwiftUI
import UIKit

/// The cover picker the photo editor opens from its Scratch Card button (owner 2026-11-29). One tile
/// per theme: its gradient and first sticker, Plain as the photo itself blurred. Picking a tile
/// turns the send into a Scratch Card; "No Effect", the picked tile tapped again, or "Send as a
/// Normal Photo" takes the cover off (none of them sends).
struct ScratchCoverPicker: View {
    let photo: UIImage
    let selected: ScratchCover?
    let onPick: (ScratchCover?) -> Void

    /// The sheet's height: room for the title and the three rows of cards, and for "Send as a Normal
    /// Photo" when a cover is already picked. Larger text scrolls inside.
    /// Layout D (owner 2026-12-02): No Effect + 8 covers as 3 rows of 3 portrait cards, the name
    /// inside each card. A row is about 128 pt on a 375 pt phone and grows with the width.
    static func sheetHeight(selected: ScratchCover?) -> CGFloat { selected == nil ? 520 : 580 }

    /// The Gift card's picture, drawn at the card's portrait shape (width:height 0.82) so the bow
    /// stays centred; the card's own clip is its only edge (no rim of its own, see d11b93e56).
    private static let giftTile = GiftArt.tile(CGSize(width: 123, height: 150))

    /// Width:height of a card (portrait).
    private static let cardAspect: CGFloat = 0.82
    /// The card's corner (same continuous style as before, layout D radius).
    private static let cardRadius: CGFloat = 20
    /// The old label's blue: the selected card's outline and its name.
    private static let pickBlue = Color(hex: 0x3DA1FD)
    /// The name on the light pastel cards.
    private static let darkName = Color(hex: 0x22252C)

    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 10), count: 3) }

    /// The content's measured height (owner 2026-11-30, screenshot: empty space under "Send as a
    /// Normal Photo"). The sheet is exactly as tall as what it holds; the fixed guess
    /// (`sheetHeight`) only until the first measure, and as a cap so larger text scrolls.
    @State private var fitHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    if abs(h - fitHeight) > 0.5 { fitHeight = h }
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(fitHeight > 0 ? min(fitHeight, Self.sheetHeight(selected: selected) + 140) : Self.sheetHeight(selected: selected))])
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Scratch Card").font(.title3.weight(.bold))
                Text("They rub the cover away to see your photo.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, spacing: 10) {
                // "No Effect" first: the way back to a normal photo (owner 2026-11-30).
                Button { onPick(nil) } label: { noEffectTile }
                    .buttonStyle(.plain)
                    .accessibilityLabel("No Effect")
                    .accessibilityAddTraits(selected == nil ? .isSelected : [])
                ForEach(ScratchCover.allCases) { cover in
                    // Tapping the picked cover again takes it off.
                    Button { onPick(selected == cover ? nil : cover) } label: { tile(cover) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(cover.title) cover")
                        .accessibilityAddTraits(selected == cover ? .isSelected : [])
                }
            }
            if selected != nil {
                // Takes the cover off and goes back to the editor; it does not send.
                Button { onPick(nil) } label: {
                    Text("Send as a Normal Photo")
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity).frame(minHeight: 44)
                        .liquidGlass(Capsule(), interactive: true)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }

    /// The photo as it is, with a slashed circle: no cover.
    private var noEffectTile: some View {
        card(name: "No Effect", on: selected == nil, darkFill: true, emoji: nil, slash: true) {
            ZStack {
                Image(uiImage: photo).resizable().scaledToFill()
                Color.black.opacity(0.25)
            }
        }
    }

    private func tile(_ cover: ScratchCover) -> some View {
        // Dark cards (blurred photo, gift paper) get a white name; the pastel ones a dark name.
        card(name: cover.title, on: selected == cover, darkFill: !cover.themed,
             emoji: cover.themed ? cover.tileEmoji : nil, slash: false) {
            ZStack {
                if cover.isGift {
                    // Red paper, gold ribbon and bow (`GiftArt`), drawn once.
                    Image(uiImage: Self.giftTile).resizable().scaledToFill()
                } else if cover.themed {
                    LinearGradient(colors: cover.gradient.map { Color(uiColor: $0) },
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                } else {
                    Image(uiImage: photo).resizable().scaledToFill()
                        .blur(radius: 9, opaque: true)
                        .overlay(Color.white.opacity(0.2))
                }
            }
        }
    }

    /// One portrait card (layout D, owner 2026-12-02): the fill, the emoji (or the slashed circle)
    /// centred about 40% from the top at about half the card's width, and the name inside at the
    /// bottom. Selected: the blue outline, and the name turns the same blue.
    private func card<Fill: View>(name: String, on: Bool, darkFill: Bool, emoji: String?, slash: Bool,
                                  @ViewBuilder fill: @escaping () -> Fill) -> some View {
        Color.clear
            .aspectRatio(Self.cardAspect, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { g in
                    let w = g.size.width
                    let h = g.size.height
                    ZStack {
                        fill()
                            .frame(width: w, height: h)
                            .clipped()
                        if let e = emoji {
                            Text(e).font(.system(size: (w * 0.48).rounded()))
                                .position(x: w / 2, y: h * 0.40)
                        }
                        if slash {
                            Image(systemName: "circle.slash")
                                .font(.system(size: (w * 0.30).rounded(), weight: .semibold))
                                .foregroundStyle(.white)
                                .position(x: w / 2, y: h * 0.40)
                        }
                    }
                    .frame(width: w, height: h)
                    .overlay(alignment: .bottom) {
                        Text(name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(on ? Self.pickBlue : (darkFill ? Color.white : Self.darkName))
                            .shadow(color: darkFill ? Color.black.opacity(0.45) : .clear, radius: 2, x: 0, y: 1)
                            .padding(.horizontal, 6)
                            .padding(.bottom, 9)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)
                    .strokeBorder(on ? Self.pickBlue : Color.white.opacity(0.12),
                                  lineWidth: on ? 2.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
    }
}
