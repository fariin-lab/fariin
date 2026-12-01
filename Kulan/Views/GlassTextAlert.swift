import SwiftUI
import UIKit

// ⛔ owner 2026-12-01 (sticker sets, vsticker SETS-SPEC 3.3): the name card for "New Sticker Set" and
// "Rename Set". The same centred liquid glass card as `GlassConfirmAlert` (stacked pills), with one
// text field: 44 pt, corner 12, a "12/32" counter only after 24 characters, Return = the main pill,
// the keyboard up with the card. `problem` returns a red line under the field (a name already used),
// which also turns the main pill off. Its own key window, so the field can take the keyboard over a
// sheet or the sticker panel.

@MainActor enum GlassTextDoor {
    private static var window: UIWindow?
    private static weak var previousKey: UIWindow?

    static func show(title: String, message: String?, placeholder: String, initial: String = "",
                     confirm: String, limit: Int = StickerSetLimits.nameGraphemes,
                     problem: @escaping @MainActor (String) -> String? = { _ in nil },
                     onConfirm: @escaping @MainActor (String) -> Void) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        previousKey = scene.windows.first { $0.isKeyWindow }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: GlassTextAlert(
            title: title, message: message, placeholder: placeholder, initial: initial, confirm: confirm,
            limit: limit, problem: problem, onConfirm: onConfirm, onClose: { close() }))
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.makeKeyAndVisible()   // key, so the field can take the keyboard
        window = w
    }

    private static func close() {
        window?.isHidden = true
        window = nil
        previousKey?.makeKey()
        previousKey = nil
    }
}

struct GlassTextAlert: View {
    let title: String
    let message: String?
    let placeholder: String
    let initial: String
    let confirm: String
    let limit: Int
    let problem: @MainActor (String) -> String?
    let onConfirm: @MainActor (String) -> Void
    let onClose: () -> Void

    @State private var shown = false
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var issue: String? { trimmed.isEmpty ? nil : problem(text) }
    private var canConfirm: Bool { !trimmed.isEmpty && issue == nil }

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
            text = initial
            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = true }
            // With the card, not after another tap.
            DispatchQueue.main.async { focused = true }
        }
    }

    private var card: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 22).padding(.horizontal, 20)
            if let message {
                Text(message)
                    .font(.system(size: 14))
                    .multilineTextAlignment(.center)
                    .padding(.top, 6).padding(.horizontal, 20)
            }
            HStack(spacing: 8) {
                TextField(placeholder, text: $text)
                    .font(.system(size: 17))
                    .focused($focused)
                    .submitLabel(.done)
                    .textInputAutocapitalization(.sentences)
                    .onSubmit { if canConfirm { done() } }
                    .onChange(of: text) { _, new in
                        if new.count > limit { text = String(new.prefix(limit)) }
                    }
                if text.count > limit - 8 {
                    Text("\(text.count)/\(limit)")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 14).padding(.top, 14)
            if let issue {
                Text(issue)
                    .font(.system(size: 13))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6).padding(.horizontal, 20)
            }
            VStack(spacing: 8) {
                button(confirm, color: canConfirm ? .primary : Color(.tertiaryLabel), weight: .semibold) {
                    if canConfirm { done() }
                }
                .disabled(!canConfirm)
                button("Cancel", color: .primary, weight: .regular) { close() }
            }
            .padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 14)
        }
        .frame(width: 290)
        .liquidGlass(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private func button(_ title: String, color: Color, weight: Font.Weight,
                        _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: weight))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity).frame(height: 48)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func done() {
        let name = trimmed
        focused = false
        onConfirm(name)
        close()
    }

    private func close() {
        guard shown else { return }
        focused = false
        withAnimation(.easeOut(duration: 0.2)) { shown = false } completion: { onClose() }
    }
}
