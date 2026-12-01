import SwiftUI

// "CONTENTS" (SPEC.md 4.2.3): the article's section headings (`h1`), shown when it has three or more.
// A glass popover from the capsule; a tap closes it and scrolls the heading under the capsule.

struct ArticleContentsSheet: View {
    struct Item: Identifiable {
        let id: String
        let text: String
    }

    let items: [Item]
    let accent: Color
    let onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Contents")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        row(i, item)
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .frame(width: 320)
    }

    private func row(_ i: Int, _ item: Item) -> some View {
        Button {
            onPick(item.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(i + 1)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accent)
                    .frame(width: 22, alignment: .trailing)
                Text(item.text)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Section \(i + 1): \(item.text)")
    }
}
