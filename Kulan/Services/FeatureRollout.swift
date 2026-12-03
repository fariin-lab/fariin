import Foundation
import SwiftUI
import FirebaseAuth
import FirebaseFirestore

// ⛔ FEATURE ROLLOUT FROM THE ADMIN PANEL: owner 2026-12-03: "off, only Plus users, same country,
// all users, random 10% users", the way the reference app opens a feature step by step. Every new
// feature gets a key here and a rule in `config/features.rollout` (written by adminApi only):
//
//   rollout:   { <key>: { state: "off"|"limited"|"all", users: [uid], plusOnly: Bool,
//                         countries: ["SO", ...], percent: 0-100 } }
//   newBadges: { <key>: { on: Bool, until: Timestamp|null } }   (feature keys only, see FeatureBadge)
//
// The rule, the same on the server (keep the two in step):
//   • "all"      -> on for everyone.
//   • "off"      -> on only for the uids in `users` (the owner's testers).
//   • "limited"  -> uids in `users` are on; otherwise, with no filter set, off; otherwise the account
//                   must pass EVERY filter that is set: plusOnly (my Plus is active), countries (my
//                   phone number's country, else the phone's region), percent (my bucket < percent).
//   • bucket     =  FNV-1a 32-bit over the UTF-8 of "<key>:<uid>" % 100, so the same people stay in
//                   on every launch and the server never has to remember anyone.
// A missing or unreadable rule = off here; each feature still ORs in its older switch
// (newsFeedUsers, articles / articlesChannels), so a config doc from before this keeps working.
// Applied live through LiveFeatures: a door opens or closes while the app is open.

/// The features the panel can roll out. The raw value is the key in `rollout` and `newBadges`.
enum FeatureKey: String, CaseIterable {
    /// The News feed in the Stories page (`NewsFeature`).
    case news
    /// Writing articles in a channel (`ArticleFeature`).
    case articles
}

/// One feature's rule, as the panel wrote it. Anything unexpected reads as the closed choice.
struct RolloutRule: Equatable {
    enum State: String { case off, limited, all }
    let state: State
    let users: Set<String>
    let plusOnly: Bool
    /// ISO alpha-2, upper case.
    let countries: Set<String>
    /// 0-100; 0 = no percent filter.
    let percent: Int

    /// Nil when `raw` is not a map (then the feature has no rule at all).
    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any] else { return nil }
        state = (d["state"] as? String).flatMap(State.init(rawValue:)) ?? .off
        users = Set(((d["users"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty })
        plusOnly = (d["plusOnly"] as? Bool) == true
        countries = Set(((d["countries"] as? [Any]) ?? [])
            .compactMap { ($0 as? String)?.uppercased() }
            .filter { $0.count == 2 })
        let p = (d["percent"] as? NSNumber)?.intValue ?? 0
        percent = min(max(p, 0), 100)
    }

    /// The shape saved for the next launch (plist types only); `init?` reads it back.
    var stored: [String: Any] {
        ["state": state.rawValue, "users": Array(users), "plusOnly": plusOnly,
         "countries": Array(countries), "percent": percent]
    }

    /// Pure, unit-tested. `key` is the feature key (it seeds the bucket).
    func isOn(key: String, uid: String?, isPlus: Bool, country: String?) -> Bool {
        if state == .all { return true }
        guard let uid, !uid.isEmpty else { return false }
        if users.contains(uid) { return true }
        guard state == .limited else { return false }
        // "limited" with nothing chosen is nobody but the listed testers, never everybody.
        guard plusOnly || !countries.isEmpty || percent > 0 else { return false }
        if plusOnly && !isPlus { return false }
        if !countries.isEmpty {
            guard let c = country?.uppercased(), countries.contains(c) else { return false }
        }
        if percent > 0 && percent < 100 && FeatureRollout.bucket(key: key, uid: uid) >= percent { return false }
        return true
    }
}

enum FeatureRollout {
    static let storeKey = "remoteFeatures.rollout.v1"

    /// `config/features.rollout` (or the saved copy): key -> rule. Entries that are not maps are dropped.
    static func parse(_ raw: Any?) -> [String: RolloutRule] {
        guard let d = raw as? [String: Any] else { return [:] }
        var out: [String: RolloutRule] = [:]
        for (k, v) in d { if let r = RolloutRule(v) { out[k] = r } }
        return out
    }

    static func stored(_ rules: [String: RolloutRule]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, r) in rules { out[k] = r.stored }
        return out
    }

    /// FNV-1a 32-bit over the UTF-8 of "<key>:<uid>", mod 100. Same numbers as the server's.
    /// Vectors: "news:abc" -> 20, "articles:abc" -> 96, "news:uid123" -> 34.
    static func bucket(key: String, uid: String) -> Int {
        var h: UInt32 = 2_166_136_261
        for b in (key + ":" + uid).utf8 {
            h ^= UInt32(b)
            h = h &* 16_777_619
        }
        return Int(h % 100)
    }

    /// The panel's rule for this account. False when the feature has no rule. Reads LiveFeatures
    /// (not the main actor), so a non-main reader can ask it and an observing view redraws on a flip.
    static func isOn(_ key: FeatureKey, uid: String?) -> Bool {
        guard let rule = LiveFeatures.shared.rollout[key.rawValue] else { return false }
        // The country is only worked out when the rule filters by it (the chat list asks often).
        return rule.isOn(key: key.rawValue, uid: uid, isPlus: LiveFeatures.shared.myPlus,
                         country: rule.countries.isEmpty ? nil : MyCountry.current())
    }

    /// The same for the signed-in account.
    static func isOnForMe(_ key: FeatureKey) -> Bool {
        isOn(key, uid: Auth.auth().currentUser?.uid)
    }

    /// PlusStore's `isPlus` moved: copy it for the Plus filter. A News rule with plusOnly can turn
    /// News on or off with it, so the chat list follows, the same as a panel flip. PlusStore can be
    /// in its own `init` here (loadState), so nothing else is touched until the next main turn.
    @MainActor static func plusChanged(_ now: Bool) {
        guard LiveFeatures.shared.myPlus != now else { return }
        LiveFeatures.shared.myPlus = now
        guard LiveFeatures.shared.rollout[FeatureKey.news.rawValue]?.plusOnly == true else { return }
        DispatchQueue.main.async { ChannelFollows.shared.newsGateChanged() }
    }
}

/// THE ACCOUNT'S COUNTRY for the rollout's country filter: the calling code of the signed-in
/// phone number, else the region the phone is set to. Nothing is collected; both are on the phone.
enum MyCountry {
    static func current() -> String? {
        let phoneRegion = Locale.current.region?.identifier.uppercased()
        if let phone = Auth.auth().currentUser?.phoneNumber, let c = region(forPhone: phone, locale: phoneRegion) {
            return c
        }
        guard let r = phoneRegion, r.count == 2 else { return nil }
        return r
    }

    /// "+252612345678" -> "SO". A shared calling code (+1, +7, +44 ...) takes the phone's region when
    /// that region uses the same code, else the code's main country. Pure, unit-tested.
    static func region(forPhone phone: String, locale: String?) -> String? {
        let digits = phone.filter(\.isASCII).filter(\.isNumber)
        guard phone.hasPrefix("+"), !digits.isEmpty else { return nil }
        // Calling codes are prefix-free, so the first length that matches is the code.
        for len in 1...3 where digits.count > len {
            guard let regions = byCode[String(digits.prefix(len))] else { continue }
            if let locale, regions.contains(locale) { return locale }
            return regions.first
        }
        return nil
    }

    /// Calling code -> regions, the main one first.
    private static let byCode: [String: [String]] = {
        var out: [String: [String]] = [:]
        for entry in table.split(separator: ";") {
            let parts = entry.split(separator: ":")
            guard parts.count == 2 else { continue }
            out[String(parts[0])] = parts[1].split(separator: ",").map(String.init)
        }
        return out
    }()

    /// One "code:REGIONS" entry per `;` (line breaks are ignored).
    private static let table = """
        1:US,CA,AG,AI,AS,BB,BM,BS,DM,DO,GD,GU,JM,KN,KY,LC,MP,MS,PR,SX,TC,TT,VC,VG,VI;7:RU,KZ;
        20:EG;27:ZA;30:GR;31:NL;32:BE;33:FR;34:ES;36:HU;39:IT,VA;40:RO;41:CH;43:AT;
        44:GB,GG,IM,JE;45:DK;46:SE;47:NO,SJ;48:PL;49:DE;51:PE;52:MX;53:CU;54:AR;55:BR;56:CL;
        57:CO;58:VE;60:MY;61:AU,CC,CX;62:ID;63:PH;64:NZ;65:SG;66:TH;81:JP;82:KR;84:VN;86:CN;
        90:TR;91:IN;92:PK;93:AF;94:LK;95:MM;98:IR;211:SS;212:MA,EH;213:DZ;216:TN;218:LY;220:GM;
        221:SN;222:MR;223:ML;224:GN;225:CI;226:BF;227:NE;228:TG;229:BJ;230:MU;231:LR;232:SL;
        233:GH;234:NG;235:TD;236:CF;237:CM;238:CV;239:ST;240:GQ;241:GA;242:CG;243:CD;244:AO;
        245:GW;246:IO;248:SC;249:SD;250:RW;251:ET;252:SO;253:DJ;254:KE;255:TZ;256:UG;257:BI;
        258:MZ;260:ZM;261:MG;262:RE,YT;263:ZW;264:NA;265:MW;266:LS;267:BW;268:SZ;269:KM;290:SH;
        291:ER;297:AW;298:FO;299:GL;350:GI;351:PT;352:LU;353:IE;354:IS;355:AL;356:MT;357:CY;
        358:FI,AX;359:BG;370:LT;371:LV;372:EE;373:MD;374:AM;375:BY;376:AD;377:MC;378:SM;380:UA;
        381:RS;382:ME;383:XK;385:HR;386:SI;387:BA;389:MK;420:CZ;421:SK;423:LI;500:FK;501:BZ;
        502:GT;503:SV;504:HN;505:NI;506:CR;507:PA;508:PM;509:HT;590:GP,BL,MF;591:BO;592:GY;
        593:EC;594:GF;595:PY;596:MQ;597:SR;598:UY;599:CW,BQ;670:TL;672:NF;673:BN;674:NR;675:PG;
        676:TO;677:SB;678:VU;679:FJ;680:PW;681:WF;682:CK;683:NU;685:WS;686:KI;687:NC;688:TV;
        689:PF;690:TK;691:FM;692:MH;850:KP;852:HK;853:MO;855:KH;856:LA;880:BD;886:TW;960:MV;
        961:LB;962:JO;963:SY;964:IQ;965:KW;966:SA;967:YE;968:OM;970:PS;971:AE;972:IL;973:BH;
        974:QA;975:BT;976:MN;977:NP;992:TJ;993:TM;994:AZ;995:GE;996:KG;998:UZ
        """.replacingOccurrences(of: "\n", with: "")
}

// MARK: - "NEW" on a rolled-out feature

/// ⛔ THE "NEW" PILL ON A FEATURE'S DOOR: owner 2026-12-03 ("I can give a NEW badge from the admin
/// panel"): `config/features.newBadges.<feature key> = { on: true, until: Timestamp|null }`. Shown
/// while it is on and the end time (if any) is ahead, and only until this account opens the feature
/// once (`markSeen`, called from the door's action, never from a draw). Spot badges (the older
/// `{ "<spot id>": ms }` entries, `NewBadges`) are separate and unchanged.
enum FeatureBadge {
    static let storeKey = "remoteFeatures.featureBadges.v1"
    static let seenKey = "remoteFeatures.featureBadgeSeen.v1"

    /// Feature key -> end time in ms, 0 = no end. Only feature keys are read; a spot id or a plain
    /// number under a spot id is the older badge and is left to `NewBadges`.
    static func parse(_ raw: Any?) -> [String: Double] {
        guard let d = raw as? [String: Any] else { return [:] }
        var out: [String: Double] = [:]
        for key in FeatureKey.allCases {
            guard let v = d[key.rawValue] else { continue }
            if let m = v as? [String: Any] {
                guard (m["on"] as? Bool) == true else { continue }
                if let ts = m["until"] as? Timestamp {
                    out[key.rawValue] = ts.dateValue().timeIntervalSince1970 * 1000
                } else if let n = m["until"] as? NSNumber, n.doubleValue > 0 {
                    out[key.rawValue] = n.doubleValue
                } else {
                    out[key.rawValue] = 0
                }
            } else if let n = v as? NSNumber, n.doubleValue > 0 {
                out[key.rawValue] = n.doubleValue
            }
        }
        return out
    }

    /// The saved copy (what `parse` produced last time).
    static func loadStored() -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: Double]) ?? [:]
    }

    private static func seenId(_ key: FeatureKey, uid: String) -> String { uid + "|" + key.rawValue }

    /// When this account's pill for `key` ends (distantFuture = no end), or nil for no pill. Read
    /// from a view, so it redraws when the panel or `markSeen` changes it.
    @MainActor static func until(_ key: FeatureKey) -> Date? {
        guard let end = LiveFeatures.shared.featureBadges[key.rawValue],
              let uid = Auth.auth().currentUser?.uid,
              !LiveFeatures.shared.featureBadgeSeen.contains(seenId(key, uid: uid)) else { return nil }
        return end > 0 ? Date(timeIntervalSince1970: end / 1000) : .distantFuture
    }

    /// This account opened the feature: its pill never shows again on this phone. Called from a
    /// tap or a page's appear/disappear, never from a body (no UserDefaults write during layout).
    @MainActor static func markSeen(_ key: FeatureKey) {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let id = seenId(key, uid: uid)
        guard !LiveFeatures.shared.featureBadgeSeen.contains(id) else { return }
        LiveFeatures.shared.featureBadgeSeen.insert(id)
        UserDefaults.standard.set(Array(LiveFeatures.shared.featureBadgeSeen), forKey: seenKey)
    }
}

/// The "NEW" pill in the app's action colour (black on light, white on dark), for a feature's door.
/// Draws nothing (and takes no room) while the feature has no pill for this account. The timeline
/// wakes once, at the end time, so an open screen loses it on time.
struct FeatureNewPill: View {
    let key: FeatureKey
    /// The corner size, for icon tiles.
    var small = false

    var body: some View {
        if let until = FeatureBadge.until(key) {
            TimelineView(.explicit([until])) { _ in
                if Date() < until {
                    Text("NEW")
                        .font(.system(size: small ? 9 : 11, weight: .bold))
                        .foregroundStyle(Color.onFariinAction)
                        .padding(.horizontal, small ? 5 : 6)
                        .padding(.vertical, small ? 2 : 3)
                        .background(Color.fariinAction, in: Capsule())
                        .fixedSize()
                        .accessibilityLabel("New")
                }
            }
        }
    }
}

extension View {
    /// The feature's "NEW" pill on the top-right corner, for icon tiles (same place as
    /// `newBadgeCorner`). Nothing is drawn for nil or while the feature has no pill for me.
    func featureNewBadgeCorner(_ key: FeatureKey?) -> some View { modifier(FeatureNewBadgeCornerMark(key: key)) }
}

struct FeatureNewBadgeCornerMark: ViewModifier {
    let key: FeatureKey?
    func body(content: Content) -> some View {
        if let key, FeatureBadge.until(key) != nil {
            content.overlay(alignment: .topTrailing) {
                FeatureNewPill(key: key, small: true)
                    .offset(x: 6, y: -6)
                    .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}
