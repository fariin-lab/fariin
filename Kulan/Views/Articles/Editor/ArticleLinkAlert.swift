import SwiftUI
import UIKit

// THE LINK ALERT (SPEC.md 4.3.8): a centred glass alert "Add link" / "Edit link". With selected words
// it says what the link shows as; with a bare caret it also asks for the words. The app never reads
// the clipboard by itself (R47): the system Paste button appears when the clipboard holds text, and
// its tap is the permission. Save trims, adds https:// when there is no scheme and runs the article
// link rules; a bad address shakes the field and says so. An empty address on an existing link
// removes it.

@MainActor enum ArticleLinkAlertDoor {
    private static var window: UIWindow?
    private static weak var previousKey: UIWindow?

    /// `onSave(words, address)` returns false when the address can't be used (the alert stays).
    static func show(isEdit: Bool, shownAs: String?, address: String, accent: UIColor,
                     onSave: @escaping (String, String) -> Bool, onRemove: (() -> Void)?) {
        guard window == nil, let scene = AppWindow.windowScene else { return }
        previousKey = AppWindow.keyWindow
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.backgroundColor = .clear
        let alert = ArticleLinkAlert(isEdit: isEdit, shownAs: shownAs, needsText: shownAs == nil, initialAddress: address,
                                     accent: Color(accent), onSave: onSave, onRemove: onRemove, onClose: { close() })
        let host = UIHostingController(rootView: alert)
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.makeKeyAndVisible()
        window = w
    }

    private static func close() {
        window?.isHidden = true
        window = nil
        previousKey?.makeKey()
    }
}

struct ArticleLinkAlert: View {
    let isEdit: Bool
    let shownAs: String?
    let needsText: Bool
    let initialAddress: String
    let accent: Color
    let onSave: (String, String) -> Bool
    let onRemove: (() -> Void)?
    let onClose: () -> Void

    @State private var words = ""
    @State private var address = ""
    @State private var bad = false
    @State private var shake: CGFloat = 0
    @State private var shown = false
    @State private var canPaste = false
    @FocusState private var field: Field?

    private enum Field { case words, address }

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.35 : 0)
                .ignoresSafeArea()
                .onTapGesture { close() }
            if shown {
                card
                    .transition(.scale(scale: 1.08).combined(with: .opacity))
            }
        }
        .onAppear {
            address = initialAddress
            canPaste = UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs
            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = true }
            field = needsText ? .words : .address
        }
    }

    private var helper: String {
        if bad { return "This link can't be used." }
        if let shownAs, !shownAs.isEmpty { return "Shows as \u{201C}\(shownAs.prefix(60))\u{201D}" }
        return "Add the words and the address."
    }

    private var card: some View {
        VStack(spacing: 0) {
            Text(isEdit ? "Edit link" : "Add link")
                .font(.system(size: 17, weight: .semibold))
                .padding(.top, 22)
            Text(helper)
                .font(.system(size: 14))
                .foregroundStyle(bad ? Color.red : Color.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.top, 6)
                .padding(.horizontal, 20)
            VStack(spacing: 8) {
                if needsText {
                    TextField("Text", text: $words)
                        .focused($field, equals: .words)
                        .submitLabel(.next)
                        .onSubmit { field = .address }
                        .modifier(ArticleAlertField())
                }
                HStack(spacing: 6) {
                    TextField("Address", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($field, equals: .address)
                        .submitLabel(.done)
                        .onSubmit { save() }
                        .onChange(of: address) { _, _ in if bad { bad = false } }
                    if canPaste {
                        PasteButton(payloadType: String.self) { strings in
                            let s = strings.first ?? ""
                            Task { @MainActor in address = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                }
                .modifier(ArticleAlertField())
                .modifier(ArticleShake(amount: shake))
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            VStack(spacing: 8) {
                pill("Save", color: accent, weight: .semibold) { save() }
                if isEdit, let onRemove {
                    pill("Remove link", color: .red, weight: .regular) {
                        onRemove()
                        close()
                    }
                }
                pill("Cancel", color: .primary, weight: .regular) { close() }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 14)
        }
        .frame(width: 300)
        .liquidGlass(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private func pill(_ title: String, color: Color, weight: Font.Weight, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: weight))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func save() {
        if onSave(words, address) {
            close()
            return
        }
        bad = true
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        shake = 0
        withAnimation(.linear(duration: 0.3)) { shake = 1 }
    }

    private func close() {
        guard shown else { return }
        field = nil
        withAnimation(.easeOut(duration: 0.2)) { shown = false } completion: { onClose() }
    }
}

private struct ArticleAlertField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

/// Three swings of 8 pt over the animation (0 -> 1).
private struct ArticleShake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let x = 8 * sin(amount * .pi * 6) * (1 - amount * 0.3)
        return ProjectionTransform(CGAffineTransform(translationX: amount >= 1 ? 0 : x, y: 0))
    }
}
