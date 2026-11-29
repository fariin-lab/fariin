import SwiftUI
import UIKit

/// THE LOCKED PLUS FEATURE GATE (owner 2026-11-20, gate spec in the Plus research notes).
///
/// An account that can see Fariin Plus but does not have it (`PlusStore.State.locked`) finds every
/// Plus feature where a Plus member would, with a small lock. A tap on it comes here, and only here:
/// `PlusGate.present(feature:)` opens a sheet about THAT feature (its live preview, title and words,
/// a round X), sized to its content. Its one button closes the sheet and opens the Fariin Plus page,
/// where buying happens; nothing is bought from the gate itself. A count that is full (pinned chats)
/// opens the limit sheet instead (`presentLimit`), with the Free N / Plus M bar.
///
/// Only the screen changes: the server still refuses a locked account on its own.
@MainActor
enum PlusGate {
    /// Features whose gate button reads "Unlock with Fariin Plus" (things you see). The rest are
    /// functional and read "Learn About Fariin Plus".
    static let visualFeatures: Set<String> = [
        "appIcons", "pictureBubbles", "bubbleStyles", "sendEffects", "badge", "animatedAvatar", "sharedWallpaper",
        "scratchCard",
    ]

    /// One feature's sheet. `source` names the entry point (kept for later counting; nothing is
    /// logged today). `delay` lets a menu, alert or sheet finish closing first.
    static func present(feature: String, source: String = "", after delay: TimeInterval = 0) {
        _ = source
        show(after: delay) { box, close, getPlus in
            AnyView(PlusGateSheet(feature: feature, onClose: close, onGetPlus: getPlus) { box.height = $0 })
        }
    }

    /// The limit-reached sheet: `count` in use, `free` without Plus, `plus` with it.
    static func presentLimit(_ kind: PlusLimitKind, count: Int, free: Int, plus: Int, after delay: TimeInterval = 0) {
        show(after: delay) { box, close, getPlus in
            AnyView(PlusLimitSheet(kind: kind, count: count, free: free, plus: plus,
                                   onClose: close, onGetPlus: getPlus) { box.height = $0 })
        }
    }

    // MARK: - Presenting

    /// The content's measured height, read by the sheet's detent.
    final class HeightBox {
        var onChange: (() -> Void)?
        var height: CGFloat = 0 {
            didSet { if abs(height - oldValue) > 0.5 { onChange?() } }
        }
    }

    private static let tag = 0x504C4754
    private static let detentId = UISheetPresentationController.Detent.Identifier("plusGate")

    private static func show(after delay: TimeInterval,
                             build: @escaping (HeightBox, @escaping () -> Void, @escaping () -> Void) -> AnyView) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let top = WebLink.topViewController(), top.view.tag != tag else { return }
            let box = HeightBox()
            // Before the first measure: a square plus room for the words and the button.
            let estimate = top.view.bounds.width + 230
            weak var hostRef: UIViewController?
            let close: () -> Void = { hostRef?.dismiss(animated: true) }
            let getPlus: () -> Void = {
                // The gate goes down first; the Plus page comes up once it has.
                hostRef?.dismiss(animated: true) { PlusStore.presentUpsell() }
            }
            let host = UIHostingController(rootView: build(box, close, getPlus))
            hostRef = host
            host.view.tag = tag
            // ⛔ PRESENTED LIKE THE SHARE STORY SHEET (owner 2026-11-29 on build 1274: "fix safe
            // areas, DON'T change the background, make it like the share sheet, that one uses safe
            // areas"). Our solid ground, the system's corners and grabber; the sheets report their
            // content height PLUS the system's bottom safe area (`ShareStorySheet.sheetHeight` adds
            // the same strip), so the button sits above the home indicator by the system's inset.
            host.view.backgroundColor = .systemBackground
            host.modalPresentationStyle = .pageSheet
            if let sheet = host.sheetPresentationController {
                sheet.detents = [.custom(identifier: detentId) { ctx in
                    let h = box.height > 0 ? box.height : estimate
                    return min(h, ctx.maximumDetentValue)
                }]
                sheet.prefersGrabberVisible = true
            }
            // The measured height lands after the first layout: the detent follows it.
            box.onChange = { [weak host] in
                guard let sheet = host?.sheetPresentationController else { return }
                sheet.animateChanges { sheet.invalidateDetents() }
            }
            top.present(host, animated: true)
        }
    }
}

/// What a limit sheet counts.
enum PlusLimitKind {
    case pins, folders

    var glyph: String { self == .pins ? "pin.fill" : "ic_tabs" }

    func body(free: Int, plus: Int) -> String {
        switch self {
        case .pins:
            return "You can pin up to \(free) chats. Fariin Plus lets you pin up to \(plus)."
        case .folders:
            return "You can make up to \(free) tabs. Fariin Plus lets you make up to \(plus)."
        }
    }
}

// MARK: - The feature sheet

/// One feature, no paging: the live preview as a square edge to edge, the title, the words, and
/// the button. The round glass X sits top-left over the preview.
struct PlusGateSheet: View {
    let feature: String
    let onClose: () -> Void
    let onGetPlus: () -> Void
    let onHeight: (CGFloat) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var contentHeight: CGFloat = 0
    /// The sheet's own bottom safe area (the home indicator strip), read from the system.
    @State private var safeBottom: CGFloat = 0

    private var text: (title: String, detail: String) {
        PlusView.featureText(feature) ?? ("Fariin Plus", "This is part of Fariin Plus.")
    }

    var body: some View {
        VStack(spacing: 0) {
            PlusFeaturePreview(id: feature, pins: PlusStore.shared.plusPinLimit, active: true)
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipped()
                .offset(y: appeared || reduceMotion ? 0 : 24)
                .opacity(appeared || reduceMotion ? 1 : 0)
                .accessibilityHidden(true)

            Text(text.title)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
                .accessibilitySortPriority(4)

            Text(text.detail)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .accessibilitySortPriority(3)

            PlusGateButton(title: PlusGateButton.title(for: feature),
                           star: PlusGate.visualFeatures.contains(feature),
                           hasPlus: PlusStore.shared.isPlus,
                           action: PlusStore.shared.isPlus ? onClose : onGetPlus)
                .padding(.top, 20)
                .accessibilitySortPriority(2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            contentHeight = h
            onHeight(h + SheetBottom.room(safeBottom))
        }
        .overlay(alignment: .topLeading) {
            CloseXButton(diameter: 44, action: onClose)
                .accessibilityLabel("Close")
                .accessibilitySortPriority(1)
                .padding(16)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { b in
            safeBottom = b
            if contentHeight > 0 { onHeight(contentHeight + SheetBottom.room(b)) }
        }
        // owner 2026-11-28: picked pictures, no phone screens; the top of the sheet carries the
        // feature's colour, fading to the sheet's own background by about the middle.
        .background {
            ZStack {
                Color(uiColor: .systemBackground)
                PlusSheetGlow(id: feature)
            }
            .ignoresSafeArea()
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { appeared = true }
        }
    }
}

/// The gate's one button: 52pt, capsule, the system's prominent glass in the Plus blue.
struct PlusGateButton: View {
    let title: String
    var star = false
    var hasPlus = false
    let action: () -> Void

    static func title(for feature: String) -> String {
        PlusGate.visualFeatures.contains(feature) ? "Unlock with Fariin Plus" : "Learn About Fariin Plus"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(hasPlus ? "Got It" : title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if star && !hasPlus {
                    Image("ic_plus_badge")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 17, height: 17)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
            // With the large control's own padding the capsule stands about 52pt.
            .frame(minHeight: 38)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .tint(PlusBadgeStyle.color)
        .padding(.horizontal, 30)
        .padding(.bottom, 8)
    }
}

// MARK: - The limit sheet

/// "Limit reached": the bar with the free part in grey and the Plus part in the Plus blue, a round
/// badge with the count riding on it, and one button to the Plus page ("Got It" for a Plus member
/// already at the Plus limit).
struct PlusLimitSheet: View {
    let kind: PlusLimitKind
    let count: Int
    let free: Int
    let plus: Int
    let onClose: () -> Void
    let onGetPlus: () -> Void
    let onHeight: (CGFloat) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var landed = false
    @State private var contentHeight: CGFloat = 0
    /// The sheet's own bottom safe area (the home indicator strip), read from the system.
    @State private var safeBottom: CGFloat = 0

    private var hasPlus: Bool { PlusStore.shared.isPlus }
    /// Where the free part ends along the bar, 0...1.
    private var freeShare: CGFloat { plus > 0 ? min(1, max(0.2, CGFloat(free) / CGFloat(plus))) : 1 }
    /// Where the badge sits along the bar, 0...1.
    private var countShare: CGFloat { plus > 0 ? min(1, CGFloat(count) / CGFloat(plus)) : 1 }

    var body: some View {
        VStack(spacing: 0) {
            Text("Limit Reached")
                .font(.title3.weight(.semibold))
                .padding(.top, 74)
                .accessibilityAddTraits(.isHeader)

            bar
                .padding(.horizontal, 30)
                .padding(.top, 64)

            Text(kind.body(free: free, plus: plus))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .padding(.top, 20)

            PlusGateButton(title: "Raise the Limit with Fariin Plus", hasPlus: hasPlus,
                           action: hasPlus ? onClose : onGetPlus)
                .padding(.top, 24)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            contentHeight = h
            onHeight(h + SheetBottom.room(safeBottom))
        }
        .overlay(alignment: .topLeading) {
            CloseXButton(diameter: 44, action: onClose)
                .accessibilityLabel("Close")
                .padding(16)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { b in
            safeBottom = b
            if contentHeight > 0 { onHeight(contentHeight + SheetBottom.room(b)) }
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .onAppear {
            if reduceMotion { landed = true; return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.62).delay(0.15)) { landed = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
    }

    private var bar: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ZStack(alignment: .leading) {
                        Color(uiColor: .tertiarySystemFill)
                        Text("Free \(free)")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 12)
                    }
                    .frame(width: w * freeShare)
                    ZStack(alignment: .trailing) {
                        LinearGradient(colors: [PlusBadgeStyle.color.opacity(0.75), PlusBadgeStyle.color],
                                       startPoint: .leading, endPoint: .trailing)
                        Text("Plus \(plus)")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.trailing, 12)
                    }
                }
                .frame(height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))

                // The badge with the count, riding above the bar at where the count is.
                VStack(spacing: 0) {
                    HStack(spacing: 3) {
                        Image(glyph: kind.glyph).resizable().scaledToFit().frame(width: 14, height: 14).font(.system(size: 13, weight: .semibold))
                        Text("\(count)").font(.system(size: 15, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.6)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(PlusBadgeStyle.color))
                }
                .scaleEffect(landed ? 1 : 0.1)
                .position(x: landed ? max(24, min(w - 24, w * (hasPlus ? countShare : freeShare))) : 24, y: -30)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(count) in use")
            }
        }
        .frame(height: 30)
    }
}

/// ⛔ THE BOTTOM BUTTON SITS JUST ABOVE THE HOME BAR (owner 2026-11-29: "less space under it", on the
/// Schedule Message and Plus sheets). The sheet's detent used to add the WHOLE bottom safe area
/// (34pt) under the content's own 8pt, which left ~50pt of empty sheet under the button. Only the
/// part of the safe area the home bar line itself needs is added now, so the button ends ~20pt
/// above the sheet's edge. No inset (a phone with a home button): nothing is added, as before.
enum SheetBottom {
    static func room(_ safeBottom: CGFloat) -> CGFloat { max(0, safeBottom - 22) }
}
