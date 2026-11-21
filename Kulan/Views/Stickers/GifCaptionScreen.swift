import SwiftUI
import UIKit

// ⛔ A GIF WITH WORDS — owner 2026-11-21. Holding a GIF (the panel's grid or the full GIF page) lifts
// it large and playing over a menu: Send, Add Caption, Favorites, and Remove from Recent on the Recent
// shelf. Add Caption opens this screen: the GIF playing in the middle on a dark blur, a round glass ✕,
// and the photo editor's caption bar at the foot with the keyboard already up. Send sends ONE GIF
// message whose `text` is the caption (ChatService.sendGif), drawn under the GIF like a photo's.
// A tap on a GIF still sends it alone, the typed text staying in the composer.

/// The long-press preview: the GIF at a large size, playing, in its own shape.
final class GifMenuPreview: UIViewController {
    private let gif: GiphyService.Gif
    private let player = GifPlayerImageView()

    init(_ gif: GiphyService.Gif) {
        self.gif = gif
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = Self.size(for: gif)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// As wide as a comfortable card on the phone (at most 320), its height from the GIF's shape,
    /// never taller than 420; a GIF with no size is a square.
    static func size(for g: GiphyService.Gif) -> CGSize {
        let screenW = AppWindow.bounds.width > 0 ? AppWindow.bounds.width : 390
        let maxW = min(320, screenW - 64), maxH: CGFloat = 420
        let aspect = g.width > 0 && g.height > 0 ? CGFloat(g.width / g.height) : 1
        var w = maxW, h = w / aspect
        if h > maxH { h = maxH; w = h * aspect }
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    override func loadView() {
        player.contentMode = .scaleAspectFill
        player.clipsToBounds = true
        player.backgroundColor = .secondarySystemFill
        view = player
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let url = gif.url
        if let hit = GifStore.cached(url) { player.show(hit); return }
        Task { @MainActor [weak self] in
            let movie = await GifStore.load(url)
            self?.player.show(movie)
        }
    }
}

/// Opens the caption screen over whatever is on top (the chat, or the GIF page's sheet).
enum GifCaptionDoor {
    private final class Ref { weak var vc: UIViewController? }
    @MainActor private static weak var presented: UIViewController?

    /// `onSend` gets the trimmed caption ("" when none was typed) after the screen has gone.
    @MainActor static func present(_ gif: GiphyService.Gif, onSend: @escaping (String) -> Void) {
        guard presented == nil, let top = WebLink.topViewController() else { return }
        let ref = Ref()
        let screen = GifCaptionScreen(
            gif: gif,
            onClose: { ref.vc?.dismiss(animated: true) },
            onSend: { caption in
                guard let vc = ref.vc else { return }
                vc.dismiss(animated: true) { onSend(caption) }
            })
        let host = UIHostingController(rootView: screen)
        host.modalPresentationStyle = .overFullScreen
        host.modalTransitionStyle = .crossDissolve
        host.overrideUserInterfaceStyle = .dark
        host.view.backgroundColor = .clear
        ref.vc = host
        presented = host
        top.present(host, animated: true)
    }
}

struct GifCaptionScreen: View {
    let gif: GiphyService.Gif
    var onClose: () -> Void
    var onSend: (String) -> Void

    @State private var caption = ""
    @State private var sent = false
    @FocusState private var captionFocused: Bool

    var body: some View {
        ZStack {
            // The dark blur: what was behind shows through, dimmed, as a photo's viewer does.
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { captionFocused = false }
            VStack(spacing: 0) {
                HStack {
                    Button { onClose() } label: {
                        Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                    Spacer()
                }
                .padding(.horizontal, 20)
                .frame(height: 44)
                gifView
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                captionBar
                    .padding(.bottom, 8)
            }
        }
        .environment(\.colorScheme, .dark)
        // The keyboard comes up with the screen.
        .task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            captionFocused = true
        }
    }

    private var gifView: some View {
        let ratio = gif.width > 0 && gif.height > 0 ? CGFloat(gif.width / gif.height) : 1
        return Color.clear
            .aspectRatio(ratio, contentMode: .fit)
            .frame(maxWidth: 420)
            .overlay { AnimatedGifView(url: gif.url) }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onTapGesture { captionFocused = false }
    }

    /// The photo editor's caption bar (ChatImageEditor.bottomBar): a glass field that grows to seven
    /// lines, and the round send beside its last line.
    private var captionBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("", text: $caption, prompt: Text("Add a caption…").foregroundColor(Color(.systemGray3)),
                      axis: .vertical)
                .lineLimit(1...7)
                .foregroundStyle(.white)
                .focused($captionFocused)
                .onChange(of: caption) { _, v in
                    if v.count > Limits.captionMaxChars { caption = String(v.prefix(Limits.captionMaxChars)) }
                }
                .padding(.vertical, 9)
                .padding(.leading, 16).padding(.trailing, 12)
                .frame(minHeight: 40)
                .liquidGlass(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
            Button { send() } label: {
                Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color(hex: 0x3DA1FD), in: Circle())
            }
            .buttonStyle(StoryPressStyle())
            .accessibilityLabel("Send")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
    }

    private func send() {
        guard !sent else { return }   // one send per screen, as the photo editor
        sent = true
        captionFocused = false
        onSend(caption.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
