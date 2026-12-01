import SwiftUI
import UIKit

// ⛔ EMOJI SUGGESTIONS OVER THE COMPOSER (owner 2026-11-30, from a reference-app screenshot). When the
// last thing before the caret is an emoji, a dark rounded strip with a small tail pops up just above
// the bar: a row of the custom emoji and stickers that stand for that emoji, moving if they move.
// A custom emoji tapped takes the typed emoji's place in the words (as the Emoji tab puts one in); a
// sticker tapped is sent and the typed emoji goes. Typing anything else, deleting the emoji or
// sending takes the strip away (the chat works it out on every text and caret change).
//
// MATCHING: a sticker carries its emoji (`Sticker.emoji`, the pack manifest / the admin catalog).
// Our custom emoji carry none in their files, so the admin panel names them: `config/features`
// `customEmojiAlt` = { "ce_12": "😉", "cu_xxxxxxxxxx": "😂🤣" }, or an `emoji` on an uploaded entry
// of `customEmoji`. A custom emoji with no emoji named there is never suggested.
// WHO: custom emoji only where the Emoji tab is (`CustomEmojiAccess`) and the bar may format;
// stickers wherever stickers may be sent. Recently used first, then favourites, then the added packs.
enum EmojiSuggest {
    static let altStoreKey = "remoteFeatures.customEmojiAlt.v1"
    static let limit = 20

    struct Item: Identifiable, Equatable {
        enum Kind: Equatable {
            case custom(String)
            case sticker(Sticker)
        }
        let kind: Kind
        var id: String {
            switch kind {
            case .custom(let k): return "c:" + k
            case .sticker(let s): return "s:" + s.id
            }
        }
    }

    /// The admin panel's names, as plain strings only: a key we can draw -> at most 64 characters.
    static func parseAlt(map: Any?, uploaded: Any?) -> [String: String] {
        var out: [String: String] = [:]
        if let d = map as? [String: Any] {
            for (k, v) in d {
                guard CustomReaction.isCustom(k), let e = v as? String, !e.isEmpty, e.count <= 64 else { continue }
                out[k] = e
            }
        }
        if let list = uploaded as? [Any] {
            for x in list {
                guard let d = x as? [String: Any], let id = d["id"] as? String,
                      let e = d["emoji"] as? String, !e.isEmpty, e.count <= 64 else { continue }
                let k = "cu_" + id
                if UploadedEmoji.isKey(k), out[k] == nil { out[k] = e }
            }
        }
        return out
    }

    /// The emoji that ends `head` (the words before the caret), or nil when the last character is
    /// not one. Plain digits, # and * count as emoji to Unicode; they are not suggested for.
    static func trailingEmoji(_ head: String) -> String? {
        guard let c = head.last else { return nil }
        let scalars = c.unicodeScalars
        guard let first = scalars.first, first.properties.isEmoji, first.value > 0x7F else { return nil }
        guard first.properties.isEmojiPresentation || scalars.count > 1
                || scalars.contains(where: { $0.value == 0xFE0F }) else {
            // Text-style symbols with no picture form chosen (©, ™, ↔) are words, not emoji.
            return nil
        }
        return String(c)
    }

    /// One emoji as compared: no variation selectors, no skin tones.
    static func normalized(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !($0.value == 0xFE0F || $0.value == 0xFE0E || (0x1F3FB...0x1F3FF).contains($0.value))
        }))
    }

    /// Whether `list` (one or more emoji, as a sticker or the panel names them) holds `emoji`.
    static func names(_ list: String, _ emoji: String) -> Bool {
        let want = normalized(emoji)
        guard !want.isEmpty else { return false }
        return list.contains { normalized(String($0)) == want }
    }

    /// The moving version of a plain emoji, for the story reaction sticker's tap (2026-11-30): the
    /// custom emoji the admin panel names as exactly that emoji, else one whose names include it.
    /// Built-in ones come first (`all` lists them first) and an uploaded one counts only once its
    /// file is on this phone, so the animation never starts blank. Nil when the panel names none.
    /// `exactOnly`: only one named as exactly this emoji (the sticker's bubble, 2026-12-01).
    @MainActor static func animatedKey(for emoji: String, exactOnly: Bool = false) -> String? {
        let alt = LiveFeatures.shared.customEmojiAlt
        guard !alt.isEmpty, !normalized(emoji).isEmpty else { return nil }
        let ready = CustomReaction.all.filter { alt[$0] != nil && CustomReaction.url($0) != nil }
        if let exact = ready.first(where: { normalized(alt[$0] ?? "") == normalized(emoji) }) { return exact }
        if exactOnly { return nil }
        return ready.first { alt[$0].map { names($0, emoji) } ?? false }
    }

    @MainActor static func items(for emoji: String, custom: Bool, stickers: Bool) -> [Item] {
        var out: [Item] = []
        var seen = Set<String>()
        func add(_ i: Item) {
            guard out.count < limit, !seen.contains(i.id) else { return }
            seen.insert(i.id)
            out.append(i)
        }
        if custom {
            let alt = LiveFeatures.shared.customEmojiAlt
            if !alt.isEmpty {
                let all = CustomReaction.all
                let allSet = Set(all)
                let match = { (k: String) -> Bool in alt[k].map { names($0, emoji) } ?? false }
                for k in CustomEmojiRecents.all where allSet.contains(k) && match(k) { add(Item(kind: .custom(k))) }
                for k in all where match(k) { add(Item(kind: .custom(k))) }
            }
        }
        if stickers {
            let store = StickerStore.shared
            let match = { (s: Sticker) -> Bool in names(s.emoji, emoji) }
            for s in store.recentsShown where match(s) { add(Item(kind: .sticker(s))) }
            for s in store.favoritesShown where match(s) { add(Item(kind: .sticker(s))) }
            for p in store.packs where store.isAdded(p.id) {
                for s in p.stickers where match(s) { add(Item(kind: .sticker(s))) }
            }
        }
        return out
    }
}

// MARK: - The strip

/// The dark card with its tail, sized to its row (up to the room given), the row inside it.
struct EmojiSuggestStrip: View {
    let items: [EmojiSuggest.Item]
    let onPick: (EmojiSuggest.Item) -> Void

    static let tailH: CGFloat = 7
    static let tailX: CGFloat = 26
    private static let corner: CGFloat = 18

    var body: some View {
        let rowH = EmojiSuggestRowView.M.tile + 2 * EmojiSuggestRowView.M.pad
        EmojiSuggestRow(items: items, onPick: onPick)
            .frame(maxWidth: EmojiSuggestRowView.contentWidth(items.count))
            .frame(height: rowH)
            .clipShape(RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
            .padding(.bottom, Self.tailH)
            .background(
                TailedCard(corner: Self.corner, tailH: Self.tailH, tailX: Self.tailX)
                    .fill(Color(white: 0.11).opacity(0.96))
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 3)
            )
            .environment(\.colorScheme, .dark)
    }
}

/// A rounded rectangle with a small tail on its bottom edge at `tailX`, pointing down.
private struct TailedCard: Shape {
    let corner: CGFloat
    let tailH: CGFloat
    let tailX: CGFloat

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, rect.height - tailH))
        var p = Path(roundedRect: body, cornerRadius: min(corner, body.height / 2), style: .continuous)
        let x = min(max(rect.minX + tailX, body.minX + corner), body.maxX - corner)
        var t = Path()
        t.move(to: CGPoint(x: x - 8, y: body.maxY - 0.5))
        t.addQuadCurve(to: CGPoint(x: x, y: body.maxY + tailH), control: CGPoint(x: x - 2, y: body.maxY + 1))
        t.addQuadCurve(to: CGPoint(x: x + 8, y: body.maxY - 0.5), control: CGPoint(x: x + 2, y: body.maxY + 1))
        t.closeSubpath()
        p.addPath(t)
        return p
    }
}

private struct EmojiSuggestRow: UIViewRepresentable {
    let items: [EmojiSuggest.Item]
    let onPick: (EmojiSuggest.Item) -> Void

    func makeUIView(context: Context) -> EmojiSuggestRowView { EmojiSuggestRowView() }

    func updateUIView(_ v: EmojiSuggestRowView, context: Context) {
        v.onPick = onPick
        v.set(items)
    }
}

/// The horizontal row: custom emoji play through `CustomReactionView`, stickers through
/// `StickerPlayerView`, both moving while the strip is up (only a handful at once).
final class EmojiSuggestRowView: UIView {
    enum M {
        static let tile: CGFloat = 46
        static let gap: CGFloat = 4
        static let pad: CGFloat = 7
    }

    static func contentWidth(_ n: Int) -> CGFloat {
        CGFloat(n) * M.tile + CGFloat(max(0, n - 1)) * M.gap + 2 * M.pad
    }

    var onPick: (EmojiSuggest.Item) -> Void = { _ in }
    private let scroll = UIScrollView()
    private var items: [EmojiSuggest.Item] = []
    private var tiles: [Tile] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        addSubview(scroll)
        // A sticker from the admin catalog may still be downloading: its tile fills in when it lands.
        NotificationCenter.default.addObserver(self, selector: #selector(artArrived),
                                               name: StickerStore.artArrived, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ new: [EmojiSuggest.Item]) {
        guard new != items else { return }
        items = new
        rebuild()
    }

    @objc private func artArrived() {
        for t in tiles { t.reloadIfMissing() }
    }

    private func rebuild() {
        tiles.forEach { $0.removeFromSuperview() }
        tiles = items.map { item in
            let t = Tile(item: item)
            t.addAction(UIAction { [weak self] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.onPick(item)
            }, for: .touchUpInside)
            scroll.addSubview(t)
            return t
        }
        scroll.setContentOffset(.zero, animated: false)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        for (i, t) in tiles.enumerated() {
            t.frame = CGRect(x: M.pad + CGFloat(i) * (M.tile + M.gap), y: (bounds.height - M.tile) / 2,
                             width: M.tile, height: M.tile)
        }
        scroll.contentSize = CGSize(width: Self.contentWidth(tiles.count), height: bounds.height)
    }

    private final class Tile: UIControl {
        let item: EmojiSuggest.Item
        private var emoji: CustomReactionView?
        private var sticker: StickerPlayerView?

        init(item: EmojiSuggest.Item) {
            self.item = item
            super.init(frame: .zero)
            switch item.kind {
            case .custom(let key):
                let v = CustomReactionView()
                v.isUserInteractionEnabled = false
                v.show(key, motion: .loop(step: 1))
                addSubview(v)
                emoji = v
                accessibilityLabel = "Custom emoji"
            case .sticker(let s):
                let v = StickerPlayerView()
                v.isUserInteractionEnabled = false
                addSubview(v)
                sticker = v
                load()
                accessibilityLabel = "Sticker \(s.emoji)"
            }
            isAccessibilityElement = true
            accessibilityTraits = .button
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private func load() {
            guard case .sticker(let s) = item.kind, let v = sticker else { return }
            let px = Int((M.tile * min(UIScreen.main.scale, 2)).rounded(.up))
            v.setSticker(url: StickerStore.shared.fileURL(for: s), pixelSize: px)
            v.play()
        }

        func reloadIfMissing() {
            guard let v = sticker, v.url == nil else { return }
            load()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            emoji?.frame = bounds.insetBy(dx: 5, dy: 5)
            sticker?.frame = bounds.insetBy(dx: 1, dy: 1)
        }

        override var isHighlighted: Bool {
            didSet { alpha = isHighlighted ? 0.5 : 1 }
        }
    }
}
