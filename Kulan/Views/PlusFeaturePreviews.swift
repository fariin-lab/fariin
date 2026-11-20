import SwiftUI
import UIKit

// FARIIN PLUS, THE PICTURES (owner 2026-11-20). The Plus page's header star and the live preview of
// each feature inside the feature sheet's box. Everything is drawn here in SwiftUI from the app's
// own pieces (the Plus star, the Plus icons, the Plus bubble colours): no photos, no people.
// Reduce Motion: every loop stops on a still frame that still shows the feature.

/// The four-point sparkle, for the header's particles.
struct PlusSparkleShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: r.midX, y: r.midY)
        let w = r.width / 2, h = r.height / 2
        let k: CGFloat = 0.22
        p.move(to: CGPoint(x: c.x, y: c.y - h))
        p.addQuadCurve(to: CGPoint(x: c.x + w, y: c.y), control: CGPoint(x: c.x + w * k, y: c.y - h * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + h), control: CGPoint(x: c.x + w * k, y: c.y + h * k))
        p.addQuadCurve(to: CGPoint(x: c.x - w, y: c.y), control: CGPoint(x: c.x - w * k, y: c.y + h * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - h), control: CGPoint(x: c.x - w * k, y: c.y - h * k))
        p.closeSubpath()
        return p
    }
}

// MARK: - The header

/// The Plus page's header picture: the big star turning slowly in 3D with a shine passing over it,
/// a soft glow behind, and small sparkles twinkling around it.
struct PlusHeaderArt: View {
    var starSize: CGFloat = 120
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .fill(PlusBadgeStyle.color.opacity(0.32))
                .frame(width: starSize * 1.25, height: starSize * 1.25)
                .blur(radius: 38)
            if !reduceMotion {
                PlusSparkles()
            }
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { ctx in
                star(t: reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: starSize + 70)
        .accessibilityHidden(true)
    }

    private func star(t: Double) -> some View {
        // A shine band crosses the star every 4 seconds, then rests.
        let cycle = (t / 4).truncatingRemainder(dividingBy: 1)
        let sweep = CGFloat(min(1, cycle / 0.45))
        return PlusBadgeImage(size: starSize)
            .overlay {
                LinearGradient(colors: [.white.opacity(0), .white.opacity(0.75), .white.opacity(0)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: starSize * 0.35)
                    .rotationEffect(.degrees(20))
                    .offset(x: (sweep * 2 - 1) * starSize * 0.9)
                    .opacity(cycle < 0.45 ? 1 : 0)
                    .mask(PlusBadgeImage(size: starSize))
            }
            .rotation3DEffect(.degrees(sin(t * 0.9) * 26), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            .rotation3DEffect(.degrees(sin(t * 0.63) * 7), axis: (x: 1, y: 0, z: 0), perspective: 0.45)
            .shadow(color: PlusBadgeStyle.color.opacity(0.45), radius: 18)
    }
}

/// Small sparkles in the Plus blue that fade in and out while drifting slowly upward.
private struct PlusSparkles: View {
    /// Fixed spots (as fractions of the area), sizes and phases, so the field looks the same each time.
    private static let seeds: [(x: CGFloat, y: CGFloat, size: CGFloat, phase: Double)] = [
        (0.12, 0.30, 9, 0.0), (0.22, 0.72, 6, 0.35), (0.30, 0.15, 7, 0.7), (0.80, 0.22, 10, 0.15),
        (0.88, 0.62, 7, 0.55), (0.70, 0.85, 6, 0.9), (0.18, 0.50, 5, 0.25), (0.92, 0.40, 5, 0.8),
        (0.38, 0.88, 6, 0.45), (0.64, 0.10, 6, 0.6), (0.06, 0.80, 7, 0.1), (0.76, 0.50, 4, 0.4),
    ]

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                ZStack {
                    ForEach(0..<Self.seeds.count, id: \.self) { i in
                        let s = Self.seeds[i]
                        // Each sparkle lives 3 seconds: fades in, out, and drifts up 14pt meanwhile.
                        let life = (t / 3 + s.phase).truncatingRemainder(dividingBy: 1)
                        let glow = sin(life * .pi)
                        PlusSparkleShape()
                            .fill(PlusBadgeStyle.color)
                            .frame(width: s.size, height: s.size)
                            .scaleEffect(CGFloat(0.6 + 0.4 * glow))
                            .opacity(glow * 0.9)
                            .position(x: s.x * geo.size.width,
                                      y: s.y * geo.size.height - CGFloat(life) * 14)
                    }
                }
            }
        }
    }
}

// MARK: - The feature previews

/// A live picture of one Plus feature, sized to fill the feature sheet's box.
struct PlusFeaturePreview: View {
    let id: String
    /// The real pinned-chat limit, when the server sent one.
    var pins: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { ctx in
            content(t: reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func content(t: Double) -> some View {
        switch id {
        case "badge": badge(t)
        case "storyExpiry": storyExpiry(t)
        case "appIcons": appIcons(t)
        case "morePins": morePins(t)
        case "profileVisitors": visitors(t)
        case "animatedAvatar": animatedAvatar(t)
        case "storyRewatch": rewatch(t)
        case "bubbleStyles": bubbles(t)
        case "sharedWallpaper": wallpaper(t)
        case "sendEffects": effects(t)
        case "chatKey": chatKey(t)
        case "gifts": gift(t)
        case "chatFolders": folders(t)
        default: PlusBadgeImage(size: 64)
        }
    }

    // MARK: Pieces

    private static let faces: [(String, Color)] = [
        ("A", Color(hex: 0xFF9F0A)), ("H", Color(hex: 0x30B0C7)), ("M", Color(hex: 0x7D5CFF)),
        ("S", Color(hex: 0x34C759)), ("Y", Color(hex: 0xFF5E7A)),
    ]

    private func face(_ i: Int, size: CGFloat = 30) -> some View {
        let f = Self.faces[i % Self.faces.count]
        return Circle()
            .fill(f.1.gradient)
            .frame(width: size, height: size)
            .overlay(Text(f.0).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white))
    }

    /// A grey stand-in for a line of text.
    private func line(_ width: CGFloat, height: CGFloat = 7) -> some View {
        Capsule().fill(Color.secondary.opacity(0.25)).frame(width: width, height: height)
    }

    /// One chat-list row: a face, a name, a grey preview line, and whatever goes on the right.
    private func chatRow<Trailing: View>(_ i: Int, name: String, star: Bool = false,
                                         @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 10) {
            face(i)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text(name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    if star { PlusBadgeImage(size: 13) }
                }
                line(90)
            }
            Spacer(minLength: 6)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func bubble(_ text: String, mine: Bool, fill: AnyShapeStyle? = nil, ink: Color? = nil) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(ink ?? (mine ? Color.white : Color.primary))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(fill ?? (mine ? AnyShapeStyle(PlusBadgeStyle.color) : AnyShapeStyle(Color(.secondarySystemGroupedBackground))),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    /// The Plus star in white, for places that sit on the Plus blue.
    private func whiteStar(_ side: CGFloat) -> some View {
        Image("ic_plus_badge").renderingMode(.template).resizable().scaledToFit()
            .foregroundStyle(.white)
            .frame(width: side, height: side)
    }

    /// 0...1, rising and falling once every `period` seconds.
    private func wave(_ t: Double, _ period: Double) -> Double {
        (sin(t / period * 2 * .pi) + 1) / 2
    }

    // MARK: Each feature

    private func badge(_ t: Double) -> some View {
        VStack(spacing: 8) {
            chatRow(0, name: "You", star: true) { Text("9:41").font(.caption2).foregroundStyle(.secondary) }
                .scaleEffect(CGFloat(1 + 0.03 * wave(t, 2.4)))
            chatRow(1, name: "Hodan") { Text("9:30").font(.caption2).foregroundStyle(.secondary) }
                .opacity(0.7)
        }
    }

    private func storyExpiry(_ t: Double) -> some View {
        let hours = [6, 12, 24, 48]
        let pick = reduceMotion ? 3 : Int(t / 1.6) % hours.count
        return VStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(AngularGradient(colors: [PlusBadgeStyle.color, Color(hex: 0x7D5CFF), PlusBadgeStyle.color],
                                            center: .center, angle: .zero), lineWidth: 3)
                    .frame(width: 66, height: 66)
                face(0, size: 56)
            }
            HStack(spacing: 6) {
                ForEach(0..<hours.count, id: \.self) { i in
                    Text("\(hours[i]) h")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(i == pick ? Color.white : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(i == pick ? AnyShapeStyle(PlusBadgeStyle.color) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                                    in: Capsule())
                }
            }
            .animation(.easeInOut(duration: 0.25), value: pick)
        }
    }

    private func appIcons(_ t: Double) -> some View {
        let icons = PlusAppIcons.all
        let lifted = reduceMotion ? 1 : Int(t / 1.2) % icons.count
        return HStack(spacing: 10) {
            ForEach(0..<icons.count, id: \.self) { i in
                iconTile(icons[i].name)
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .shadow(color: .black.opacity(i == lifted ? 0.25 : 0.1), radius: i == lifted ? 6 : 2, y: 2)
                    .offset(y: i == lifted ? -8 : 0)
                    .scaleEffect(i == lifted ? 1.08 : 1)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: lifted)
    }

    @ViewBuilder private func iconTile(_ name: String) -> some View {
        if let ui = UIImage(named: name) {
            Image(uiImage: ui).resizable().scaledToFill()
        } else {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(PlusBadgeStyle.color.gradient)
                .overlay(whiteStar(22))
        }
    }

    private func morePins(_ t: Double) -> some View {
        // The pins land one by one, then the loop starts again.
        let shownPins = reduceMotion ? 3 : min(3, Int(t / 0.7) % 6 + 1)
        let names = ["Family", "Hodan", "Work", "Yusuf"]
        return VStack(spacing: 6) {
            ForEach(0..<names.count, id: \.self) { i in
                chatRow(i, name: names[i]) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .rotationEffect(.degrees(45))
                        .foregroundStyle(PlusBadgeStyle.color)
                        .opacity(i < shownPins ? 1 : 0)
                        .scaleEffect(i < shownPins ? 1 : 0.3)
                }
            }
        }
        .scaleEffect(0.86)
        .animation(.spring(response: 0.35, dampingFraction: 0.65), value: shownPins)
    }

    private func visitors(_ t: Double) -> some View {
        let times = ["2 min ago", "1 h ago", "Yesterday"]
        let names = ["Amina", "Hassan", "Sagal"]
        let step = reduceMotion ? 3 : Int(t / 0.8) % 6 + 1
        return VStack(spacing: 7) {
            ForEach(0..<names.count, id: \.self) { i in
                chatRow(i, name: names[i]) {
                    Text(times[i]).font(.caption2).foregroundStyle(.secondary)
                }
                .opacity(i < step ? 1 : 0)
                .offset(y: i < step ? 0 : 8)
            }
        }
        .animation(.easeOut(duration: 0.35), value: step)
    }

    private func animatedAvatar(_ t: Double) -> some View {
        ZStack {
            Circle()
                .fill(AngularGradient(colors: [Color(hex: 0x7D5CFF), PlusBadgeStyle.color, Color(hex: 0x30B0C7),
                                               Color(hex: 0xFF5E7A), Color(hex: 0x7D5CFF)],
                                      center: .center, angle: .degrees(t * 50)))
                .frame(width: 104, height: 104)
            Circle()
                .fill(.white.opacity(0.25))
                .frame(width: 40, height: 40)
                .offset(x: CGFloat(sin(t * 1.3)) * 24, y: CGFloat(cos(t * 0.9)) * 18)
                .blur(radius: 10)
            Text("Y")
                .font(.system(size: 42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 104, height: 104)
        .clipShape(Circle())
        .scaleEffect(CGFloat(1 + 0.04 * wave(t, 2.2)))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "play.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(PlusBadgeStyle.color, in: Circle())
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
        }
    }

    private func rewatch(_ t: Double) -> some View {
        let count = reduceMotion ? 3 : Int(t / 1.4) % 3 + 2
        return VStack(spacing: 8) {
            chatRow(2, name: "Maryan") {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .bold))
                    Text("\(count)").font(.system(size: 13, weight: .semibold)).contentTransition(.numericText())
                }
                .foregroundStyle(PlusBadgeStyle.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(PlusBadgeStyle.color.opacity(0.14), in: Capsule())
            }
            chatRow(3, name: "Abdi") {
                Image(systemName: "eye").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .opacity(0.7)
        }
        .animation(.snappy, value: count)
    }

    private func bubbles(_ t: Double) -> some View {
        let styles = PlusBubbles.all
        let i = reduceMotion ? 0 : Int(t / 2) % max(1, styles.count)
        let look = styles.isEmpty ? nil : styles[i].look(scheme == .dark)
        let fill: AnyShapeStyle? = look.map { l in
            AnyShapeStyle(LinearGradient(colors: l.fill.map { Color(hex: $0) },
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        let ink = look.map { Color(hex: $0.text) }
        return VStack(spacing: 8) {
            bubble("Did you see the new look?", mine: false)
            bubble("Yes, my bubbles have it now", mine: true, fill: fill, ink: ink)
            bubble(styles.isEmpty ? "Plus" : styles[i].name, mine: true, fill: fill, ink: ink)
        }
        .animation(.easeInOut(duration: 0.5), value: i)
    }

    private func wallpaper(_ t: Double) -> some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x30B0C7).opacity(0.55), Color(hex: 0x7D5CFF).opacity(0.55)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .hueRotation(.degrees(wave(t, 6) * 40))
            ForEach(0..<8, id: \.self) { k in
                Image(systemName: k % 2 == 0 ? "leaf.fill" : "sparkle")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.35))
                    .position(x: CGFloat(30 + (k * 53) % 260), y: CGFloat(20 + (k * 37) % 130))
            }
            VStack(spacing: 8) {
                bubble("Look at our new wallpaper", mine: false)
                bubble("I see it too", mine: true)
            }
            .padding(.horizontal, 14)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func effects(_ t: Double) -> some View {
        let phase = reduceMotion ? 0.45 : (t / 1.8).truncatingRemainder(dividingBy: 1)
        return ZStack {
            bubble("Happy birthday!", mine: true)
                .padding(.trailing, 12)
            ForEach(0..<12, id: \.self) { k in
                let angle = Double(k) / 12 * 2 * .pi
                let dist = CGFloat(phase) * 80
                Image(systemName: SendEffect.allCases[k % SendEffect.allCases.count].symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(k % 3 == 0 ? Color(hex: 0xFF5E7A) : (k % 3 == 1 ? PlusBadgeStyle.color : Color(hex: 0xFF9F0A)))
                    .offset(x: 70 + CGFloat(cos(angle)) * dist, y: CGFloat(sin(angle)) * dist * 0.7)
                    .opacity(1 - phase)
            }
        }
    }

    private func chatKey(_ t: Double) -> some View {
        let digits = Array("204816")
        let typed = reduceMotion ? digits.count : min(digits.count, Int(t / 0.45) % (digits.count + 4))
        return VStack(spacing: 12) {
            HStack(spacing: 6) {
                Image("ic_chat_key").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 18, height: 18)
                Text("Chat Key").font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(PlusBadgeStyle.color)
            HStack(spacing: 7) {
                ForEach(0..<digits.count, id: \.self) { i in
                    Text(i < typed ? String(digits[i]) : "")
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .frame(width: 34, height: 44)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(i == typed ? PlusBadgeStyle.color : .clear, lineWidth: 2))
                }
            }
        }
    }

    private func gift(_ t: Double) -> some View {
        ZStack {
            Image(systemName: "gift.fill")
                .font(.system(size: 76))
                .foregroundStyle(PlusBadgeStyle.color.gradient)
                .rotationEffect(.degrees(sin(t * 3) * 4 * wave(t, 3)))
            whiteStar(30)
                .offset(x: 34, y: -36)
                .scaleEffect(CGFloat(1 + 0.1 * wave(t, 1.6)))
        }
        .offset(y: CGFloat(-6 * wave(t, 1.5)))
    }

    private func folders(_ t: Double) -> some View {
        let tabs = ["All", "Family", "Work", "Friends"]
        let pick = reduceMotion ? 1 : Int(t / 1.5) % tabs.count
        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(0..<tabs.count, id: \.self) { i in
                    Text(tabs[i])
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(i == pick ? Color.white : Color.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(i == pick ? AnyShapeStyle(PlusBadgeStyle.color) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                                    in: Capsule())
                }
            }
            chatRow(pick, name: ["Hodan", "Mum", "Team", "Yusuf"][pick]) {
                Text("9:41").font(.caption2).foregroundStyle(.secondary)
            }
            chatRow(pick + 1, name: ["Abdi", "Dad", "Office", "Sagal"][pick]) {
                Text("8:15").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .scaleEffect(0.92)
        .animation(.easeInOut(duration: 0.25), value: pick)
    }
}
