import SwiftUI
import UIKit

// Shimmering skeleton placeholders. Shown ONLY while there's no data yet (first cold
// load); once content is cached it renders instantly, so this never flashes on warm
// loads — an always-stable, never-blank feel. Design-neutral: each skeleton
// mirrors the real row's shape so nothing jumps when the real content arrives.

// Shimmering gray that fills its frame — the building block for every skeleton, and
// usable on its own (e.g. as an image placeholder instead of a spinner).
struct SkeletonFill: View {
    /// A light see-through tint instead of the opaque grey (channel posts over a wallpaper, owner
    /// 2026-11-29: the solid grey cards read as heavy slabs covering the screen).
    var soft = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Opaque system greys — a REAL skeleton block that's clearly visible on any background
        // (including over a chat wallpaper), not a near-transparent tint that vanished.
        let base = soft
            ? (scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07))
            : (scheme == .dark ? Color(.systemGray5) : Color(.systemGray4))
        let highlight = soft
            ? (scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.30))
            : (scheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.55))
        // A timeline drives the sweep, never repeatForever (iOS 26 deadlock, build 959; audit H3).
        base.overlay(
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || scenePhase != .active)) { ctx in
                let phase = -1 + 2 * ctx.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1.25) / 1.25
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, highlight, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.55)
                        .offset(x: phase * geo.size.width * 1.7)
                }
            }
        )
    }
}

struct SkeletonBlock: View {
    var width: CGFloat? = nil
    var height: CGFloat = 12
    var radius: CGFloat = 6
    var soft = false
    var body: some View {
        SkeletonFill(soft: soft)
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

struct SkeletonCircle: View {
    var size: CGFloat
    var body: some View {
        SkeletonFill().frame(width: size, height: size).clipShape(Circle())
    }
}

// MARK: - Chat list (mirrors ChatRow: 56 avatar + name line + preview line)

struct ChatRowSkeleton: View {
    var previewWidth: CGFloat = 210
    var body: some View {
        HStack(spacing: 12) {
            SkeletonCircle(size: 56)
            VStack(alignment: .leading, spacing: 9) {
                SkeletonBlock(width: 140, height: 13)
                SkeletonBlock(width: previewWidth, height: 11)
            }
            Spacer(minLength: 8)
        }
        .frame(minHeight: 76)
        .padding(.vertical, 2)
        .padding(.horizontal, 16)
    }
}

struct ChatListSkeleton: View {
    // Slightly varied preview widths read as a natural list, not identical bars.
    private let widths: [CGFloat] = [220, 150, 240, 120, 200, 170, 230, 140, 190]
    var body: some View {
        // A ScrollView (not a bare VStack) so a `.searchable` search bar reserves its space
        // ABOVE the rows — a plain stack let the search bar float over the first rows.
        ScrollView {
            VStack(spacing: 0) {
                ForEach(widths.indices, id: \.self) { i in ChatRowSkeleton(previewWidth: widths[i]) }
            }
        }
        .scrollDisabled(true)
        .overlay(alignment: .top) { SlowLoadNote().padding(.top, 12) }
    }
}

// MARK: - Search (the reference app's search placeholder, 2026-12-01)

/// One placeholder row of the search page: a 60 pt circle at 16, the text from 86, then 8 pt
/// tall pills: the title 60 wide, a first line of 120 and 60 with 10 between, a second line of
/// 60, and a 30 wide date at the right on the title's line. Drawn in one colour; `SearchShimmer`
/// lays the light over it. A hairline from 86 under it, as under the rows it stands in for.
struct SearchShimmerRow: View {
    var separator: Bool = true
    @Environment(\.displayScale) private var scale

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle().frame(width: 60, height: 60)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 0) {
                    Capsule().frame(width: 60, height: 8)
                    Spacer(minLength: 8)
                    Capsule().frame(width: 30, height: 8)
                }
                HStack(spacing: 10) {
                    Capsule().frame(width: 120, height: 8)
                    Capsule().frame(width: 60, height: 8)
                }
                Capsule().frame(width: 60, height: 8)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(height: SearchShimmer.rowHeight)
        .foregroundStyle(SearchShimmer.baseColor)
        .overlay(alignment: .bottomLeading) {
            if separator {
                Rectangle().fill(Color(uiColor: .separator))
                    .frame(height: 1 / max(scale, 1))
                    .padding(.leading, 86)
            }
        }
    }
}

/// A placeholder row of the Messages section (the reference app's message placeholder): a 60 pt
/// circle at 16, then 10 pt tall bars from 86: the title 180 with a 36 wide date at the right,
/// a first line of 240 and a second of 200, 9 below it.
struct MessagePlaceholderRow: View {
    var separator: Bool = true
    @Environment(\.displayScale) private var scale

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle().frame(width: 60, height: 60)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    Capsule().frame(width: 180, height: 10)
                    Spacer(minLength: 8)
                    Capsule().frame(width: 36, height: 10)
                }
                Capsule().frame(width: 240, height: 10).padding(.top, 12)
                Capsule().frame(width: 200, height: 10).padding(.top, 9)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(height: SearchShimmer.rowHeight)
        .foregroundStyle(SearchShimmer.baseColor)
        .overlay(alignment: .bottomLeading) {
            if separator {
                Rectangle().fill(Color(uiColor: .separator))
                    .frame(height: 1 / max(scale, 1))
                    .padding(.leading, 86)
            }
        }
    }
}

/// ⛔ THE SEARCH PAGE'S PLACEHOLDER (2026-12-01, owner: "copy the search, the physics and the
/// math"). Rows of `SearchShimmerRow` down the whole height, and ONE light band for all of them
/// rather than one per shape: 250 pt tall, travelling from 250 above the top to 250 below the
/// bottom in 1.3 s with an ease-out curve, again and again; clear, then 40% of the list's block
/// colour at its middle (white by day, #1C1C1D at night), then clear. Only the shapes show it.
///
/// `slice`: draw ONE row, the `index`-th of `count`, with the band placed as if it ran down all
/// of them, so separate table cells (the Messages placeholder) share one sweep.
struct SearchShimmer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    enum Kind { case peer, message }
    var kind: Kind = .peer
    var slice: (index: Int, count: Int)? = nil

    static let rowHeight: CGFloat = 76
    static let bandHeight: CGFloat = 250
    static let period: Double = 1.3

    static var baseColor: Color { Color(.systemGray5) }
    /// The band's colour: the list's block colour, which is white by day and #1C1C1D at night.
    static var bandColor: Color {
        Color(uiColor: UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1D / 255.0, alpha: 1)
                : .white
        })
    }

    var body: some View {
        GeometryReader { geo in
            let count = slice == nil ? max(1, Int((geo.size.height / Self.rowHeight).rounded(.up))) : 1
            // The height the band travels over, and where this view sits in it.
            let span = slice.map { CGFloat($0.count) * Self.rowHeight } ?? geo.size.height
            let top = slice.map { CGFloat($0.index) * Self.rowHeight } ?? 0
            ZStack(alignment: .top) {
                // A slice sits in a table cell, which hides its own hairline for a placeholder:
                // drawn here under every slice but the last.
                rows(count, separators: slice.map { $0.index < $0.count - 1 } ?? true)
                // A timeline drives the sweep, never repeatForever (iOS 26 deadlock, build 959).
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || scenePhase != .active)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.period) / Self.period
                    let y = -Self.bandHeight + Self.easeOut(t) * (span + 2 * Self.bandHeight) - top
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: Self.bandColor.opacity(0.4), location: 0.5),
                                           .init(color: .clear, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.bandHeight)
                        .offset(y: y)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .mask(rows(count, separators: false))
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .clipped()
        }
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder private func row(separator: Bool) -> some View {
        switch kind {
        case .peer: SearchShimmerRow(separator: separator)
        case .message: MessagePlaceholderRow(separator: separator)
        }
    }

    private func rows(_ count: Int, separators: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { _ in row(separator: separators) }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// The standard ease-out curve (control points 0,0 and 0.58,1), solved for the time `t`.
    static func easeOut(_ t: Double) -> Double {
        guard t > 0 else { return 0 }
        guard t < 1 else { return 1 }
        var lo = 0.0, hi = 1.0, s = t
        for _ in 0..<20 {
            s = (lo + hi) / 2
            let x = 3 * (1 - s) * s * s * 0.58 + s * s * s
            if x < t { lo = s } else { hi = s }
        }
        return 3 * (1 - s) * s * s + s * s * s
    }
}

// MARK: - Calls list (mirrors CallHistoryRow: 46 avatar + name + subtitle + trailing)

struct CallRowSkeleton: View {
    var body: some View {
        HStack(spacing: 12) {
            SkeletonCircle(size: 46)
            VStack(alignment: .leading, spacing: 7) {
                SkeletonBlock(width: 130, height: 13)
                SkeletonBlock(width: 78, height: 10)
            }
            Spacer(minLength: 8)
            SkeletonBlock(width: 44, height: 11)
            // 22, not 30: the row's trailing control is the (i) glyph now, not the filled disc the
            // call-back button used to draw. This file's whole job is to be the same shape as the
            // row it stands in for, so it moves when the row does.
            SkeletonCircle(size: 22)
        }
        .frame(minHeight: 56)
        .padding(.vertical, 7)
        .padding(.horizontal, 16)
    }
}

struct CallListSkeleton: View {
    var body: some View {
        // ScrollView so `.searchable` places the search bar above the rows instead of
        // overlapping them (user report: skeleton overlapped the "Search calls" bar).
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<12, id: \.self) { _ in CallRowSkeleton() }
            }
        }
        .scrollDisabled(true)
    }
}

// MARK: - Conversation (alternating placeholder bubbles)

struct ThreadSkeleton: View {
    /// ⛔ A CHANNEL IS NOT A TWO-PERSON CHAT (owner 2026-11-20, VE3: "Broadcast" composer over grey
    /// bubbles alternating left and right). A channel's placeholders are its posts: one column of
    /// cards on the left. When the kind is not known yet, nothing is drawn but the slow-load note,
    /// rather than guessing "chat" and turning into a channel a moment later.
    enum Kind { case chat, channel, unknown }
    var kind: Kind = .chat
    /// A plain chat loads as photos, names and lines, not as bubbles (2026-12-25).
    var plain = false

    private let rows: [(mine: Bool, w: CGFloat)] = [
        (false, 180), (false, 120), (true, 150), (false, 210), (true, 90),
        (false, 160), (true, 200), (false, 130), (true, 110), (false, 175),
    ]
    /// Post cards, oldest first, newest at the foot: (height, share of the card width).
    /// ⛔ owner 2026-11-29 ("this skeleton loading is hard"): a full screen of solid grey slabs up
    /// to 240pt tall buried the wallpaper. Now three soft see-through cards at the foot, the way a
    /// channel's last posts sit, and the rest of the screen stays wallpaper.
    /// ⛔ owner 2026-12-02 (VE3: "only ~3 small grey bubbles at the bottom, the rest empty"): the
    /// cards now repeat up to the top of the chat, the way a loading list fills the screen. They stay
    /// the soft see-through cards of 11-29, so the wallpaper still shows through them.
    private let posts: [(h: CGFloat, w: CGFloat)] = [(150, 0.86), (70, 0.7), (120, 0.86), (58, 0.62), (84, 0.78)]
    @State private var shown = false

    /// Enough cards to fill `height` (each card plus its 8pt gap), never fewer than the pattern.
    private func postCount(_ height: CGFloat) -> Int {
        let avg = posts.reduce(0) { $0 + $1.h } / CGFloat(posts.count) + 8
        return max(posts.count, Int((height / avg).rounded(.up)) + 1)
    }

    /// Card `i` of `count`, laid so the pattern's last card is always the one at the foot.
    private func post(_ i: Int, of count: Int) -> (h: CGFloat, w: CGFloat) {
        let n = posts.count
        return posts[((i - (count - n)) % n + n) % n]
    }

    var body: some View {
        Group {
            switch kind {
            case .chat: if plain { plainRows(photo: true) } else { bubbles }
            case .channel: if plain { plainRows(photo: false) } else { channelPosts }
            case .unknown: Color.clear
            }
        }
        // A channel has no pinned bar there: the note sits right under the header (owner 2026-12-19,
        // it floated over the third post). A chat keeps the room its pinned bar takes.
        .overlay(alignment: .top) { SlowLoadNote().padding(.top, kind == .channel ? 20 : 110) }
    }

    private func plainRows(photo: Bool) -> some View {
        GeometryReader { g in
            let count = photo ? Int(g.size.height / 75) + 1 : postCount(g.size.height)
            let column = max(1, g.size.width - (photo ? 51 : 16) - 16)
            VStack(alignment: .leading, spacing: photo ? 18 : 8) {
                ForEach(0..<count, id: \.self) { i in
                    let template = post(i, of: count)
                    let width = photo ? rows[i % rows.count].w : min(column, 380) * template.w
                    let height: CGFloat = photo ? 57 : template.h
                    HStack(alignment: .top, spacing: 9) {
                        if photo {
                            SkeletonBlock(width: 34, height: 34, radius: 17).padding(.top, 1)
                        }
                        plainBars(column: column, width: width, height: height)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, photo ? 8 : 16)
            .padding(.bottom, 12)
            .frame(width: g.size.width, height: g.size.height, alignment: .bottomLeading)
            .clipped()
        }
    }

    private func plainBars(column: CGFloat, width: CGFloat, height: CGFloat) -> some View {
        let lines = max(2, Int((height - 28) / 22))
        let line = min(column, floor(width * 1.35))
        let name = min(column, max(56, floor(width * 0.35)))
        return VStack(alignment: .leading, spacing: 0) {
            SkeletonBlock(width: name, height: 10, radius: 5).padding(.top, 4)
            ForEach(0..<lines, id: \.self) { i in
                let scale: CGFloat = i == lines - 1 ? 0.55 : (i.isMultiple(of: 2) ? 1 : 0.9)
                SkeletonBlock(width: max(1, floor(line * scale)), height: 11, radius: 5.5)
                    .padding(.top, i == 0 ? 10 : 11)
            }
        }
        .frame(width: column, height: height, alignment: .topLeading)
    }

    private var channelPosts: some View {
        GeometryReader { g in
            let full = min(max(g.size.width - 28 - 44, 0), 380)
            let count = postCount(g.size.height)
            VStack(alignment: .leading, spacing: 8) {
                Spacer(minLength: 0)
                ForEach(0..<count, id: \.self) { i in
                    let p = post(i, of: count)
                    SkeletonBlock(width: full * p.w, height: p.h, radius: 18, soft: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .frame(width: g.size.width, height: g.size.height, alignment: .bottomLeading)
            .clipped()
            .opacity(shown ? 1 : 0)
            .onAppear { withAnimation(.easeOut(duration: 0.25)) { shown = true } }
        }
    }

    // owner 2026-10-27 ("the skeleton looks half, make it full screen"): ten fixed bubbles filled
    // the top half. The pattern now repeats until the screen is full, and sits on the bottom like a
    // real conversation (newest at the foot); clipped, so a partial bubble at the top is fine.
    private var bubbles: some View {
        GeometryReader { g in
            let count = max(rows.count, Int(g.size.height / 44) + 1)
            VStack(spacing: 10) {
                Spacer(minLength: 0)
                ForEach(0..<count, id: \.self) { i in
                    let r = rows[i % rows.count]
                    HStack(spacing: 0) {
                        if r.mine { Spacer(minLength: 64) }
                        SkeletonBlock(width: r.w, height: 34, radius: 18)
                        if !r.mine { Spacer(minLength: 64) }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .frame(width: g.size.width, height: g.size.height, alignment: .bottom)
            .clipped()
        }
    }
}

// MARK: - UIKit twin (sticker tiles and chat stickers)

/// ⛔ THE SAME SHIMMER FOR UIKIT VIEWS — owner 2026-10-18: "when sticker is loading it shows empty,
/// use a skeleton animation". `SkeletonFill`'s look (same greys, same 55% band, same 1.25s linear
/// sweep across 1.7 widths) drawn by Core Animation, because the sticker views are plain UIKit and
/// ⛔ never SwiftUI repeatForever near the text field (the iOS 26 deadlock, build 959).
final class SkeletonShimmerView: UIView {
    private let band = CAGradientLayer()
    private static let sweepKey = "skeleton.sweep"
    private var on = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        clipsToBounds = true
        layer.cornerCurve = .continuous
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(band)
        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: SkeletonShimmerView, _: UITraitCollection) in
            v.applyColors()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows the shimmer (and runs it) or takes it away.
    func setActive(_ active: Bool) {
        on = active
        isHidden = !active
        alpha = 1
        if active { startSweep() } else { band.removeAnimation(forKey: Self.sweepKey) }
    }

    /// The art has arrived: a short fade rather than a cut.
    func fadeOut() {
        guard on else { return }
        on = false
        UIView.animate(withDuration: 0.2, animations: { self.alpha = 0 }) { _ in
            guard !self.on else { return }   // shown again meanwhile (a reused cell)
            self.isHidden = true
            self.alpha = 1
            self.band.removeAnimation(forKey: Self.sweepKey)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        band.frame = CGRect(x: 0, y: 0, width: bounds.width * 0.55, height: bounds.height)
        CATransaction.commit()
        // The sweep's travel is in points of this width, so only a new width restarts it.
        if on, bounds.width != sweptWidth { startSweep(restart: true) }
    }
    private var sweptWidth: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if on, window != nil { startSweep() } else { band.removeAnimation(forKey: Self.sweepKey) }
    }

    private func startSweep(restart: Bool = false) {
        guard window != nil, bounds.width > 0 else { return }
        band.isHidden = UIAccessibility.isReduceMotionEnabled || ProcessInfo.processInfo.isLowPowerModeEnabled
        if band.isHidden { band.removeAnimation(forKey: Self.sweepKey); return }
        if !restart, band.animation(forKey: Self.sweepKey) != nil { return }
        sweptWidth = bounds.width
        let a = CABasicAnimation(keyPath: "transform.translation.x")
        a.fromValue = -1.7 * bounds.width
        a.toValue = 1.7 * bounds.width
        a.duration = 1.25
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .linear)
        a.isRemovedOnCompletion = false
        band.add(a, forKey: Self.sweepKey)
    }

    private func applyColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        backgroundColor = (dark ? UIColor.systemGray5 : UIColor.systemGray4).resolvedColor(with: traitCollection)
        let hi = UIColor.white.withAlphaComponent(dark ? 0.14 : 0.55).cgColor
        let clear = UIColor.white.withAlphaComponent(0).cgColor
        band.colors = [clear, hi, clear]
    }
}

// MARK: - Find Channels (mirrors DiscoverChannelsView.row: 48 squircle + name + followers + Follow)

/// Owner 2026-10-31: the list showed one spinner on an empty page while it loaded.
struct DiscoverRowSkeleton: View {
    var nameWidth: CGFloat = 130
    /// Shown only after 0.3 s (owner 2026-11-11, the replies sheet's way): a quick answer paints the
    /// rows with no grey flash. Explore has nothing kept on the phone when this shows at all.
    var delayed = false
    @State private var shown = false
    var body: some View {
        rowShape
            .opacity(!delayed || shown ? 1 : 0)
            .task {
                guard delayed, !shown else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                withAnimation(.easeOut(duration: 0.2)) { shown = true }
            }
    }
    private var rowShape: some View {
        HStack(spacing: 12) {
            SkeletonBlock(width: DiscoverChannelsView.photoSize, height: DiscoverChannelsView.photoSize, radius: 14)
            VStack(alignment: .leading, spacing: 8) {
                SkeletonBlock(width: nameWidth, height: 13)
                SkeletonBlock(width: 80, height: 10)
            }
            Spacer(minLength: 8)
            SkeletonBlock(width: 76, height: 32, radius: 16)
        }
        .padding(.vertical, 4)
        .accessibilityHidden(true)
    }
}

// MARK: - A group or channel's card before joining (mirrors groupBody: 100 photo, name, count)

/// Same height as the card it stands in for, so the Join button below does not move when it lands.
struct GroupCardSkeleton: View {
    var squircle = false
    var body: some View {
        VStack(spacing: 0) {
            Group {
                if squircle { SkeletonBlock(width: 100, height: 100, radius: 28) } else { SkeletonCircle(size: 100) }
            }
            .padding(.top, 2)
            SkeletonBlock(width: 170, height: 20, radius: 8).padding(.top, 18)
            SkeletonBlock(width: 100, height: 12).padding(.top, 10)
            SkeletonBlock(width: 240, height: 12).padding(.top, 20)
            SkeletonBlock(width: 190, height: 12).padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .bottom) { SlowLoadNote().offset(y: 56) }
        .accessibilityHidden(true)
    }
}


// MARK: - Slow connection

/// ⛔ A SLOW LOAD SAYS SO (owner 2026-10-31: "slow network: show real progress and a lighter path").
/// Nothing for the first 4 s, which is a normal load; after that one quiet line on the skeleton:
/// offline, it says the page fills in when the phone is back online; online, that the connection is
/// slow and what is saved on the phone still works.
struct SlowLoadNote: View {
    @State private var show = false
    @State private var offline = false
    var body: some View {
        Group {
            if show {
                Label(offline ? "You're offline. This fills in when you're back online."
                              : "Still loading. Your connection looks slow.",
                      systemImage: offline ? "wifi.slash" : "tortoise")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .liquidGlass(Capsule())
                    .transition(.opacity)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            offline = !NetworkState.shared.isOnline
            withAnimation(.easeOut(duration: 0.3)) { show = true }
        }
        .accessibilityHidden(!show)
    }
}
