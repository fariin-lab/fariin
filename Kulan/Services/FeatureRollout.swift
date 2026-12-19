import Foundation
import FirebaseAuth
import FirebaseFirestore

// ⛔ FEATURE ROLLOUT FROM THE ADMIN PANEL: owner 2026-12-03: "off, only Plus users, same country,
// all users, random 10% users", the way the reference app opens a feature step by step. Every new
// feature gets a key here and a rule in `config/features.rollout` (written by adminApi only):
//
//   rollout:   { <key>: { state: "off"|"limited"|"all", users: [uid], plusOnly: Bool,
//                         countries: ["SO", ...], percent: 0-100 } }
//   The "New" pill on each feature's door is an ordinary NewBadgeSpots spot ("news",
//   "articles.write", "news.topics"), set in the panel like every other spot.
//
// The rule, the same on the server (keep the two in step):
//   • "all"      -> on for everyone.
//   • "off"      -> on only for the uids in `users` (the owner's testers).
//   • "limited"  -> uids in `users` are on; otherwise, with no filter set, off; otherwise the account
//                   must pass EVERY filter that is set: plusOnly (my Plus is active), countries (my
//                   newest device record's location, as the server reads it; see MyCountry),
//                   percent (my bucket < percent).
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
    /// The topic filter on News For you (`NewsTopicFilter`: News menu > Filter Topics), 2026-12-03. The server checks the same rule
    /// before it filters by a topic.
    case newsTopics
    /// Making stickers from photos (owner 2026-12-04). No rule = on for everyone, as before.
    case stickerPhoto
    /// Making video stickers (owner 2026-12-04). No rule = the older `config/stickers` switch decides.
    case stickerVideo
    // ⛔ OWNER 2026-12-04 ("I want to control all"): every feature the app had without a panel switch.
    // `AppFeature.on` reads them: no rule = on (they were all on before the switch existed).
    case voiceMessages, polls, quotes, scheduledMessages, location, viewOnce, autoDelete
    case editMessages, reactions, customEmoji, storyReposts, postToStory, storyReactionStickers
    case stickerPopular, stickerPublish, stickerSearch, channelComments, calls
    // The second batch (owner 2026-12-04, "add Controls for ALL").
    case createGroup, createChannel, gifs, files, music, forwarding, pinMessages
    case storyLocationSticker, storyLinkSticker, storyWeatherSticker, storyPhotoSticker
    case postStats, channelApiKey, screenShare, glow, activityFeed
    /// The new group / channel / chat profile with its media tabs (owner 2026-12-08: "I want to
    /// control it from the admin panel"). No rule = only @nan, as it was built.
    case profileTabs
    /// Collab posts: Add Collaborator on a channel post (owner 2026-12-19). No rule = only the
    /// owners (`CollabGate`); the server checks the same rule (functions-groups collabOn).
    case collabPosts
}

/// The one question every door asks (owner 2026-12-04). The server refuses too where it can.
enum AppFeature {
    /// No panel rule = on.
    static func on(_ key: FeatureKey) -> Bool { FeatureRollout.ruleForMe(key) ?? true }
    static let offWords = "This isn't available right now."
    /// Thrown by a send whose feature is off (the caller's own error path then runs).
    struct Off: LocalizedError { var errorDescription: String? { AppFeature.offWords } }
    /// For code off the main thread: true (and says so) when `key` is off for me.
    static func refusedAnywhere(_ key: FeatureKey) -> Bool {
        guard !on(key) else { return false }
        Task { @MainActor in ToastNotice.show(offWords) }
        return true
    }
    /// True (and says so) when `key` is off for me: the caller stops.
    @MainActor @discardableResult static func refused(_ key: FeatureKey) -> Bool {
        guard !on(key) else { return false }
        ToastNotice.show(offWords)
        return true
    }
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

    /// The panel's answer for me, or nil when the panel has no rule for this feature yet (for
    /// features that were already open before the panel could switch them).
    static func ruleForMe(_ key: FeatureKey) -> Bool? {
        guard LiveFeatures.shared.rollout[key.rawValue] != nil else { return nil }
        return isOnForMe(key)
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

/// THE ACCOUNT'S COUNTRY for the rollout's country filter, the SAME source as the server
/// (functions-groups lib/rollout.js countryOf): the newest of my last 5 `users/{uid}/devices` records
/// (by lastSeenAt) that has a `location` ("City, Country", written by the server from the network
/// address), mapped to a 2-letter code with an exact copy of the server's name table. Asked once per
/// launch per account, kept in memory and UserDefaults (written from the fetch's answer only). Only
/// when no device location is known: the phone number's calling code, else the phone's region.
enum MyCountry {
    private static let storeKey = "rollout.deviceCountry.v1"
    private static let lock = NSLock()
    /// uid -> code from the devices records. Guarded by `lock`.
    private static var cache: [String: String] =
        (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: String]) ?? [:]
    /// The account whose devices were already asked this launch. Guarded by `lock`.
    private static var askedFor: String?

    static func current() -> String? {
        _ = LiveFeatures.shared.deviceCountryTick   // an observing view redraws when the answer lands
        let phoneRegion = Locale.current.region?.identifier.uppercased()
        let user = Auth.auth().currentUser
        if let uid = user?.uid {
            lock.lock()
            let hit = cache[uid]
            let ask = askedFor != uid
            if ask { askedFor = uid }
            lock.unlock()
            // Never from inside a draw: the read starts on the next main turn.
            if ask { DispatchQueue.main.async { MyCountry.fetch(uid: uid) } }
            if let hit { return hit }
        }
        if let phone = user?.phoneNumber, let c = region(forPhone: phone, locale: phoneRegion) {
            return c
        }
        guard let r = phoneRegion, r.count == 2 else { return nil }
        return r
    }

    /// One small read (limit 5, the owner may read their own devices). The answer is saved and, when
    /// it changed, views redraw and the News chat-list split follows a country rule.
    private static func fetch(uid: String) {
        FirestoreHub.db.collection("users").document(uid).collection("devices")
            .order(by: "lastSeenAt", descending: true).limit(to: 5)
            .getDocuments { snap, _ in
                guard let snap else { return }   // unknown stays unknown until the next launch
                var code: String?
                for d in snap.documents {
                    if let c = MyCountry.countryFromLocation(d.data()["location"]) { code = c; break }
                }
                MyCountry.lock.lock()
                let old = MyCountry.cache[uid]
                if let code { MyCountry.cache[uid] = code } else { MyCountry.cache.removeValue(forKey: uid) }
                let all = MyCountry.cache
                MyCountry.lock.unlock()
                UserDefaults.standard.set(all, forKey: MyCountry.storeKey)
                guard old != code else { return }
                DispatchQueue.main.async {
                    LiveFeatures.shared.deviceCountryTick += 1
                    if LiveFeatures.shared.rollout[FeatureKey.news.rawValue]?.countries.isEmpty == false {
                        ChannelFollows.shared.newsGateChanged()
                    }
                }
            }
    }

    /// "Mogadishu, Somalia" -> "SO"; "City, SO" -> "SO"; "ZZ" or anything unknown -> nil. Same as the
    /// server's countryFromLocation. Pure, unit-tested.
    static func countryFromLocation(_ raw: Any?) -> String? {
        guard let s = raw as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let parts = s.split(separator: ",", omittingEmptySubsequences: false)
        let last = (parts.last.map(String.init) ?? s).trimmingCharacters(in: .whitespacesAndNewlines)
        if last.count == 2, last.allSatisfy({ $0.isASCII && $0.isUppercase }) {
            return last == "ZZ" ? nil : last
        }
        return nameToCode[last.lowercased()]
    }

    /// English region name (lower case) -> code: an exact copy of the server's table (Node 24
    /// Intl.DisplayNames('en') over AA..ZZ minus the withdrawn codes, first name wins; so "germany"
    /// is DE, not DD). Regenerate both together.
    private static let nameToCode: [String: String] = {
        var out: [String: String] = [:]
        for entry in names.split(separator: "|") {
            let kv = entry.split(separator: "=")
            guard kv.count == 2 else { continue }
            out[String(kv[0])] = String(kv[1])
        }
        return out
    }()

    private static let names = """
        ascension island=AC|andorra=AD|united arab emirates=AE|afghanistan=AF|
        antigua & barbuda=AG|anguilla=AI|albania=AL|armenia=AM|angola=AO|antarctica=AQ|
        argentina=AR|american samoa=AS|austria=AT|australia=AU|aruba=AW|åland islands=AX|
        azerbaijan=AZ|bosnia & herzegovina=BA|barbados=BB|bangladesh=BD|belgium=BE|
        burkina faso=BF|bulgaria=BG|bahrain=BH|burundi=BI|benin=BJ|st. barthélemy=BL|bermuda=BM|
        brunei=BN|bolivia=BO|caribbean netherlands=BQ|brazil=BR|bahamas=BS|bhutan=BT|
        bouvet island=BV|botswana=BW|belarus=BY|belize=BZ|canada=CA|cocos (keeling) islands=CC|
        congo - kinshasa=CD|central african republic=CF|congo - brazzaville=CG|switzerland=CH|
        côte d’ivoire=CI|cook islands=CK|chile=CL|cameroon=CM|china=CN|colombia=CO|
        clipperton island=CP|sark=CQ|costa rica=CR|cuba=CU|cape verde=CV|curaçao=CW|
        christmas island=CX|cyprus=CY|czechia=CZ|germany=DE|diego garcia=DG|djibouti=DJ|
        denmark=DK|dominica=DM|dominican republic=DO|algeria=DZ|ceuta & melilla=EA|ecuador=EC|
        estonia=EE|egypt=EG|western sahara=EH|eritrea=ER|spain=ES|ethiopia=ET|european union=EU|
        eurozone=EZ|finland=FI|fiji=FJ|falkland islands=FK|micronesia=FM|faroe islands=FO|
        france=FR|gabon=GA|united kingdom=GB|grenada=GD|georgia=GE|french guiana=GF|guernsey=GG|
        ghana=GH|gibraltar=GI|greenland=GL|gambia=GM|guinea=GN|guadeloupe=GP|equatorial guinea=GQ|
        greece=GR|south georgia & south sandwich islands=GS|guatemala=GT|guam=GU|guinea-bissau=GW|
        guyana=GY|hong kong sar china=HK|heard & mcdonald islands=HM|honduras=HN|croatia=HR|
        haiti=HT|hungary=HU|canary islands=IC|indonesia=ID|ireland=IE|israel=IL|isle of man=IM|
        india=IN|british indian ocean territory=IO|iraq=IQ|iran=IR|iceland=IS|italy=IT|jersey=JE|
        jamaica=JM|jordan=JO|japan=JP|kenya=KE|kyrgyzstan=KG|cambodia=KH|kiribati=KI|comoros=KM|
        st. kitts & nevis=KN|north korea=KP|south korea=KR|kuwait=KW|cayman islands=KY|
        kazakhstan=KZ|laos=LA|lebanon=LB|st. lucia=LC|liechtenstein=LI|sri lanka=LK|liberia=LR|
        lesotho=LS|lithuania=LT|luxembourg=LU|latvia=LV|libya=LY|morocco=MA|monaco=MC|moldova=MD|
        montenegro=ME|st. martin=MF|madagascar=MG|marshall islands=MH|north macedonia=MK|mali=ML|
        myanmar (burma)=MM|mongolia=MN|macao sar china=MO|northern mariana islands=MP|
        martinique=MQ|mauritania=MR|montserrat=MS|malta=MT|mauritius=MU|maldives=MV|malawi=MW|
        mexico=MX|malaysia=MY|mozambique=MZ|namibia=NA|new caledonia=NC|niger=NE|
        norfolk island=NF|nigeria=NG|nicaragua=NI|netherlands=NL|norway=NO|nepal=NP|nauru=NR|
        niue=NU|new zealand=NZ|oman=OM|panama=PA|peru=PE|french polynesia=PF|papua new guinea=PG|
        philippines=PH|pakistan=PK|poland=PL|st. pierre & miquelon=PM|pitcairn islands=PN|
        puerto rico=PR|palestinian territories=PS|portugal=PT|palau=PW|paraguay=PY|qatar=QA|
        outlying oceania=QO|réunion=RE|romania=RO|serbia=RS|russia=RU|rwanda=RW|saudi arabia=SA|
        solomon islands=SB|seychelles=SC|sudan=SD|sweden=SE|singapore=SG|st. helena=SH|
        slovenia=SI|svalbard & jan mayen=SJ|slovakia=SK|sierra leone=SL|san marino=SM|senegal=SN|
        somalia=SO|suriname=SR|south sudan=SS|são tomé & príncipe=ST|el salvador=SV|
        sint maarten=SX|syria=SY|eswatini=SZ|tristan da cunha=TA|turks & caicos islands=TC|
        chad=TD|french southern territories=TF|togo=TG|thailand=TH|tajikistan=TJ|tokelau=TK|
        timor-leste=TL|turkmenistan=TM|tunisia=TN|tonga=TO|türkiye=TR|trinidad & tobago=TT|
        tuvalu=TV|taiwan=TW|tanzania=TZ|ukraine=UA|uganda=UG|u.s. outlying islands=UM|
        united nations=UN|united states=US|uruguay=UY|uzbekistan=UZ|vatican city=VA|
        st. vincent & grenadines=VC|venezuela=VE|british virgin islands=VG|u.s. virgin islands=VI|
        vietnam=VN|vanuatu=VU|wallis & futuna=WF|samoa=WS|pseudo-accents=XA|pseudo-bidi=XB|
        kosovo=XK|yemen=YE|mayotte=YT|south africa=ZA|zambia=ZM|zimbabwe=ZW|unknown region=ZZ
        """.replacingOccurrences(of: "\n", with: "")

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
