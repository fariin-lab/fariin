import SwiftUI
import UIKit

// THE Aa POPOVER (SPEC.md 4.2.4). Our own control, not a copy of anybody's sheet: a live sample line
// in the chosen face, size and page; a glass track with four detents; Sans / Serif, each word drawn
// in its own face; three page swatches that lift when picked; two switches. Global per device
// (`ArticleReaderPrefs`, written only through its setters). Every change calls `onChange`, and the
// reader applies it at once with the block at the top kept in place.

struct ArticleReaderSettingsView: View {
    let accent: UIColor
    let onChange: () -> Void

    static let height: CGFloat = 452
    private var prefs: ArticleReaderPrefs { ArticleReaderPrefs.shared }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sizeCategory) private var sizeCategory

    private var accentColor: Color { Color(uiColor: accent) }

    private var preview: ArticleTheme {
        let style: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
        return ArticleTheme(page: prefs.resolvedPage(for: style), accent: accent, stepIndex: prefs.stepIndex,
                            bodyFont: prefs.bodyFont, contentSize: UIContentSizeCategory(sizeCategory))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            sample
            sizeRow
            fontRow
            pageRow
            VStack(spacing: 12) {
                Toggle("Match app appearance", isOn: Binding(
                    get: { prefs.matchApp },
                    set: { prefs.setMatchApp($0); onChange() }))
                Toggle("Keep screen on while reading", isOn: Binding(
                    get: { prefs.keepAwake },
                    set: { prefs.setKeepAwake($0); onChange() }))
            }
            .font(.system(size: 15))
            .tint(accentColor)
        }
        .padding(20)
        .frame(width: 300)
    }

    // MARK: Rows

    private var sample: some View {
        let t = preview
        return Text("The river rose 2 m in a week.")
            .font(Font(t.font(.body) as CTFont))
            .foregroundStyle(Color(uiColor: t.palette.text))
            .lineLimit(2)
            .minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .frame(height: 64)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: t.palette.page)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .animation(.easeOut(duration: 0.2), value: prefs.stepIndex)
            .accessibilityLabel("Sample text")
    }

    private var sizeRow: some View {
        HStack(spacing: 12) {
            Text("A").font(.system(size: 13, weight: .semibold)).accessibilityHidden(true)
            ArticleSizeTrack(index: prefs.stepIndex, count: ArticleTheme.steps.count, accent: accentColor) { i in
                prefs.setStep(i)
                onChange()
            }
            Text("A").font(.system(size: 20, weight: .semibold)).accessibilityHidden(true)
        }
    }

    private var fontRow: some View {
        HStack(spacing: 4) {
            segment("Sans", font: .system(size: 16, weight: .semibold), on: prefs.bodyFont == .sans) {
                prefs.setBodyFont(.sans)
            }
            segment("Serif", font: .system(size: 16, weight: .semibold, design: .serif), on: prefs.bodyFont == .serif) {
                prefs.setBodyFont(.serif)
            }
        }
        .padding(4)
        .liquidGlass(Capsule())
    }

    private func segment(_ title: String, font: Font, on: Bool, _ pick: @escaping () -> Void) -> some View {
        Button {
            guard !on else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            pick()
            onChange()
        } label: {
            Text(title)
                .font(font)
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(Capsule().fill(on ? Color.primary.opacity(0.12) : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var pageRow: some View {
        let style: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
        let current = prefs.resolvedPage(for: style)
        return HStack(spacing: 18) {
            ForEach(ArticlePageTheme.allCases, id: \.self) { t in
                swatch(t, selected: current == t)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func swatch(_ t: ArticlePageTheme, selected: Bool) -> some View {
        let pal = ArticlePalette.of(t)
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { prefs.setPage(t) }
            onChange()
        } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(uiColor: pal.page))
                    .frame(width: 52, height: 64)
                    .overlay(
                        Text("Ag")
                            .font(.system(size: 20, weight: .semibold, design: .serif))
                            .foregroundStyle(Color(uiColor: pal.text)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                    .offset(y: selected ? -2 : 0)
                Capsule()
                    .fill(selected ? accentColor : Color.clear)
                    .frame(width: 16, height: 2)
                Text(t.title).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(t.title) page")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One glass track with a thumb and a detent per size; a selection tick per detent.
struct ArticleSizeTrack: View {
    let index: Int
    let count: Int
    let accent: Color
    let onPick: (Int) -> Void

    @State private var dragX: CGFloat?
    private let inset: CGFloat = 18

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let usable = max(1, w - 2 * inset)
            let step = usable / CGFloat(max(1, count - 1))
            let thumbX = dragX ?? (inset + step * CGFloat(index))
            ZStack {
                Color.clear.liquidGlass(Capsule())
                ForEach(0..<count, id: \.self) { i in
                    Circle()
                        .fill(Color.primary.opacity(0.25))
                        .frame(width: 5, height: 5)
                        .position(x: inset + step * CGFloat(i), y: geo.size.height / 2)
                }
                Circle()
                    .fill(accent)
                    .frame(width: 22, height: 22)
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let x = min(max(v.location.x, inset), w - inset)
                    dragX = x
                    let i = min(max(Int(((x - inset) / step).rounded()), 0), count - 1)
                    if i != index {
                        UISelectionFeedbackGenerator().selectionChanged()
                        onPick(i)
                    }
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { dragX = nil }
                })
        }
        .frame(height: 36)
        .accessibilityElement()
        .accessibilityLabel("Text size")
        .accessibilityValue("\(index + 1) of \(count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: if index < count - 1 { onPick(index + 1) }
            case .decrement: if index > 0 { onPick(index - 1) }
            @unknown default: break
            }
        }
    }
}
