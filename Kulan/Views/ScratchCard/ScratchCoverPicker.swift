import SwiftUI
import UIKit

/// The cover picker the photo editor opens from its Scratch Card button (owner 2026-11-29). One tile
/// per theme: its gradient and first sticker, Plain as the photo itself blurred. Picking a tile
/// turns the send into a Scratch Card; "Off" sends a normal photo again.
struct ScratchCoverPicker: View {
    let photo: UIImage
    let selected: ScratchCover?
    let onPick: (ScratchCover?) -> Void

    static let sheetHeight: CGFloat = 340

    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 12), count: 4) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Scratch Card").font(.system(size: 20, weight: .bold))
                Text("They rub the cover away to see your photo.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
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
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .liquidGlass(Capsule(), interactive: true)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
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
            Text(cover.title).font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected == cover ? Color(hex: 0x3DA1FD) : .primary)
        }
    }
}
