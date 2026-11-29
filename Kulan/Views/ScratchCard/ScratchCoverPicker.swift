import SwiftUI
import UIKit

/// The cover picker the photo editor opens from its Scratch Card button (owner 2026-11-29). One tile
/// per theme: its gradient and first sticker, Plain as the photo itself blurred. Picking a tile
/// turns the send into a Scratch Card; "Off" sends a normal photo again.
struct ScratchCoverPicker: View {
    let photo: UIImage
    let selected: ScratchCover?
    let onPick: (ScratchCover?) -> Void

    /// The sheet's height: room for the title and the two rows of tiles, and for "Send as a Normal
    /// Photo" when a cover is already picked (340 clipped it). Larger text scrolls inside.
    static func sheetHeight(selected: ScratchCover?) -> CGFloat { selected == nil ? 340 : 410 }

    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 12), count: 4) }

    var body: some View {
        ScrollView {
            content
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Scratch Card").font(.title3.weight(.bold))
                Text("They rub the cover away to see your photo.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(ScratchCover.allCases) { cover in
                    Button { onPick(cover) } label: { tile(cover) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(cover.title) cover")
                        .accessibilityAddTraits(selected == cover ? .isSelected : [])
                }
            }
            if selected != nil {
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

    @ViewBuilder private func tile(_ cover: ScratchCover) -> some View {
        VStack(spacing: 6) {
            ZStack {
                if cover.themed {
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
