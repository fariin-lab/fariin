import SwiftUI
import StoreKit

// FARIIN PLUS OFFERS ON THE PLUS PAGE (owner 2026-11-29, fariin-plans/PLUS-OFFERS-1129.md).
// The server says which offer this account may see and when it really ends (PlusStore.offer); the
// App Store says what it costs and whether this person may have it (PlusPurchases.terms). Words with
// a price are built here from StoreKit values only. Nothing shows while purchases are off.

/// Words for one offer on one plan, from StoreKit's own values.
enum PlusOfferWords {
    /// "mo" / "yr" / "wk" / "day" for the button, "month" / "year" ... for sentences.
    static func short(_ u: Product.SubscriptionPeriod.Unit) -> String {
        switch u {
        case .day: return "day"
        case .week: return "wk"
        case .month: return "mo"
        case .year: return "yr"
        @unknown default: return "mo"
        }
    }

    static func word(_ u: Product.SubscriptionPeriod.Unit, _ n: Int) -> String {
        let w: String
        switch u {
        case .day: w = "day"
        case .week: w = "week"
        case .month: w = "month"
        case .year: w = "year"
        @unknown default: w = "month"
        }
        return n == 1 ? "1 \(w)" : "\(n) \(w)s"
    }

    /// How long the offer lasts, e.g. "1 month", "3 months", "1 week".
    static func length(_ t: PlusPurchases.OfferTerms) -> String {
        if t.mode == .payAsYouGo { return word(t.unit, t.unitValue * t.periodCount) }
        return word(t.unit, t.unitValue)
    }

    /// The plan's own period, e.g. ("mo", "month").
    static func planUnit(_ p: Product) -> (short: String, word: String) {
        guard let period = p.subscription?.subscriptionPeriod else { return ("mo", "month") }
        if period.unit == .month, period.value == 12 { return ("yr", "year") }
        let u = period.unit
        return (short(u), word(u, 1).replacingOccurrences(of: "1 ", with: ""))
    }

    /// The button: "Try for $0.99/mo", "Try 1 month free", "Get 3 months for $1.99".
    static func button(_ t: PlusPurchases.OfferTerms) -> String {
        switch t.mode {
        case .freeTrial: return "Try \(length(t)) free"
        case .payUpFront: return "Get \(length(t)) for \(t.price)"
        default:
            let per = t.unitValue == 1 ? short(t.unit) : word(t.unit, t.unitValue)
            return "Try for \(t.price)/\(per)"
        }
    }

    /// The banner's big line: "Try Plus for $0.99/mo".
    static func headline(_ t: PlusPurchases.OfferTerms) -> String {
        switch t.mode {
        case .freeTrial: return "Try Plus free for \(length(t))"
        case .payUpFront: return "Get Plus for \(length(t)) for \(t.price)"
        default:
            let per = t.unitValue == 1 ? short(t.unit) : word(t.unit, t.unitValue)
            return "Try Plus for \(t.price)/\(per)"
        }
    }

    /// What happens after: "1 month, then $4.99/month". Both prices from the store.
    static func after(_ t: PlusPurchases.OfferTerms, plan p: Product) -> String {
        "\(length(t)), then \(p.displayPrice)/\(planUnit(p).word)"
    }

    /// "47:57:59" up to 99 hours, then "5 days".
    static func countdown(_ left: TimeInterval) -> String {
        let s = max(0, Int(left.rounded(.down)))
        let h = s / 3600, m = (s % 3600) / 60, x = s % 60
        if h >= 100 { return "\(h / 24) days" }
        return String(format: "%02d:%02d:%02d", h, m, x)
    }
}

/// The offer card above the plans. ⛔ LOOK — owner 2026-12-01 with a picture ("offer design, make it
/// like this"): the offer as one big centred line, and under it a soft grey rounded box counting
/// down DAYS : HR : MIN : SEC, bold numbers over small grey words. It counts to the real end the
/// owner set and hides itself once that moment passes. The "then $4.99/month" line stays (small,
/// under the box): the subscribe button shows only the offer price, and the full terms must be
/// readable before buying.
struct PlusOfferBanner: View {
    let endsAt: Date
    /// The store's terms and the plan they are on; nil for an offer code (no price in the app).
    let terms: PlusPurchases.OfferTerms?
    let plan: Product?
    /// Offer codes: opens the App Store's redeem sheet.
    var onRedeem: (() -> Void)?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = endsAt.timeIntervalSince(ctx.date)
            if left > 0 {
                VStack(spacing: 14) {
                    Text(terms.map(PlusOfferWords.headline) ?? "You have a Fariin Plus offer")
                        .font(.system(size: 26, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    OfferClock(left: left)
                    if let terms, let plan {
                        Text(PlusOfferWords.after(terms, plan: plan))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("Redeem your offer code in the App Store.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let onRedeem {
                        Button("Redeem Offer Code", action: onRedeem)
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .accessibilityElement(children: .contain)
            }
        }
    }
}

/// DAYS : HR : MIN : SEC in a grey rounded box (owner 2026-12-01): two-digit bold numbers, the unit
/// in small grey capitals under each, light colons between.
private struct OfferClock: View {
    let left: TimeInterval

    var body: some View {
        let s = max(0, Int(left.rounded(.down)))
        let parts: [(Int, String)] = [(s / 86400, "DAYS"), ((s % 86400) / 3600, "HR"),
                                      ((s % 3600) / 60, "MIN"), (s % 60, "SEC")]
        HStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                if i > 0 {
                    Text(":")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 22)
                }
                VStack(spacing: 1) {
                    Text(String(format: "%02d", part.0))
                        .font(.system(size: 22, weight: .bold))
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                    Text(part.1)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 40)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Offer ends in \(PlusOfferWords.countdown(left))")
    }
}
