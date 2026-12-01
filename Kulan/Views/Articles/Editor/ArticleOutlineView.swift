import SwiftUI
import UIKit

// OUTLINE (SPEC.md 4.3.11): the article as 56 pt rows (headings in their font, pictures as 40 pt
// thumbs with their caption, paragraphs as one grey line, dividers as three dots). Touch and hold a row
// to drag it; moving a heading moves its whole section (up to the next heading of the same or a higher
// level). VoiceOver: Move up, Move down, Delete. Tap a row: back to writing with the caret there.

struct ArticleOutlineItem: Identifiable, Equatable {
    enum Kind: Equatable { case heading, subheading, text, list, quote, code, picture, divider, unknown }
    let id: String
    let kind: Kind
    let text: String
    let pictureKey: String?

    static func make(_ blocks: [ArticleBlock]) -> [ArticleOutlineItem] {
        blocks.map { b in
            let line = b.text.replacingOccurrences(of: "\n", with: " ")
            switch b.kind {
            case .heading: return ArticleOutlineItem(id: b.id, kind: .heading, text: line, pictureKey: nil)
            case .subheading: return ArticleOutlineItem(id: b.id, kind: .subheading, text: line, pictureKey: nil)
            case .paragraph: return ArticleOutlineItem(id: b.id, kind: .text, text: line, pictureKey: nil)
            case .bullet, .numbered: return ArticleOutlineItem(id: b.id, kind: .list, text: line, pictureKey: nil)
            case .quote, .pull: return ArticleOutlineItem(id: b.id, kind: .quote, text: line, pictureKey: nil)
            case .code: return ArticleOutlineItem(id: b.id, kind: .code, text: line, pictureKey: nil)
            case .image(let img):
                return ArticleOutlineItem(id: b.id, kind: .picture, text: img.cap ?? "", pictureKey: img.k)
            case .divider: return ArticleOutlineItem(id: b.id, kind: .divider, text: "", pictureKey: nil)
            case .unknown: return ArticleOutlineItem(id: b.id, kind: .unknown, text: ArticleDecor.unknownText, pictureKey: nil)
            }
        }
    }
}

struct ArticleOutlineView: View {
    let accent: Color
    /// A thumbnail for a picture key (local file or uploaded).
    let loadThumb: (String) async -> UIImage?
    /// Moves the block (and, for a heading, its section) to before row `destination`; returns the new rows.
    let onMove: (String, Int) -> [ArticleOutlineItem]
    let onDelete: (String) -> [ArticleOutlineItem]
    let onPick: (String) -> Void
    let onClose: () -> Void

    @State var items: [ArticleOutlineItem]

    var body: some View {
        NavigationStack {
            List {
                ForEach(items) { item in
                    row(item)
                        .frame(minHeight: 56)
                        .contentShape(Rectangle())
                        .onTapGesture { onPick(item.id) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction(named: "Move up") { moveBy(item.id, -1) }
                        .accessibilityAction(named: "Move down") { moveBy(item.id, 1) }
                        .accessibilityAction(named: "Delete") { items = onDelete(item.id) }
                }
                .onMove { from, to in
                    guard let first = from.first, first < items.count else { return }
                    items = onMove(items[first].id, to)
                }
                .onDelete { offsets in
                    guard let first = offsets.first, first < items.count else { return }
                    items = onDelete(items[first].id)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Outline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onClose() }
                }
            }
        }
    }

    private func moveBy(_ id: String, _ delta: Int) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let dest = delta < 0 ? i - 1 : i + 2
        guard dest >= 0, dest <= items.count else { return }
        items = onMove(id, dest)
    }

    @ViewBuilder
    private func row(_ item: ArticleOutlineItem) -> some View {
        switch item.kind {
        case .heading:
            Text(item.text.isEmpty ? "Heading" : item.text)
                .font(.system(size: 20, weight: .bold, design: .serif))
                .lineLimit(1)
        case .subheading:
            Text(item.text.isEmpty ? "Subheading" : item.text)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .padding(.leading, 12)
        case .picture:
            HStack(spacing: 12) {
                ArticleOutlineThumb(key: item.pictureKey ?? "", load: loadThumb)
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(item.text.isEmpty ? "Picture" : item.text)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case .divider:
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(Color.secondary.opacity(0.6)).frame(width: 4, height: 4) }
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Divider")
        default:
            Text(item.text.isEmpty ? "Empty line" : item.text)
                .font(.system(size: 15, design: item.kind == .code ? .monospaced : .default))
                .foregroundStyle(item.text.isEmpty ? Color.secondary.opacity(0.5) : Color.secondary)
                .lineLimit(1)
                .padding(.leading, item.kind == .list || item.kind == .quote ? 12 : 0)
        }
    }
}

private struct ArticleOutlineThumb: View {
    let key: String
    let load: (String) async -> UIImage?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .task(id: key) { image = await load(key) }
    }
}
