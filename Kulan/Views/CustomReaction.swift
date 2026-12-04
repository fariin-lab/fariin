import SwiftUI
import UIKit
import FirebaseFunctions
import CryptoKit

// ⛔ ANIMATED CUSTOM REACTIONS (owner 2026-11-02). 181 .tgs files ship in the app, played by
// `TGSEngine` (rlottie off the main thread), never converted. A reaction is a string key on the post,
// "ce_1" to "ce_181", in the same `reactionCounts` as any emoji. Only @v may CHOOSE them for a
// channel (the Custom tab; the server's `setChannelReactions` enforces it); everyone can react with
// the ones a channel offers. A pill keeps moving while it is on screen (owner 2026-11-02).
enum CustomReaction {
    /// @v, the only account that sees the Custom tab. SHA-256 of the uid (lowercase hex), as in
    /// ConnectionDiag, so the binary carries no real user id (audit M2 check).
    private static let chooserUidHash = "413d3aee1a271d76b0059e70c5d34f96aff7221a5202884a335c7e6f8d01133b"
    private static let count = 181
    static let builtIn: [String] = (1...count).map { "ce_\($0)" }
    /// The built-in ones, then the ones uploaded in the admin panel (owner 2026-11-06), newest last.
    /// Read from a view, so the Custom tab redraws when the panel adds or removes one.
    /// Built-in ones the admin panel hid are left out (a channel that already uses one keeps it).
    @MainActor static var all: [String] {
        let hidden = LiveFeatures.shared.customEmojiHidden
        return builtIn.filter { !hidden.contains($0) } + LiveFeatures.shared.customEmoji.map { "cu_" + $0.id }
    }

    @MainActor static var canChoose: Bool {
        guard let uid = AuthService.shared.uid, !uid.isEmpty else { return false }
        // Panel row "Custom emoji" (owner 2026-12-04) decides once it has a rule.
        if let rule = FeatureRollout.ruleForMe(.customEmoji) { return rule }
        return SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined() == chooserUidHash
    }

    static func isCustom(_ emoji: String?) -> Bool {
        guard let emoji else { return false }
        if UploadedEmoji.isKey(emoji) { return true }
        guard emoji.hasPrefix("ce_"), let n = Int(emoji.dropFirst(3)) else { return false }
        return n >= 1 && n <= count
    }

    /// The file to play. An uploaded one is nil until it has downloaded (asked for here); the view
    /// that wanted it reloads when it lands (`UploadedEmoji.landed`).
    static func url(_ key: String) -> URL? {
        if UploadedEmoji.isKey(key) {
            let id = String(key.dropFirst(3))
            // Removed in the panel: gone here too, even if this phone kept a copy (check-3 2026-11-06).
            guard UploadedEmoji.isListed(id) else { UploadedEmoji.forget(id); return nil }
            if let file = UploadedEmoji.fileURL(id) { return file }
            UploadedEmoji.fetch(id)
            return nil
        }
        return Bundle.main.url(forResource: key, withExtension: "tgs", subdirectory: "CustomReactions")
    }

    /// A list as words: custom keys are not text, so they stay out of any sentence.
    static func words(_ list: [String], separator: String = " ") -> String {
        list.filter { !isCustom($0) }.joined(separator: separator)
    }

    /// What a screen reader says.
    static func spoken(_ emoji: String) -> String { isCustom(emoji) ? "Custom emoji" : emoji }

    /// Marks a pill's text as holding a custom reaction, and which one.
    static let attribute = NSAttributedString.Key("fariinCustomReaction")

    private static let blank = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }

    /// The room a custom emoji takes in a pill's text. The pill's own view draws it there.
    static func pillText(_ key: String, font: UIFont) -> NSAttributedString {
        let side = pillSide(font.pointSize)
        let a = NSTextAttachment(image: blank)
        a.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side, height: side)
        let s = NSMutableAttributedString(attachment: a)
        s.addAttributes([.font: font, attribute: key], range: NSRange(location: 0, length: s.length))
        return s
    }

    static func pillSide(_ fontSize: CGFloat) -> CGFloat { (fontSize * 1.3).rounded() }
}

/// ⛔ CUSTOM EMOJI UPLOADED IN THE ADMIN PANEL (owner 2026-11-06). `config/features.customEmoji` =
/// `[{ id, url, name, at }]` (functions-admin customEmojiAdd). Key "cu_" + id, a 10-character id.
/// Files download once into Caches/CustomEmoji/<id>.tgs, checked to be gzip and at most 64 KB (the
/// server's own cap). Thread-safe: `url(_:)` is asked from drawing code on any thread.
enum UploadedEmoji {
    struct Item: Equatable { let id: String; let url: String }

    static let storeKey = "remoteFeatures.customEmoji.v1"
    /// Posted on the main thread with the id as `object` when a file has landed.
    static let landed = Notification.Name("UploadedEmoji.landed")

    private static let lock = NSLock()
    private static var remote: [String: String] = Dictionary(
        uniqueKeysWithValues: parse(UserDefaults.standard.array(forKey: storeKey)).map { ($0.id, $0.url) })
    private static var inFlight = Set<String>()

    static func isKey(_ s: String) -> Bool {
        guard s.count == 13, s.hasPrefix("cu_") else { return false }
        return s.dropFirst(3).allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// The panel's list, keeping only well-formed https entries, in its order.
    static func parse(_ raw: Any?) -> [Item] {
        guard let list = raw as? [Any] else { return [] }
        var seen = Set<String>(), out: [Item] = []
        for x in list {
            guard let d = x as? [String: Any], let id = d["id"] as? String, let url = d["url"] as? String,
                  isKey("cu_" + id), url.hasPrefix("https://"), !seen.contains(id) else { continue }
            seen.insert(id); out.append(Item(id: id, url: url))
        }
        return out
    }

    /// Stored form for UserDefaults (plist-safe).
    static func stored(_ items: [Item]) -> [[String: String]] { items.map { ["id": $0.id, "url": $0.url] } }

    static func set(_ items: [Item]) {
        lock.withLock { remote = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.url) }) }
    }

    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CustomEmoji", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func isListed(_ id: String) -> Bool { lock.withLock { remote[id] != nil } }

    /// Add .tgs files from this phone (owner 2026-11-06), the chooser account only: the server
    /// (`addCustomEmoji`) checks each file again, saves it and adds it to the list, which comes back
    /// through the live feature listener. Sent 20 at a time. Returns how many were added; throws the
    /// server's reason (which names the file) when it refuses one.
    static func upload(_ files: [(name: String, data: Data)], progress: @escaping @MainActor (Int) -> Void) async throws -> Int {
        var added = 0
        for start in stride(from: 0, to: files.count, by: 20) {
            let part = files[start..<min(files.count, start + 20)]
            let payload = part.map { ["name": $0.name, "data": $0.data.base64EncodedString()] }
            _ = try await Functions.functions(region: "me-central1").httpsCallable("addCustomEmoji").call(["files": payload])
            added += part.count
            let n = added
            await MainActor.run { progress(n) }
        }
        return added
    }

    /// Deletes this phone's copy of an emoji that left the list.
    static func forget(_ id: String) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id).tgs"))
    }

    /// Off the panel's list: a reaction bar or chip leaves it out rather than drawing an empty slot.
    static func isRemoved(_ key: String) -> Bool { isKey(key) && !isListed(String(key.dropFirst(3))) }

    static func fileURL(_ id: String) -> URL? {
        let f = dir.appendingPathComponent("\(id).tgs")
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }

    /// Download once. An id no longer on the list is not fetched (it was removed in the panel).
    static func fetch(_ id: String) {
        let link: URL? = lock.withLock {
            guard !inFlight.contains(id), let s = remote[id], let u = URL(string: s) else { return nil }
            inFlight.insert(id)
            return u
        }
        guard let link else { return }
        Task.detached(priority: .utility) {
            defer { UploadedEmoji.lock.withLock { _ = UploadedEmoji.inFlight.remove(id) } }
            guard let (data, resp) = try? await URLSession.shared.data(from: link),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  data.count > 20, data.count <= 64 * 1024, data[0] == 0x1f, data[1] == 0x8b else { return }
            let f = UploadedEmoji.dir.appendingPathComponent("\(id).tgs")
            guard (try? data.write(to: f, options: .atomic)) != nil else { return }
            await MainActor.run { NotificationCenter.default.post(name: UploadedEmoji.landed, object: id) }
        }
    }
}

/// One custom emoji on screen. It plays only while it is in a window AND on screen (a list row says
/// so from willDisplay / didEndDisplaying), and its frames are drawn off the main thread, so a
/// screen full of them never holds up scrolling.
final class CustomReactionView: UIView {
    enum Motion: Equatable {
        case still
        /// `step` 2 is half rate, for a grid of many.
        case loop(step: Int)
        /// `loops` passes each time it comes on screen (or changes emoji), then it rests. Pills under
        /// messages: a chat full of them leaves the engine idle once they have played.
        case limited(loops: Int)
    }

    /// False while the list row holding it is off screen. Views outside lists leave it true.
    var onScreen = true {
        didSet {
            guard onScreen != oldValue else { return }
            if onScreen { armed = true }
            load()
        }
    }
    /// A `.limited` emoji plays its passes when this is set and it is visible.
    private var armed = true
    private var laidOutSize: CGSize = .zero
    private var visible: Bool { window != nil && onScreen }

    private let player = TGSPlayer()
    private var key = ""
    private var motion = Motion.still

    private var landedObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(player)
        // An uploaded emoji (cu_) can arrive after this view asked for it: draw it then.
        landedObserver = NotificationCenter.default.addObserver(
            forName: UploadedEmoji.landed, object: nil, queue: .main) { [weak self] note in
            guard let self, let id = note.object as? String, self.key == "cu_" + id else { return }
            self.load()
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let landedObserver { NotificationCenter.default.removeObserver(landedObserver) } }

    func show(_ key: String, motion: Motion) {
        if key != self.key { player.clear(); armed = true }
        self.key = key
        self.motion = motion
        load()
    }

    func clear() {
        key = ""
        player.clear()
    }

    /// Once through from the start, then it rests on the last frame.
    func playOnce() {
        guard !key.isEmpty else { return }
        if case .loop = motion { return }   // already moving; a single pass would stop it at the end
        guard visible else { return }
        player.playOnce()
    }

    private func load() {
        guard !key.isEmpty, bounds.width > 0, let url = CustomReaction.url(key) else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        var step = 1
        if case .loop(let s) = motion { step = s }
        player.set(key: "cr:\(key)", source: .file(url), pixelBox: Int(bounds.width * scale), step: step)
        switch motion {
        case .loop:
            if visible { player.play() } else { player.pause(); stillIfBlank(url) }
        case .limited(let loops):
            if visible {
                if armed { armed = false; player.playLoops(loops) }
            } else {
                player.pause()
                stillIfBlank(url)
            }
        case .still:
            stillIfBlank(url)
        }
    }

    /// Nothing drawn yet and nothing coming: the still, made off main.
    private func stillIfBlank(_ url: URL) {
        guard !player.hasFrame, player.contents == nil else { return }
        let wanted = key
        // The fullest frame, not a half-drawn first one (owner 2026-11-28, `TGSDoc.fullestStill`).
        TGSSticker.stillAsync(url: url, side: bounds.width, fullest: true) { [weak self] img in
            guard let self, self.key == wanted, !self.player.hasFrame, self.player.contents == nil else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.player.contents = img?.cgImage
            CATransaction.commit()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            if motion != .still { player.pause() }
        } else {
            armed = true
            load()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Only a new size needs a new load: this ran `set` + `play` on every layout pass (L7).
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player.frame = bounds
        CATransaction.commit()
        load()
    }
}

struct CustomReactionIcon: UIViewRepresentable {
    let key: String
    var motion: CustomReactionView.Motion = .loop(step: 1)

    func makeUIView(context: Context) -> CustomReactionView { CustomReactionView() }
    func updateUIView(_ v: CustomReactionView, context: Context) { v.show(key, motion: motion) }
}

/// A custom emoji to put inside a SwiftUI button.
/// ⛔ THE TOUCH NEVER REACHES THE UIKIT VIEW (owner 2026-11-02: "when I click this emoji nothing
/// happens"). A hosted UIView takes the touch from the Button around it, so the Button never fired.
/// The view is shut out of hit testing and a clear layer over it is what the Button feels.
struct CustomReactionTile: View {
    let key: String
    var side: CGFloat
    var motion: CustomReactionView.Motion = .loop(step: 1)
    var body: some View {
        ZStack {
            CustomReactionIcon(key: key, motion: motion).allowsHitTesting(false)
            Color.clear.contentShape(Rectangle())
        }
        .frame(width: side, height: side)
    }
}

/// Any reaction in a SwiftUI screen: the emoji as text, or the custom one playing.
struct ReactionGlyph: View {
    let emoji: String
    var size: CGFloat = 30
    var body: some View {
        if CustomReaction.isCustom(emoji) {
            CustomReactionTile(key: emoji, side: size * 1.2)
        } else {
            Text(emoji).font(.system(size: size))
        }
    }
}

// MARK: - The story reaction sticker's looping emoji

/// ⛔ THE REACTION STICKER'S MOVING EMOJI, DRIVEN BY SWIFTUI'S OWN CLOCK (2026-12-02, owner: "still
/// no animation", build 1294). The bubble used `CustomReactionTile`, a UIKit view that plays only
/// while it believes it is in a window and on screen, through the shared display link. Inside the
/// story editor and viewer (overlays, transforms, a pager and a flight) it showed its still and never
/// moved. This one has no UIKit at all: the loop is drawn once, off the main thread, into a short
/// strip of frames, and a `TimelineView(.animation)` picks the frame for the time. It moves wherever
/// SwiftUI draws, and it starts from the first frame each time it is made (a tap gives it a new id).
///
/// Behaviour as the reference app: the emoji's own animation, looping without a pause, inside its
/// box in the bubble. Until the frames are ready the panel's still stands in, so it never blinks.
struct LoopingCustomEmoji: View {
    let key: String
    let side: CGFloat

    @Environment(\.displayScale) private var displayScale
    @StateObject private var strip = LoopingEmojiStrip()
    @State private var start = Date()

    var body: some View {
        ZStack {
            if strip.frames.isEmpty {
                CustomReactionTile(key: key, side: side, motion: .still)
            } else {
                TimelineView(.animation) { ctx in
                    let n = strip.frames.count
                    let t = max(0, ctx.date.timeIntervalSince(start))
                    let i = Int(t * strip.fps) % max(1, n)
                    Image(decorative: strip.frames[min(max(0, i), n - 1)], scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                }
            }
        }
        .frame(width: side, height: side)
        .allowsHitTesting(false)
        .onAppear {
            start = Date()
            strip.load(key: key, px: Int((side * displayScale).rounded()))
        }
    }
}

/// The frames of one custom emoji's loop at one pixel size, drawn on a background queue. Kept in a
/// small cache (main thread only), so the editor and the viewer draw a given emoji once between them.
final class LoopingEmojiStrip: ObservableObject {
    @Published private(set) var frames: [CGImage] = []
    private(set) var fps: Double = 30
    private var wanted = ""

    private final class Entry {
        let frames: [CGImage]; let fps: Double
        init(_ frames: [CGImage], _ fps: Double) { self.frames = frames; self.fps = fps }
    }
    private static let cache: NSCache<NSString, Entry> = {
        let c = NSCache<NSString, Entry>()
        c.totalCostLimit = 24 << 20
        return c
    }()
    private static let queue = DispatchQueue(label: "LoopingEmojiStrip", qos: .userInitiated)
    /// One loop's frames stay under this many bytes: a long file plays at a lower frame rate.
    static let budget = 6 << 20

    func load(key: String, px requested: Int) {
        // Never past 240 px: the bubble's box is under 100 pt, and the strip holds the whole loop.
        let px = min(240, max(16, requested))
        let id = "\(key)#\(px)"
        guard id != wanted else { return }
        wanted = id
        if takeCached(id) { return }
        // Asked for on the main thread: an uploaded emoji's file may not be here yet.
        guard let url = CustomReaction.url(key) else { return }
        render(url: url, id: id, px: px, budget: Self.budget)
    }

    /// The same strip for any Lottie file on disk (plain or gzipped JSON), e.g. a normal animated
    /// emoji (`LoopingNotoEmoji`, 2026-12-02). `id` names the file; keep it apart from custom keys
    /// (a prefix such as "noto:"). Same cache, 240 px cap and background render; `budget` (bytes per
    /// loop) defaults to the custom emoji's, a caller with long 60 fps files may give more.
    func load(url: URL, id: String, px requested: Int, budget: Int = LoopingEmojiStrip.budget) {
        let px = min(240, max(16, requested))
        let full = "\(id)#\(px)"
        guard full != wanted else { return }
        wanted = full
        if takeCached(full) { return }
        render(url: url, id: full, px: px, budget: budget)
    }

    /// A strip already drawn at this size: shown at once, nothing rendered.
    private func takeCached(_ id: String) -> Bool {
        guard let hit = Self.cache.object(forKey: id as NSString) else { return false }
        fps = hit.fps
        frames = hit.frames
        return true
    }

    private func render(url: URL, id: String, px: Int, budget: Int) {
        Self.queue.async { [weak self] in
            guard let raw = try? Data(contentsOf: url), let doc = TGSDoc(raw) else { return }
            let (w, h) = doc.box(px)
            let perFrame = max(1, w * h * 4)
            var step = 1
            while (doc.frameCount + step - 1) / step * perFrame > budget { step += 1 }
            var out: [CGImage] = []
            var f = 0
            while f < doc.frameCount {
                if let image = doc.render(f, px: px) { out.append(image) }
                f += step
            }
            let rate = doc.frameRate / Double(step)
            let cost = out.count * perFrame
            DispatchQueue.main.async {
                guard !out.isEmpty else { return }
                Self.cache.setObject(Entry(out, rate), forKey: id as NSString, cost: cost)
                guard let self, self.wanted == id else { return }
                self.fps = rate
                self.frames = out
            }
        }
    }
}
