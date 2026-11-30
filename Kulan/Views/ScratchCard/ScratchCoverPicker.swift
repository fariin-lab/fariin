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

    /// The sheet's height: room for the title and the two rows of tiles, and for "Send as a Normal
    /// Photo" when a cover is already picked (340 clipped it). Larger text scrolls inside.
    /// Three rows since Gift (2026-11-30): No Effect + 8 covers in 4 columns, one row (~100 pt) more.
    static func sheetHeight(selected: ScratchCover?) -> CGFloat { selected == nil ? 440 : 510 }

    /// The Gift tile's picture (about a tile's size; it fills the tile).
    private static let giftTile = GiftArt.tile(CGSize(width: 84, height: 68))

    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 12), count: 4) }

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
        .presentationDetents([.height(fitHeight > 0 ? min(fitHeight, Self.sheetHeight(selected: selected) + 60) : Self.sheetHeight(selected: selected))])
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Scratch Card").font(.title3.weight(.bold))
                Text("They rub the cover away to see your photo.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, spacing: 14) {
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
        let on = selected == nil
        return VStack(spacing: 6) {
            ZStack {
                Image(uiImage: photo).resizable().scaledToFill()
                Color.black.opacity(0.25)
                Image(systemName: "circle.slash").font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(height: 68)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(on ? Color(hex: 0x3DA1FD) : Color.white.opacity(0.12),
                                  lineWidth: on ? 2.5 : 1)
            )
            Text("No Effect").font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(on ? Color(hex: 0x3DA1FD) : .primary)
        }
    }

    @ViewBuilder private func tile(_ cover: ScratchCover) -> some View {
        VStack(spacing: 6) {
            ZStack {
                if cover.isGift {
                    // Red paper, gold ribbon and bow (`GiftArt`), drawn once.
                    Image(uiImage: Self.giftTile).resizable().scaledToFill()
                } else if cover.themed {
                    LinearGradient(colors: cover.gradient.map { Color(uiColor: $0) },
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    if let e = cover.tileEmoji { Text(e).font(.system(size: 30)) }
                } else {
                    Image(uiImage: photo).resizable().scaledToFill()
                        .blur(radius: 9, opaque: true)
                        .overlay(Color.white.opacity(0.2))
                }
            }
            .frame(height: 68)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(selected == cover ? Color(hex: 0x3DA1FD) : Color.white.opacity(0.12),
                                  lineWidth: selected == cover ? 2.5 : 1)
            )
            Text(cover.title).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(selected == cover ? Color(hex: 0x3DA1FD) : .primary)
        }
    }
}
