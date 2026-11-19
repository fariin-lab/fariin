import SwiftUI
import UIKit

/// Settings > Appearance > Plus Bubble Style (owner 2026-11-19, Fariin Plus feature `bubbleStyles`,
/// the approved preview): a live preview with one incoming and one outgoing bubble, then the styles
/// two to a row, Classic first. A tap applies at once through the server (`PlusBubbleStore.choose`);
/// the other person in a one-to-one chat sees the style on the messages I send.
///
/// Only while Plus is visible for this account and the feature is not "off" (the row is hidden
/// otherwise, and the page closes if that changes while it is open). Without Plus the styles are
/// shown, and a tap on one says it comes with Fariin Plus; Classic always works.
struct PlusBubbleStylePage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var plus = PlusStore.shared
    private var store = PlusBubbleStore.shared
    /// The tile just tapped, shown as chosen while the server answers.
    @State private var pending: String??
    @State private var busy = false
    @State private var message: String?

    private var dark: Bool { scheme == .dark }
    private var strong: Bool { contrast == .increased }

    /// The style in effect: nil = Classic. A style whose Plus ended reads as Classic.
    private var saved: String? { store.mine?.active == true ? store.mine?.style : nil }
    private var shown: String? { pending ?? saved }

    var body: some View {
        List {
            Section {
                preview
                    .listRowInsets(EdgeInsets())
            }
            Section {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    tile(nil)
                    ForEach(PlusBubbles.ids, id: \.self) { tile($0) }
                }
                .padding(.vertical, 12)
                .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            } footer: {
                Text("In chats with one person, the other person sees your style on the messages you send. Messages sent with another bubble style keep it.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Bubble Style")
        .navigationBarTitleDisplayMode(.inline)
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .onChange(of: plus.visible) { _, on in if !on { dismiss() } }
        .onChange(of: plus.state("bubbleStyles")) { _, s in if s == .off { dismiss() } }
    }

    // MARK: - Preview

    private var preview: some View {
        let s = PlusBubbles.style(shown, strong: strong)
        return VStack(spacing: 6) {
            HStack {
                Text("Nice colours")
                    .font(Font(BubbleMetrics.bodyFont as CTFont))
                    .foregroundStyle(Color(.label))
                    .lineLimit(1)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                Spacer(minLength: 40)
            }
            HStack {
                Spacer(minLength: 40)
                Text("\(s?.name ?? PlusBubbles.classicName) style")
                    .font(Font(BubbleMetrics.bodyFont as CTFont))
                    .foregroundStyle(textColor(s))
                    .lineLimit(1)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background { fill(s, corner: 18) }
                    .id(s?.id ?? "classic")
                    .transition(.opacity)
            }
            .animation(.easeInOut(duration: 0.18), value: s?.id)
        }
        .padding(14)
        .background {
            ChatWallpaperBackground(cid: "__default__")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Preview, \(s?.name ?? PlusBubbles.classicName)")
    }

    // MARK: - Tiles

    private func tile(_ id: String?) -> some View {
        let s = PlusBubbles.style(id, strong: strong)
        let isOn = shown == id
        let name = s?.name ?? PlusBubbles.classicName
        return Button { pick(id) } label: {
            ZStack(alignment: .topTrailing) {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(textColor(s))
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .background { fill(s, corner: 16) }
                if isOn {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(6)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor : .clear, lineWidth: 2.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder private func fill(_ s: BubbleStyle?, corner: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        if let look = s?.look(dark) {
            shape.fill(LinearGradient(colors: look.fill.map { Color(hex: $0) },
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
        } else {
            // Classic: the app's own bubble.
            shape.fill(Theme.defaultBubble(dark))
        }
    }

    private func textColor(_ s: BubbleStyle?) -> Color {
        guard let s else { return .white }
        return Color(hex: s.look(dark).text)
    }

    // MARK: - Choosing

    private func pick(_ id: String?) {
        guard !busy, id != saved else { return }
        // A Plus style without Plus: say so, change nothing. Classic always works.
        if id != nil, plus.state("bubbleStyles") != .on {
            message = "These bubble styles come with Fariin Plus."
            return
        }
        Haptics.impact(.light)
        pending = .some(id)
        busy = true
        Task { @MainActor in
            defer { busy = false; pending = nil }
            do {
                try await store.choose(id)
                // My all-chats free style would put its own look on every new message and hide
                // this one; a chat's own pick stays (it was chosen for that chat).
                if id != nil, BubbleStyles.current != nil { BubbleStyles.current = nil }
            } catch PlusBubbleStore.ChooseError.refused(let words) {
                message = words
            } catch {
                message = "Couldn't change your bubble style. Try again."
            }
        }
    }
}
