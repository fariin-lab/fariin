import SwiftUI
import UIKit

// UNUSED since 2026-11-20: "…" → Edit Story (the full story editor, `StoryEditSeed`) replaced it; kept until Edit Story ships.
// ⛔ EDIT OR ADD A POSTED STORY'S CAPTION, the reference app's way (owner 2026-11-20; first built as
// a form sheet 2026-10-27, taken off the menu 2026-10-28, back now in this shape).
//
// My own story's "…" offers "Edit Caption" (it has one) or "Add Caption" (it has none). The tap
// pauses the story and puts THIS over it: the story dimmed behind, and at the bottom the same caption
// pill the story editor posts with (`StoryCaptionField` in the dark-tinted glass), the current caption
// in it and the keyboard up. Done hands the new words back; an empty field means "no caption".
// Cancel, or a tap on the dimmed story, leaves everything as it was. The viewer resumes either way
// (`sheetUp` holds it while `editCaption` is set).
//
// Only the caption changes. The picture, the audience and the views stay; the story rule lets the
// author change the caption and freezes the media.
//
// ⚠️ THE KEYBOARD LIFT IS OURS, NOT THE HOST'S. This layer ignores every safe area and reads the
// keyboard's frame itself, so it rides the keyboard the same way whatever the viewer's hosting
// controller does with its keyboard region (see `StoryComposerHostVC` and the emoji-key freeze).
struct StoryCaptionEditor: View {
    let initial: String
    var onCancel: () -> Void
    var onDone: (String) -> Void

    @State private var text: String
    @State private var focused = false
    @State private var keyboard: CGFloat = 0
    /// The posting caption's cap, the same constant (`StoryEditorView.captionBar`).
    private let limit = StoryText.charLimit

    init(initial: String, onCancel: @escaping () -> Void, onDone: @escaping (String) -> Void) {
        self.initial = initial
        self.onCancel = onCancel
        self.onDone = onDone
        _text = State(initialValue: String(initial.prefix(StoryText.charLimit)))
    }

    private var clean: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var changed: Bool { clean != initial.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static var homeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.bottom }.max() ?? 0
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // The story behind, dimmed. Light on purpose: the library already lays its reply dim
            // (0.4, `StoryDetailView.replyDimOn`) over the card whenever a keyboard is up, so this
            // only covers the frame around it and the moment before the keys arrive. A tap on it is
            // Cancel.
            Color.black.opacity(0.15)
                .contentShape(Rectangle())
                .onTapGesture { cancel() }

            VStack(spacing: 10) {
                HStack {
                    Button("Cancel") { cancel() }
                        .font(.system(size: 17))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    Spacer()
                    Text("\(text.count)/\(limit)")
                        .font(.system(size: 13)).monospacedDigit()
                        .foregroundStyle(.white.opacity(text.count >= limit ? 1 : 0.7))
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                }
                .padding(.horizontal, 6)

                HStack(alignment: .bottom, spacing: 8) {
                    captionPill
                    Button { done() } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(Circle(), interactive: true, tint: .accentColor)
                    .opacity(changed ? 1 : 0.5)
                    .disabled(!changed)
                    .accessibilityLabel("Done")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, (keyboard > 0 ? keyboard : Self.homeInset) + 8)
        }
        .ignoresSafeArea()
        .onAppear { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let info = note.userInfo,
                  let end = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
            // Audit 2026-11-26 (A57): was screen height minus the frame's top, so a floating iPad
            // keyboard (or a zero frame) lifted the caption off the top. The docked overlap of our
            // own window; the same number as before on an iPhone.
            let h = AppWindow.keyboardOverlap(end)
            let dur = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeOut(duration: dur)) { keyboard = h }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            let dur = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeOut(duration: dur)) { keyboard = 0 }
        }
    }

    /// The story editor's caption pill (`StoryEditorView.captionBar`) without the + and the
    /// lifetime ring, which belong to posting.
    private var captionPill: some View {
        StoryCaptionField(text: $text, focused: $focused)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Add a caption...").foregroundStyle(Color.white.opacity(0.6))
                        .allowsHitTesting(false)
                }
            }
            .padding(.vertical, 6)
            .onChange(of: text) { _, v in if v.count > limit { text = String(v.prefix(limit)) } }
            .padding(.horizontal, 16)
            .frame(minHeight: 40)
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .onTapGesture { focused = true }
            .liquidGlass(RoundedRectangle(cornerRadius: 26, style: .continuous),
                         tint: .black.opacity(0.28))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }

    private func cancel() {
        focused = false
        onCancel()
    }

    private func done() {
        guard changed else { cancel(); return }
        focused = false
        onDone(clean)
    }
}
