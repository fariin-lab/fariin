import AVFoundation
import SwiftUI
import UIKit

// ⛔ SCREEN C: FINISH — the last step before Create (SPEC 7.2). The made sticker loops in a small
// preview as soon as the encode is done; an emoji (1 to 3, the first is required), up to 10 words to
// find it by, and the "Share to Popular" switch.
//
// PRIVATE BY DEFAULT (manager decision, owner's order 2026-12-01): the switch is created OFF every
// time this sheet opens and is never remembered. On, it says plainly what sharing means. The server
// decides who may share (`stkGate`); a "no" is shown in its own words and the switch stays off.

struct StickerFinishSheet: View {
    @ObservedObject var model: StickerVideoMakerModel

    @State private var wordDraft = ""
    @State private var wordNote: String?
    @State private var share = false              // ALWAYS starts off (R7d)
    @State private var askRules = false           // first time on: the short rules, Agree / Not now (SPEC 6)
    @State private var gate: StickerService.Gate?
    @State private var gateAt: Date?

    private var emojis: [String] { Self.cleanEmojis(model.finishEmoji).map { String($0) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                StickerFinishPreview(output: model.encoded?.output, failed: model.encodeFailed)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                if model.encodeFailed { encodeFailedRow }
                emojiSection
                wordsSection
                if showsShareSwitch { shareSection }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { buttons }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .storyAlwaysDark()
        .onAppear {
            share = false
            if model.finishEmoji.isEmpty {
                model.finishEmoji = StickerTextRender.firstEmoji(model.texts) ?? StickerMakerMemory.lastEmoji ?? ""
            }
        }
        .task {
            guard showsShareSwitch, model.source.origin == .made else { return }
            gate = await StickerService.gate()
            gateAt = Date()
        }
    }

    // MARK: Emoji

    private var emojiSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Emoji for this sticker")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))
            StickerEmojiField(text: $model.finishEmoji)
                .frame(height: 48)
                .padding(.horizontal, 12)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if emojis.isEmpty {
                Text("Pick at least one emoji. People find stickers by it.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    /// Emoji only, each once, at most 3, in the order typed.
    static func cleanEmojis(_ s: String) -> [Character] {
        var out: [Character] = []
        for c in s where c.isStickerEmoji && !out.contains(c) {
            out.append(c)
            if out.count == VideoStickerSpec.maxEmojis { break }
        }
        return out
    }

    // MARK: Words

    private var wordsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Words to find it")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))
            if !model.finishWords.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.finishWords, id: \.self) { w in
                            Button {
                                model.finishWords.removeAll { $0 == w }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(w).font(.subheadline)
                                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .background(Color.white.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(w)")
                        }
                    }
                }
            }
            if model.finishWords.count < VideoStickerSpec.maxKeywords {
                TextField("", text: $wordDraft, prompt: Text("Add a word").foregroundStyle(.white.opacity(0.4)))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .onSubmit { addWord() }
                    .onChange(of: wordDraft) { _, t in
                        wordNote = nil
                        if t.contains(",") { addWord() }
                    }
            }
            if let wordNote {
                Text(wordNote).font(.footnote).foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    private func addWord() {
        let parts = wordDraft.split(separator: ",").map(String.init)
        wordDraft = ""
        for raw in parts {
            let w = raw.lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            guard !w.isEmpty else { continue }
            guard (2...24).contains(w.count) else {
                wordNote = "A word needs 2 to 24 letters."
                continue
            }
            guard !model.finishWords.contains(w) else { continue }
            guard model.finishWords.count < VideoStickerSpec.maxKeywords else {
                wordNote = "Up to \(VideoStickerSpec.maxKeywords) words."
                return
            }
            model.finishWords.append(w)
        }
    }

    // MARK: Share to Popular

    /// The switch is there once sharing is switched on for the app (`config/stickers`).
    private var showsShareSwitch: Bool { StickerFeatures.publish }

    private var canShare: Bool {
        guard model.source.origin == .made, let gate, gate.canPublish, let gateAt else { return false }
        return Date().timeIntervalSince(gateAt) < 3600
    }

    /// Why the switch is off, in the server's words (SPEC 3.2).
    private var shareNote: String? {
        if model.source.origin != .made { return StickerService.words(for: "not-own") }
        guard let gate else { return nil }
        if gate.canPublish { return nil }
        let reason = gate.reason ?? "gate-off"
        if reason == "offline" { return "Connect to share to Popular" }
        return StickerService.words(for: reason)
    }

    private var shareSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { share && canShare }, set: { on in
                if on, canShare, gate?.termsAt == nil { askRules = true } else { share = on && canShare }
            })) {
                Text("Share to Popular")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .disabled(!canShare)
            Text("Anyone on Fariin can find, save and send it. If you stop sharing, copies already sent stay where they are.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            if let shareNote {
                Text(shareNote)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            } else if gate == nil, model.source.origin == .made {
                ProgressView().controlSize(.small).tint(.white)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .alert("Sharing rules", isPresented: $askRules) {
            Button("Agree") {
                share = canShare
                Task { @MainActor in
                    if (try? await StickerService.confirmTerms()) != nil { gate = await StickerService.gate() }
                }
            }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Share only stickers you made yourself. No people without their permission, no nudity or violence.")
        }
    }

    // MARK: Buttons

    private var encodeFailedRow: some View {
        HStack(spacing: 10) {
            Text(StickerMakerError.encode.message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Try again") { model.startEncode() }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
        }
    }

    private var canCreate: Bool { !emojis.isEmpty && !model.encodeFailed }

    private var buttons: some View {
        VStack(spacing: 10) {
            Button { create(send: false) } label: {
                Text(share && canShare ? "Create and share" : "Create")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Color.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            if model.fromChat {
                Button { create(send: true) } label: {
                    Text("Create and send")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .liquidGlass(Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .disabled(!canCreate)
        .opacity(canCreate ? 1 : 0.45)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private func create(send: Bool) {
        guard canCreate else { return }
        if !wordDraft.trimmingCharacters(in: .whitespaces).isEmpty { addWord() }
        model.create(emojis: emojis, keywords: model.finishWords, share: share && canShare, send: send)
    }
}

// MARK: - Preview of the made file

private struct StickerFinishPreview: View {
    let output: VideoStickerEncoder.Output?
    let failed: Bool
    @State private var loop: StickerLoopPlayer?

    private let side: CGFloat = 160

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * VideoStickerSpec.cornerFraction, style: .continuous)
        ZStack {
            Color.white.opacity(0.08)
            if let output {
                // The poster first (frame 0 of the file), then the file itself loops over it.
                Image(uiImage: output.posterImage)
                    .resizable()
                    .scaledToFill()
                if let loop {
                    StickerPlayerLayerView(player: loop.player, gravity: .resizeAspectFill)
                }
            } else if !failed {
                ProgressView().tint(.white)
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .accessibilityLabel("Sticker preview")
        .onAppear { start(output?.mp4) }
        .onChange(of: output?.mp4) { _, url in start(url) }
        .onDisappear {
            loop?.stop()
            loop = nil
        }
    }

    private func start(_ url: URL?) {
        loop?.stop()
        loop = nil
        guard let url else { return }
        let p = StickerLoopPlayer(asset: AVURLAsset(url: url))
        p.loopWhole()
        loop = p
    }
}

// MARK: - Emoji field (opens on the emoji keyboard)

struct StickerEmojiField: UIViewRepresentable {
    @Binding var text: String

    final class Field: UITextField {
        /// The emoji keyboard when the phone has it; the usual keyboard otherwise.
        override var textInputMode: UITextInputMode? {
            UITextInputMode.activeInputModes.first(where: { $0.primaryLanguage == "emoji" }) ?? super.textInputMode
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: StickerEmojiField
        init(_ parent: StickerEmojiField) { self.parent = parent }

        @objc func changed(_ field: UITextField) {
            let cleaned = String(StickerFinishSheet.cleanEmojis(field.text ?? ""))
            if field.text != cleaned { field.text = cleaned }
            parent.text = cleaned
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            field.resignFirstResponder()
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Field {
        let f = Field()
        f.font = .systemFont(ofSize: 30)
        f.textColor = .white
        f.tintColor = .white
        f.returnKeyType = .done
        f.delegate = context.coordinator
        f.attributedPlaceholder = NSAttributedString(
            string: "Tap to pick",
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.4),
                         .font: UIFont.systemFont(ofSize: 17)])
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.accessibilityLabel = "Emoji for this sticker"
        f.text = text
        return f
    }

    func updateUIView(_ f: Field, context: Context) {
        context.coordinator.parent = self
        if f.text != text { f.text = text }
    }
}

// MARK: - The toast after Create

/// A glass pill under the status bar: "Making sticker..." with a ring while the encode still runs,
/// then "Sticker ready" with the poster for 1.5 s. A failure stays a few seconds and a tap on it
/// opens the editor where it was.
@MainActor
final class StickerMakingToast: NSObject {
    private let pill = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let row = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let picture = UIImageView()
    private let label = UILabel()
    private var onTap: (() -> Void)?
    private var shown = false
    private var hideWork: DispatchWorkItem?
    /// Toasts on screen are held here until they leave (the caller's reference may be gone first,
    /// and a tap on a failure still needs this object).
    private static var onScreen: [StickerMakingToast] = []

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    /// `making`: the encode is still running, so the toast shows now. Otherwise it waits for `ready`.
    static func show(making: Bool) -> StickerMakingToast {
        let t = StickerMakingToast()
        if making { t.set(text: "Making sticker...", image: nil, busy: true) }
        return t
    }

    /// A one-off line (a share that did not go through).
    static func note(_ text: String) {
        let t = StickerMakingToast()
        t.set(text: text, image: nil, busy: false)
        t.hide(after: 3.5)
    }

    func ready(poster: UIImage?) {
        set(text: "Sticker ready", image: poster, busy: false)
        hide(after: 1.5)
    }

    func fail(_ text: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        pill.isUserInteractionEnabled = true
        set(text: text, image: nil, busy: false)
        hide(after: 5)
    }

    private override init() {
        super.init()
        pill.clipsToBounds = true
        pill.isUserInteractionEnabled = false
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.layer.cornerRadius = 22
        pill.layer.cornerCurve = .continuous
        spinner.color = .label
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.layer.cornerRadius = 6
        picture.layer.cornerCurve = .continuous
        picture.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .label
        label.numberOfLines = 2
        row.axis = .horizontal
        row.spacing = 8
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(spinner)
        row.addArrangedSubview(picture)
        row.addArrangedSubview(label)
        pill.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            picture.widthAnchor.constraint(equalToConstant: 28),
            picture.heightAnchor.constraint(equalToConstant: 28),
            row.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor, constant: -16),
            row.topAnchor.constraint(equalTo: pill.contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: pill.contentView.bottomAnchor, constant: -8),
        ])
        pill.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    @objc private func tapped() {
        let action = onTap
        onTap = nil
        hide(after: 0)
        action?()
    }

    private func set(text: String, image: UIImage?, busy: Bool) {
        label.text = text
        picture.image = image
        picture.isHidden = image == nil
        spinner.isHidden = !busy
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        guard !shown, let window = Self.window else { return }
        shown = true
        Self.onScreen.append(self)
        window.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            pill.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 8),
            pill.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            pill.widthAnchor.constraint(lessThanOrEqualTo: window.widthAnchor, constant: -32),
        ])
        pill.alpha = 0
        pill.transform = CGAffineTransform(translationX: 0, y: -12)
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            self.pill.alpha = 1
            self.pill.transform = .identity
        }
    }

    private func hide(after delay: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [self] in
            MainActor.assumeIsolated {
                guard self.shown else { return }
                UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseIn], animations: {
                    self.pill.alpha = 0
                    self.pill.transform = CGAffineTransform(translationX: 0, y: -12)
                }, completion: { _ in
                    self.pill.removeFromSuperview()
                    self.shown = false
                    Self.onScreen.removeAll { $0 === self }
                })
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
