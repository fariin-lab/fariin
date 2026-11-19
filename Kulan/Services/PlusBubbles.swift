import Foundation
import UIKit
import Observation
import FirebaseFunctions

/// ⛔ FARIIN PLUS BUBBLE STYLES (owner 2026-11-19, contract feature `bubbleStyles`).
///
/// A Plus member picks ONE exclusive style (Settings > Appearance > Plus Bubble Style). It is not
/// put on each message like the free styles (`BubbleStyles`, the message's `bs`): it lives on the
/// person's profile, `users/{uid}.plusBubble = { s, u, at }`, which only the server callable
/// `plusBubbleStyle` writes (firestore.rules keeps the field server-only), and only for an account
/// allowed to see Plus with the feature on. So nobody can give themselves one with a changed app.
///
/// Who draws it: the other person in a one-to-one chat reads it from the users doc the chat
/// already listens to (`ThreadRepository.otherPlusBubble`), and I read mine from my own profile
/// listener (`PlusBubbleStore.mine`). No read per message, nothing new to fetch.
///
/// Plus ending: `u` is when Plus ends; the server moves it on a grant, gift or revoke. A style
/// whose `u` has passed draws as the normal bubble, so it stops by itself.
///
/// Where it draws: text bubbles in one-to-one chats, the same place the free styles draw (owner
/// 2026-11-10: bubble styles are for chats with one person; groups use Bubble Color). A message
/// that carries its own free style (`bs`) keeps that one; the Plus style fills the rest.
/// Receivers see the bubble only: no badge, no name, no tap, nothing that says Plus.
struct PlusBubble: Equatable {
    let style: String
    /// When it stops showing, in ms since 1970.
    let until: Double

    /// The stored map, checked: a known style id and an end. Anything else is no style.
    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let s = d["s"] as? String, PlusBubbles.ids.contains(s),
              let u = (d["u"] as? NSNumber)?.doubleValue, u > 0 else { return nil }
        style = s
        until = u
    }

    init(style: String, until: Double) {
        self.style = style
        self.until = until
    }

    /// Still showing: its end is ahead of the clock.
    var active: Bool { until > Date().timeIntervalSince1970 * 1000 }
}

enum PlusBubbles {
    /// The server's fixed list (lib/plus.js BUBBLE_STYLES), in the page's order after Classic.
    static let ids = ["sunset", "ocean", "dusk"]
    /// The normal bubble. Choosing it removes the style.
    static let classicName = "Classic"

    /// ⛔ ONE LOOK FOR LIGHT AND DARK, each a diagonal gradient inside the bubble (the approved
    /// preview, 135 degrees). Every look has its own text colour, checked for contrast against BOTH
    /// stops: dark text on Sunset and Ocean (white was 2:1 on their light ends), white on Dusk.
    /// The fills are opaque, so Reduce Transparency changes nothing.
    static let all: [BubbleStyle] = [
        make("sunset", "Sunset", [0xFF5E7A, 0xFF9F0A], text: 0x2B0710),
        make("ocean", "Ocean", [0x2AD17A, 0x0A9FB5], text: 0x00262B),
        make("dusk", "Dusk", [0x7D5CFF, 0x0590F7], text: 0xFFFFFF),
    ]

    /// Increase Contrast (Settings > Accessibility > Display > Increase Contrast): black text on the
    /// light styles, deeper stops under the white text of Dusk. At least 5.5:1 on every stop.
    static let strong: [BubbleStyle] = [
        make("sunset", "Sunset", [0xFF5E7A, 0xFF9F0A], text: 0x000000),
        make("ocean", "Ocean", [0x2AD17A, 0x0A9FB5], text: 0x000000),
        make("dusk", "Dusk", [0x5B3FD9, 0x0368C2], text: 0xFFFFFF),
    ]

    private static func make(_ id: String, _ name: String, _ fill: [UInt], text: UInt) -> BubbleStyle {
        let look = BubbleStyle.Look(fill: fill, text: text, diagonal: true)
        return BubbleStyle(id: id, name: name, plus: true, light: look, dark: look)
    }

    /// The style to draw for an id, in the reader's contrast setting (`strong`: Increase Contrast is
    /// on, read on the main actor by the caller); nil for an unknown id.
    static func style(_ id: String?, strong useStrong: Bool) -> BubbleStyle? {
        guard let id else { return nil }
        return (useStrong ? strong : all).first { $0.id == id }
    }

    /// What a stored style draws right now: nil when there is none or its end has passed.
    static func drawn(_ b: PlusBubble?, strong useStrong: Bool) -> BubbleStyle? {
        guard let b, b.active else { return nil }
        return style(b.style, strong: useStrong)
    }

    /// The display name for the Settings row.
    static func name(_ id: String?) -> String {
        style(id, strong: false)?.name ?? classicName
    }
}

/// My own Plus bubble style, from my profile (`ProfileStore`'s live listener on my users doc), so my
/// bubbles wear it on my screen as they do on the other person's.
@MainActor @Observable
final class PlusBubbleStore {
    static let shared = PlusBubbleStore()
    private init() {}

    private(set) var mine: PlusBubble?

    /// My users doc's `plusBubble`, read from a snapshot of it.
    func record(_ v: PlusBubble?) {
        if v != mine { mine = v }
    }

    /// Sign-out: nothing of the last account stays.
    func clear() {
        if mine != nil { mine = nil }
    }

    enum ChooseError: Error {
        /// The server's own plain words (needs Plus, wait a moment).
        case refused(String)
        /// Offline, a server error, or the feature gone for this account.
        case failed
    }

    /// `plusBubbleStyle({ style })`; nil = Classic. The server checks everything again; on success
    /// the style shows at once here, and my profile listener confirms it a moment later.
    func choose(_ id: String?) async throws {
        do {
            let r = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusBubbleStyle").call(["style": id ?? "classic"])
            let d = r.data as? [String: Any] ?? [:]
            if let id, let u = (d["until"] as? NSNumber)?.doubleValue {
                mine = PlusBubble(style: id, until: u)
            } else if id == nil {
                mine = nil
            }
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            let details = e.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            if details?["code"] is String || e.code == FunctionsErrorCode.resourceExhausted.rawValue,
               !e.localizedDescription.isEmpty {
                throw ChooseError.refused(e.localizedDescription)
            }
            throw ChooseError.failed
        } catch {
            throw ChooseError.failed
        }
    }
}
