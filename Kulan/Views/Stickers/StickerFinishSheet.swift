import AVFoundation
import SwiftUI
import UIKit

// ⛔ SCREEN C: FINISH — the last step before Create. The made sticker loops in a small preview as
// soon as the encode is done; under it Create (and "Create and send" when the maker was opened from
// a chat). That is all.
//
// OWNER 2026-12-01 (SPEC 17.3): no "Emoji for this sticker", no "Words to find it", no "Share to
// Popular" switch. The search words are made by the phone at create time (StickerAutoTerms), and
// nothing a user makes is ever public unless the owner approved it (SPEC 17.6).

struct StickerFinishSheet: View {
    @ObservedObject var model: StickerVideoMakerModel
    /// The measured height of preview + buttons; the sheet is exactly that tall (owner 2026-12-03:
    /// the half-screen detent left a big empty gap between the preview and Create).
    @State private var contentHeight: CGFloat = 340

    var body: some View {
        VStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                StickerFinishPreview(output: model.encoded?.output, failed: model.encodeFailed)
                    .frame(maxWidth: .infinity)
                if model.encodeFailed { encodeFailedRow }
            }
            .padding(.horizontal, 16)
            buttons
        }
        .padding(.top, 28)   // clear of the drag indicator
        .padding(.bottom, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        // Sized to the content, the iOS way; a little over the measure so rounding never clips a button.
        .presentationDetents([.height(contentHeight + 8)])
        .presentationDragIndicator(.visible)
        .storyAlwaysDark()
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

    private var canCreate: Bool { !model.encodeFailed }

    private var buttons: some View {
        VStack(spacing: 10) {
            Button { model.create(send: false) } label: {
                Text("Create")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Color.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            if model.fromChat {
                Button { model.create(send: true) } label: {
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
