import Foundation
import FirebaseFirestore
import FirebaseFunctions

// ⛔ PUBLIC GROUPS — 2026-10-19 groups v2 (owner: "go do like" the reference app). A group an admin
// makes Public takes an @name in the SAME namespace as people (usernames/{name}, kind 'group'), so
// it can be found in global search and opened from fariin.com/<name>. Every write goes through the
// server: the group document's `isPublic` / `username` / `usernameLower` are refused to every client
// by firestore.rules, and the name and the group move together in one transaction there.
//
//   checkGroupUsername / setGroupUsername   functions-username (the one username service)
//   searchUsernames { groupsOnly: true }    the group half of global search, its own rate budget
//   resolveUsername { groups: true }        a bare fariin.com/<name> link: a person or a group
//   publicGroupPreview / joinPublicGroup    functions-groups, the join page
//
// MESSAGES BEFORE JOINING (owner 2026-10-21): an outsider reads a public group's messages in the
// real chat screen when firestore.rules allow it (public, `e2ee == false`, history not hidden, not
// ended, not banned). `canPeek` asks; the group document itself stays members-only, so the header
// comes from `publicGroupPreview`. See PublicGroupSheet.

/// One public group from global search. Only what the join page shows anybody.
struct PublicGroupHit: Identifiable, Equatable {
    let cid: String
    let handle: String
    let title: String
    let photoUrl: String?
    let memberCount: Int
    let isMember: Bool
    /// The panel's badge, from the server (older servers send none: false).
    var verified: Bool = false
    /// A channel (2026-10-28): the count is its followers.
    var isChannel = false
    /// Fariin's Scam / Fake label ("scam" / "fake", else empty), drawn in place of the tick as in
    /// every other list. Older servers send none.
    var label = ""
    var id: String { cid }

    /// "@name · 12 members", the search row's second line.
    /// A Recent row is rebuilt from what was saved, which has no count: the warmed preview's count
    /// then, and no "0 members" when neither knows (owner 2026-10-23).
    @MainActor var subtitle: String {
        let n = memberCount > 0 ? memberCount : (GroupDirectory.cachedPreview(name: nil, cid: cid)?.memberCount ?? 0)
        let line = isChannel ? GroupDirectory.followersLine(n) : GroupDirectory.membersLine(n)
        return n > 0 ? "@\(handle) · \(line)" : "@\(handle)"
    }

    init?(_ row: [String: Any]) {
        guard (row["kind"] as? String) == "group",
              let cid = row["cid"] as? String, GroupDirectory.safeId(cid),
              let handle = row["handle"] as? String, !handle.isEmpty else { return nil }
        self.cid = cid
        self.handle = handle
        let t = (row["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        self.title = t.isEmpty ? "Group" : t
        let p = row["photoUrl"] as? String ?? ""
        self.photoUrl = p.isEmpty ? nil : p
        self.memberCount = (row["memberCount"] as? NSNumber)?.intValue ?? 0
        self.isMember = row["isMember"] as? Bool ?? false
        self.verified = row["verified"] as? Bool ?? false
        self.isChannel = row["channel"] as? Bool ?? false
        let l = (row["label"] as? String ?? "").lowercased()
        self.label = (l == "scam" || l == "fake") ? l : ""
    }
}

/// What `publicGroupPreview` says about a public group.
struct PublicGroupPreview: Equatable {
    let cid: String
    var username: String
    var title: String
    var photoUrl: String?
    var description: String
    var memberCount: Int
    /// A channel's followers alone (its admins are the rest of `memberCount`), from the server.
    var followerCount: Int = 0
    var isMember: Bool
    var needsApproval: Bool
    var requested: Bool
    /// The panel's badge, without a Scam / Fake label (the server's preview carries both).
    var verified: Bool
    /// Fariin's Scam / Fake label ("scam", "fake" or ""), shown by the name (owner 2026-10-28).
    var label: String
    /// Who is in it, for a visitor's view of the group page (owner, admins, then the rest; at most
    /// 100, from `publicGroupPreview`). Empty from an older server.
    var members: [PublicGroupMember]
    /// A channel (2026-10-28): `memberCount` is its followers, `isMember` means following, and the
    /// button says Follow.
    var isChannel = false
    /// When the channel was made (ms), for "Created …" on a stranger's channel page; 0 = unknown.
    var createdAt: Double = 0
    /// A channel's own switches a visitor's menu needs (2026-11-29: visitors long-press and react).
    /// The visitor may not read the channel document, so they come with the preview. Quotes: nil =
    /// not sent (an older server), the apps' default then. Reactions: nil mode = not sent ("all").
    var quotesOff: Bool? = nil
    var reactMode: String? = nil
    var reactList: [String] = []
    /// Disable Sharing: no Forward/Quote/Share, no Copy/Save. False when an older server sends none.
    var noForwarding = false
    var noSaving = false
    /// The group's shared wallpaper as members read it (`wallpaper` on the group document), so a
    /// visitor's page draws it too (owner 2026-11-30). nil = an older server sent nothing (leave the
    /// page as it was); "" = the group has none.
    var wallpaper: String? = nil

    init?(_ data: [String: Any]) {
        guard let cid = data["cid"] as? String, GroupDirectory.safeId(cid) else { return nil }
        self.cid = cid
        self.username = data["username"] as? String ?? ""
        let t = (data["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        self.title = t.isEmpty ? "Group" : t
        let p = data["photoUrl"] as? String ?? ""
        self.photoUrl = p.isEmpty ? nil : p
        self.description = (data["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.memberCount = (data["memberCount"] as? NSNumber)?.intValue ?? 0
        self.followerCount = (data["followerCount"] as? NSNumber)?.intValue ?? 0
        self.isMember = data["isMember"] as? Bool ?? false
        self.needsApproval = data["needsApproval"] as? Bool ?? false
        self.requested = data["requested"] as? Bool ?? false
        let label = data["label"] as? String ?? ""
        self.label = ["scam", "fake"].contains(label) ? label : ""
        self.verified = (data["verified"] as? Bool ?? false) && label.isEmpty
        self.members = (data["members"] as? [[String: Any]] ?? []).compactMap(PublicGroupMember.init)
        self.isChannel = data["channel"] as? Bool ?? false
        if self.isChannel { KnownChannels.note(cid) }
        self.createdAt = SafeNum.double(data["createdAt"], in: 0...SafeDate.maxMs) ?? 0   // finite, or Timestamp throws
        self.quotesOff = data["quotesOff"] as? Bool
        if let rs = data["reactSet"] as? [String: Any] {
            self.reactMode = (rs["mode"] as? String).flatMap { ["all", "some", "off"].contains($0) ? $0 : nil } ?? "all"
            self.reactList = (rs["list"] as? [String]) ?? []
        }
        self.noForwarding = data["noForwarding"] as? Bool ?? false
        self.noSaving = data["noSaving"] as? Bool ?? false
        self.wallpaper = data["wallpaper"] as? String
    }
}

/// One member as a visitor sees them on a public group's page.
struct PublicGroupMember: Equatable, Identifiable {
    let uid: String
    let name: String
    let photoUrl: String?
    let role: String   // "owner" | "admin" | "member"
    var id: String { uid }

    init?(_ d: [String: Any]) {
        guard let uid = d["uid"] as? String, !uid.isEmpty else { return nil }
        self.uid = uid
        let n = (d["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        self.name = n.isEmpty ? "Member" : n
        let p = d["photoUrl"] as? String ?? ""
        self.photoUrl = p.isEmpty ? nil : p
        self.role = d["role"] as? String ?? "member"
    }
}

// Loading audit 2026-11-17: the same keys `init?(_:)` reads, for `GroupDirectory.PreviewDisk`.
extension PublicGroupPreview {
    var diskRow: [String: Any] {
        var d: [String: Any] = [
            "cid": cid, "username": username, "title": title, "description": description,
            "memberCount": memberCount, "followerCount": followerCount, "isMember": isMember,
            "needsApproval": needsApproval, "requested": requested, "verified": verified,
            "label": label, "channel": isChannel, "createdAt": createdAt,
            "members": members.map { m -> [String: Any] in
                var r: [String: Any] = ["uid": m.uid, "name": m.name, "role": m.role]
                if let ph = m.photoUrl { r["photoUrl"] = ph }
                return r
            },
        ]
        if let photoUrl { d["photoUrl"] = photoUrl }
        if let quotesOff { d["quotesOff"] = quotesOff }
        if let reactMode { d["reactSet"] = ["mode": reactMode, "list": reactList] as [String: Any] }
        if noForwarding { d["noForwarding"] = true }
        if noSaving { d["noSaving"] = true }
        return d
    }
}

/// The line under the Public Link field while a name is typed.
enum GroupNameCheck: Equatable {
    case idle, checking, available, taken, tooShort
    case invalid(String)
    case failed

    var text: String {
        switch self {
        case .idle: return ""
        case .checking: return "Checking…"
        case .available: return "This link is free to use."
        case .taken: return "Another group or person already has this link."
        case .tooShort: return "A link needs at least \(GroupDirectory.nameMin) characters."
        case .invalid(let why): return why
        case .failed: return "Couldn't check right now. Try again."
        }
    }
}

@MainActor enum GroupDirectory {
    nonisolated static let nameMin = 5
    nonisolated static let nameMax = 30
    private static var fns: Functions { Functions.functions(region: "me-central1") }

    /// One path segment, safe as a Firestore document id (the same test as KulanApp.safeSegment,
    /// callable off the main actor for the parsers above).
    nonisolated static func safeId(_ v: String) -> Bool {
        !v.isEmpty && !v.contains("/") && v != "." && v != ".."
            && !(v.hasPrefix("__") && v.hasSuffix("__")) && v.count <= 128
    }

    nonisolated static func membersLine(_ n: Int) -> String { "\(n) \(n == 1 ? "member" : "members")" }
    /// Short from 10,000 up, as the big apps write it (owner 2026-11-01: "2400000 followers"):
    /// 9,999 stays whole, then 12K, 128K, 2.4M.
    nonisolated static func followersLine(_ n: Int) -> String { "\(shortCount(n)) \(n == 1 ? "follower" : "followers")" }
    nonisolated static func shortCount(_ n: Int) -> String {
        func cut(_ v: Double, _ unit: String) -> String {
            let s = v < 10 ? String(format: "%.1f", (v * 10).rounded(.down) / 10) : String(Int(v))
            return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + unit
        }
        if n >= 1_000_000 { return cut(Double(n) / 1_000_000, "M") }
        if n >= 10_000 { return cut(Double(n) / 1_000, "K") }
        return "\(n)"
    }
    /// A link card's line is a channel's when it is exactly `followersLine` ("1 follower",
    /// "1.2K followers"), owner 2026-10-29 review fix. The cards used `contains("follower")`, which
    /// also caught any group or person card whose text mentions followers. The stored preview
    /// carries no channel flag, so this is the test for cards already sent.
    nonisolated static func isChannelLine(_ line: String) -> Bool {
        line.range(of: #"^[0-9][0-9.,KMB]* followers?$"#, options: .regularExpression) != nil
    }

    /// The public link of a group with this @name.
    static func link(_ name: String) -> String {
        "\(KulanApp.linkHost)/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name)"
    }

    /// The shape rules the phone can judge without asking (the server judges all of them again).
    nonisolated static func localProblem(_ name: String) -> GroupNameCheck? {
        if name.isEmpty { return .idle }
        if name.range(of: "^[A-Za-z0-9_]+$", options: .regularExpression) == nil {
            return .invalid("Use only letters, numbers and _.")
        }
        if name.count < nameMin { return .tooShort }
        if name.count > nameMax { return .invalid("A link can have at most \(nameMax) characters.") }
        if name.first == "_" || name.last == "_" { return .invalid("A link can't start or end with _.") }
        if name.first?.isLetter != true { return .invalid("A link must start with a letter.") }
        return nil
    }

    // MARK: - The group's own name (admins with change-info)

    /// Opening the Type page wakes the check and the save on the server (owner 2026-10-30:
    /// "Checking..." and Save sat for seconds while a step nobody had used lately woke up).
    /// At most once a minute; the answer is not needed.
    private static var lastWarm: Date?
    static func warmLink() {
        if let t = lastWarm, Date().timeIntervalSince(t) < 60 { return }
        lastWarm = Date()
        fns.httpsCallable("checkGroupUsername").call(["warm": true]) { _, _ in }
        fns.httpsCallable("setGroupUsername").call(["warm": true]) { _, _ in }
    }

    static func check(cid: String, name: String) async -> GroupNameCheck {
        if let p = localProblem(name) { return p }
        do {
            let res = try await fns.httpsCallable("checkGroupUsername").call(["cid": cid, "username": name])
            let d = res.data as? [String: Any] ?? [:]
            if d["available"] as? Bool == true { return .available }
            switch d["code"] as? String {
            case "USERNAME_TAKEN": return .taken
            case "USERNAME_RESERVED": return .invalid(lockedText)
            default: return .invalid(groupWords(d["reason"] as? String) ?? "This link can't be used.")
            }
        } catch {
            return .failed
        }
    }

    /// Make the group public under `name`, or private with "". Throws the server's own words.
    static func setName(cid: String, name: String) async throws {
        do {
            _ = try await fns.httpsCallable("setGroupUsername").call(["cid": cid, "username": name])
        } catch {
            let ns = error as NSError
            if ns.domain == FunctionsErrorDomain {
                // The literal "details" (the SDK constant's value), as ChatPin.lockDeadline does.
                let code = (ns.userInfo["details"] as? [String: Any])?["code"] as? String
                if code == "USERNAME_TAKEN" { throw Failure("Another group or person already has this link.") }
                if code == "USERNAME_RESERVED" { throw Failure(lockedText) }
                throw Failure(groupWords(ns.localizedDescription) ?? "Couldn't save the link. Try again.")
            }
            throw Failure(NetworkState.shared.isOnline ? "Couldn't save the link. Try again."
                                                       : "No internet connection. Try again.")
        }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    /// The name rules' sentences speak of "Usernames"; on a group's page it is the link.
    /// ⛔ A LOCKED NAME, WORD FOR WORD (owner 2026-11-12, his screenshot of "That link is reserved."
    /// on a channel's link): "Sorry, this username is invalid." here too, not "reserved" and not
    /// swapped to "link". The server sends the same sentence (RESERVED_TEXT) for every locked name.
    static let lockedText = "Sorry, this username is invalid."

    private static func groupWords(_ s: String?) -> String? {
        guard let s, !s.isEmpty, s != "taken" else { return nil }
        if s == lockedText { return s }
        return s.replacingOccurrences(of: "Usernames", with: "Links")
            .replacingOccurrences(of: "username", with: "link")
    }

    // MARK: - Search

    /// The public groups whose @name starts with `query` (3 characters and up, like people).
    static func search(_ raw: String) async -> [PublicGroupHit] {
        var q = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if q.hasPrefix("@") { q.removeFirst() }
        guard q.count >= 3, q.count <= nameMax,
              q.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil else { return [] }
        let callable = fns.httpsCallable("searchUsernames")
        callable.timeoutInterval = 8
        guard let res = try? await callable.call(["query": q, "groupsOnly": true]),
              let rows = (res.data as? [String: Any])?["results"] as? [[String: Any]] else { return [] }
        return rows.compactMap(PublicGroupHit.init)
    }

    // MARK: - A bare fariin.com/<name> link

    enum Resolved { case group(String), person, none }

    static func resolve(_ name: String) async -> Resolved {
        guard KulanApp.safeSegment(name) else { return .none }
        if let cid = await MainActor.run(body: { cachedCid(name: name) }) { return .group(cid) }
        guard let res = try? await fns.httpsCallable("resolveUsername").call(["username": name, "groups": true]),
              let d = res.data as? [String: Any], d["found"] as? Bool == true else { return .none }
        if (d["kind"] as? String) == "group", let cid = d["cid"] as? String, KulanApp.safeSegment(cid) {
            await MainActor.run { nameToCid[name.lowercased()] = cid }
            return .group(cid)
        }
        return .person
    }

    /// A group's @name already looked up (by `resolve` or a preview), so a link opens with no call.
    @MainActor private static var nameToCid: [String: String] = [:]
    @MainActor static func cachedCid(name: String) -> String? {
        let n = name.lowercased()
        return nameToCid[n] ?? previews["n:" + n]?.cid
    }

    /// ⛔ A NAME LINK'S CARD LOOKS ITS GROUP UP WHEN IT IS DRAWN (owner 2026-10-23: "View Group"
    /// waited a long time: two server calls one after the other, the name, then the group, both
    /// after the tap). The tap then has nothing left to ask; the card also shows today's count.
    @MainActor private static var naming = Set<String>()
    @MainActor static func prewarm(name: String) {
        let n = name.lowercased()
        if let cid = cachedCid(name: n) {
            warm(cid: cid)
            refreshCard(name: n, cid: cid)
            return
        }
        // A name already known dead is asked again only after `cardTrust` (2026-11-06).
        if let at = deadNames[n], Date().timeIntervalSince(at) < cardTrust { return }
        guard naming.insert(n).inserted else { return }
        Task {
            switch await resolve(n) {
            case .group(let cid):
                if deadNames.removeValue(forKey: n) != nil { LiveGroupCard.noteChanged() }
                warm(cid: cid)
            case .person, .none:
                // `resolve` also says none when offline, so the page lookup decides: only the
                // server's refusal marks the card "This link is no longer valid".
                if case .refused = await preview(name: n, cid: nil) {
                    if deadNames[n] == nil { LiveGroupCard.noteChanged() }
                    deadNames[n] = Date()
                }
            }
            _ = naming.remove(n)
        }
    }

    // MARK: - A name link's card, kept current (2026-11-06)

    /// How long a card trusts what it has before it asks again: the same two minutes as
    /// `GroupLinkDoor`, at most one ask every 30 s per name, so scrolling costs nothing.
    private static let cardTrust: TimeInterval = 120
    @MainActor private static var deadNames: [String: Date] = [:]
    @MainActor private static var previewAt: [String: Date] = [:]
    @MainActor private static var cardAskedAt: [String: Date] = [:]

    /// The server said no group has this public name any more (renamed, made private, deleted).
    @MainActor static func nameIsDead(_ name: String) -> Bool {
        deadNames[name.lowercased()] != nil
    }

    /// A card for a name already looked up: asks again once the answer is older than `cardTrust`.
    /// If the group no longer carries this name, the name is forgotten and resolved afresh.
    @MainActor private static func refreshCard(name n: String, cid: String) {
        if let at = previewAt[cid], Date().timeIntervalSince(at) < cardTrust { return }
        if let at = cardAskedAt[n], Date().timeIntervalSince(at) < 30 { return }
        cardAskedAt[n] = Date()
        Task {
            let out = await preview(name: nil, cid: cid)
            let moved: Bool
            switch out {
            case .found(let p): moved = p.username.lowercased() != n
            case .refused: moved = true
            case .failed: moved = false
            }
            if moved {
                nameToCid[n] = nil
                previews["n:" + n] = nil
                cardAskedAt[n] = nil
                LiveGroupCard.noteChanged()
                prewarm(name: n)   // resolves the name again; a dead one is marked by its refusal
            }
        }
    }

    // MARK: - The join page

    enum PreviewOutcome {
        case found(PublicGroupPreview)
        case refused(String)
        case failed(String)
    }

    // ⛔ OPEN AT ONCE, AS THE REFERENCE APP DOES — owner 2026-10-21: tapping a group in search showed
    // a spinner page while two server calls ran one after the other. Their search row already holds
    // the peer, so the chat opens on what is known and fills in behind. Ours: every answer is kept
    // (by cid and by @name), search warms the first few public hits, and the page asks both
    // questions at once.
    @MainActor private static var previews: [String: PublicGroupPreview] {
        get { PreviewDisk.syncAccount(&previewStore); return previewStore }
        set { previewStore = newValue }
    }
    @MainActor private static var previewStore: [String: PublicGroupPreview] = [:]
    @MainActor private static var peeks: [String: Bool] = [:]

    /// Loading audit 2026-11-17: the kept previews also live in a small per-account file in Caches,
    /// so a cold launch opens a public page from what it saw last (no skeleton) and asks behind.
    /// The newest `PreviewDisk.cap` only. Wiped by `SessionWipe` (every account's files).
    @MainActor enum PreviewDisk {
        static let cap = 200
        private static var memoryFor = ""
        private static var saveTask: Task<Void, Never>?
        private static var uid: String { AuthService.shared.uid ?? "" }

        private static func file(_ uid: String) -> URL? {
            guard !uid.isEmpty, let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            else { return nil }
            return dir.appendingPathComponent("groupprev-\(uid).json")
        }

        /// Memory belongs to the signed-in account; the first ask after launch (or a switch) reads its file.
        static func syncAccount(_ store: inout [String: PublicGroupPreview]) {
            let now = uid
            guard now != memoryFor else { return }
            memoryFor = now
            store = [:]
            guard let u = file(now), let d = try? Data(contentsOf: u),
                  let rows = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else { return }
            for row in rows {
                guard let p = PublicGroupPreview(row) else { continue }
                store["c:" + p.cid] = p
                if !p.username.isEmpty { store["n:" + p.username.lowercased()] = p }
            }
        }

        /// Written a moment after the last change, off the main thread.
        static func scheduleSave(_ store: [String: PublicGroupPreview], newest at: [String: Date]) {
            let owner = uid
            guard let u = file(owner) else { return }
            saveTask?.cancel()
            saveTask = Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, memoryFor == owner else { return }
                let rows: [[String: Any]] = store.filter { $0.key.hasPrefix("c:") }.map(\.value)
                    .sorted { (at[$0.cid] ?? .distantPast) > (at[$1.cid] ?? .distantPast) }
                    .prefix(cap).map { $0.diskRow }
                guard let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
                Task.detached(priority: .utility) { try? data.write(to: u, options: .atomic) }
            }
        }

        /// Sign-out / account deletion: memory and every account's files.
        static func wipe() {
            saveTask?.cancel(); saveTask = nil
            memoryFor = ""
            GroupDirectory.previewStore = [:]
            let fm = FileManager.default
            if let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first,
               let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for f in files where f.lastPathComponent.hasPrefix("groupprev-") { try? fm.removeItem(at: f) }
            }
        }
    }

    @MainActor static func cachedPreview(name: String?, cid: String?) -> PublicGroupPreview? {
        if let cid, let p = previews["c:" + cid] { return p }
        if let name, let p = previews["n:" + name.lowercased()] { return p }
        return nil
    }
    @MainActor static func cachedPeek(_ cid: String) -> Bool? { peeks[cid] }

    @MainActor fileprivate static func remember(_ p: PublicGroupPreview) {
        // A name card on screen redraws when its name, photo or count moved (`LiveGroupCard`).
        let old = previews["c:" + p.cid]
        if old?.title != p.title || old?.photoUrl != p.photoUrl || old?.memberCount != p.memberCount
            || old?.followerCount != p.followerCount || old?.isMember != p.isMember {
            LiveGroupCard.noteChanged()
        }
        previewAt[p.cid] = Date()
        goneCids[p.cid] = nil   // public again
        if !p.username.isEmpty, deadNames.removeValue(forKey: p.username.lowercased()) != nil {
            LiveGroupCard.noteChanged()
        }
        previews["c:" + p.cid] = p
        if p.isChannel { ChannelCountBias.noteKnown(p.cid, followers: p.followerCount) }
        if !p.username.isEmpty { previews["n:" + p.username.lowercased()] = p }
        PreviewDisk.scheduleSave(previewStore, newest: previewAt)
    }

    /// After I leave (owner 2026-10-25: "when I leave I can't join again"): the kept preview still
    /// said member, so search and the @name link opened the chat I had left instead of the Join page.
    /// Forgotten here; the next look asks the server, which answers not a member.
    @MainActor static func noteLeft(cid: String) {
        if let p = previews["c:" + cid], !p.username.isEmpty { previews["n:" + p.username.lowercased()] = nil }
        previews["c:" + cid] = nil
        peeks[cid] = nil
        PreviewDisk.scheduleSave(previewStore, newest: previewAt)
    }

    // MARK: - Gone: made private or deleted (owner 2026-12-03, build 1304)

    /// ⛔ A GROUP THAT IS NOT PUBLIC ANY MORE LEAVES SEARCH (owner 2026-12-03: "private groups can
    /// search, fix"). His Recent kept "Waraa @waraa00", a channel the panel had deleted: Recent is
    /// drawn from what was saved when it was tapped, the kept preview made `warm` skip the server, and
    /// the tap ended on "This group is not public." with nothing else on the page. Now the server's
    /// not-found for a group (deleted, made private, its @name dropped) marks it gone here: its kept
    /// preview and peek are forgotten, its Recent row goes (`RecentSearches.forgetPublicGroup`), and
    /// search and Similar Channels skip it. A later preview that finds it public again clears it.
    @MainActor private static var goneCids: [String: Date] = [:]

    /// The server said this group is not public (or does not exist) to me, and nothing said otherwise since.
    /// For ten minutes: a group made public again is listed by the server's next search after that
    /// even if nothing here asked for its preview (any preview that finds it clears it sooner).
    @MainActor static func isGone(cid: String?, name: String? = nil) -> Bool {
        if let cid, let at = goneCids[cid] {
            if Date().timeIntervalSince(at) < recheckEvery { return true }
            goneCids[cid] = nil
        }
        if let name, !name.isEmpty, cid == nil, nameIsDead(name) { return true }
        return false
    }

    /// The words of the page a gone group's tap lands on (owner 2026-12-03): what happened, plainly,
    /// for a group and a channel alike. The server's own "This group is not public." said neither.
    nonisolated static let goneText = "This group or channel is private now, or it was deleted."

    /// The server said this @name leads to no public group. Only the NAME is known dead: the group
    /// it pointed at may just have taken another one, so its id is returned for its own question.
    @MainActor fileprivate static func noteDeadName(_ name: String?) -> String? {
        guard let n = name?.lowercased(), !n.isEmpty else { return nil }
        let known = nameToCid[n] ?? previews["n:" + n]?.cid
        nameToCid[n] = nil
        previews["n:" + n] = nil
        if deadNames[n] == nil { deadNames[n] = Date() }
        LiveGroupCard.noteChanged()
        return known
    }

    /// The server said the group with this id is not public (asked by its id alone).
    @MainActor fileprivate static func noteGone(cid: String?) {
        guard let cid = cid, safeId(cid) else { LiveGroupCard.noteChanged(); return }
        goneCids[cid] = Date()
        if let p = previews["c:" + cid], !p.username.isEmpty { previews["n:" + p.username.lowercased()] = nil }
        previews["c:" + cid] = nil
        previewAt[cid] = nil
        peeks[cid] = nil
        PreviewDisk.scheduleSave(previewStore, newest: previewAt)
        LiveGroupCard.noteChanged()
        // A group I am still in (or a channel I follow) is drawn from the chat itself: its Recent
        // row stays. Before the chat list's first answer nothing is known, so nothing is dropped.
        let repo = ConversationsRepository.shared
        if repo.hasLoaded, !repo.conversations.contains(where: { $0.id == cid }) {
            RecentSearches.shared.forgetPublicGroup(cid: cid)
        }
    }

    /// ⛔ RECENT ASKS AGAIN (2026-12-03). A Recent public group is drawn from what was saved and its
    /// kept preview can be days old (it lives on disk), so `warm` alone never learns that it went
    /// private or was deleted. Drawn Recent rows ask the server here, at most once every ten
    /// minutes per group; a not-found answer removes the row (`noteGone`).
    @MainActor private static var recheckedAt: [String: Date] = [:]
    private static let recheckEvery: TimeInterval = 10 * 60
    @MainActor static func recheck(cid: String) {
        guard safeId(cid), goneCids[cid] == nil else { return }
        if let at = previewAt[cid], Date().timeIntervalSince(at) < recheckEvery { return }
        if let at = recheckedAt[cid], Date().timeIntervalSince(at) < recheckEvery { return }
        recheckedAt[cid] = Date()
        Task { _ = await preview(name: nil, cid: cid) }
    }

    /// Fetched ahead (search results, Recent), so a tap opens with nothing left to wait for.
    @MainActor private static var warming = Set<String>()
    @MainActor static func warm(cid: String) {
        // Skipped only when BOTH answers are kept: a peek lost to the network was never asked again,
        // so a tap missed the first-frame chat (review 2026-10-23).
        guard previews["c:" + cid] == nil || peeks[cid] == nil, warming.insert(cid).inserted else { return }
        Task {
            async let a = preview(name: nil, cid: cid)
            async let b = canPeek(cid: cid)
            _ = await (a, b)
            await MainActor.run { _ = warming.remove(cid) }
        }
    }

    /// By @name (a link) or by cid (a search row).
    static func preview(name: String?, cid: String?) async -> PreviewOutcome {
        var args: [String: Any] = [:]
        if let name, !name.isEmpty { args["username"] = name }
        if let cid, KulanApp.safeSegment(cid) { args["cid"] = cid }
        guard !args.isEmpty else { return .refused("This is private now. Ask one of its admins for an invite link.") }
        do {
            // 8 s like the other directory calls (2026-11-17 audit: the default ~70 s held the skeleton).
            let callable = fns.httpsCallable("publicGroupPreview")
            callable.timeoutInterval = 8
            let res = try await callable.call(args)
            guard let p = PublicGroupPreview(res.data as? [String: Any] ?? [:]) else {
                return .refused("This is private now. Ask one of its admins for an invite link.")
            }
            await MainActor.run { remember(p) }
            return .found(p)
        } catch {
            let ns = error as NSError
            // Not found = not public to anybody now (deleted, made private, @name dropped): gone,
            // in the app's own words (see `noteGone`). Permission denied (banned, closed by
            // Fariin) keeps the server's words and the group.
            if ns.domain == FunctionsErrorDomain, ns.code == FunctionsErrorCode.notFound.rawValue {
                // The server reads the @name first and ignores the id when both are sent, so a
                // not-found then may only mean the group changed its @name (a Recent row saved
                // before the rename): asked again by the id before anything is called gone.
                let asked = args["cid"] as? String
                let known = await MainActor.run { noteDeadName(name) }
                if let asked, args["username"] != nil { return await preview(name: nil, cid: asked) }
                if asked == nil {
                    // A link by @name: the name is dead (the page says so); the group behind it is
                    // asked by its id in the background, throttled, and only that answer marks it gone.
                    if let known { await MainActor.run { recheck(cid: known) } }
                    return .refused(goneText)
                }
                await MainActor.run { noteGone(cid: asked) }
                return .refused(goneText)
            }
            if ns.domain == FunctionsErrorDomain, ns.code == FunctionsErrorCode.permissionDenied.rawValue {
                return .refused(ns.localizedDescription)
            }
            return .failed(NetworkState.shared.isOnline ? "Couldn't connect. Check your connection and try again." : "No internet connection. Try again.")
        }
    }

    /// May this phone read the group's messages from outside? One message asked of the server; any
    /// refusal or failure means no (an old encrypted group, history hidden from newcomers, ended,
    /// banned, rules not deployed yet, offline), and the join page shows as before. Never routed to
    /// SessionRecovery: a refusal here is an answer, not a broken session. owner 2026-10-21.
    static func canPeek(cid: String) async -> Bool { await peekAnswer(cid: cid) ?? false }

    /// The same question, with "no answer" kept apart from "no": nil when the server was not reached
    /// (offline, a cold launch's first seconds) or no account was signed in yet. Only a refusal to the
    /// account still signed in is kept as a no (owner 2026-11-21: VE3 opened locked after a relaunch,
    /// and the locked page never asked again).
    static func peekAnswer(cid: String) async -> Bool? {
        guard KulanApp.safeSegment(cid) else { return false }
        guard let uid = AuthService.shared.uid, !uid.isEmpty else { return nil }
        do {
            _ = try await HistoryCut.bound(FirestoreHub.db.collection("conversations").document(cid).collection("messages")
                .order(by: "createdAt", descending: true), cid: cid).limit(to: 1)
                .getDocuments(source: .server)
            await MainActor.run { peeks[cid] = true }
            return true
        } catch {
            let ns = error as NSError
            DiagLog.add("PEEK# \(cid.prefix(8)) err=\(ns.code) online=\(NetworkState.shared.isOnline)")
            guard ns.code == FirestoreErrorCode.permissionDenied.rawValue,
                  AuthService.shared.uid == uid else { return nil }
            await MainActor.run { peeks[cid] = false }
            return false
        }
    }

    /// One public group in Explore's Groups tab (owner 2026-11-10, server `discoverGroups`).
    struct Discovered: Identifiable, Equatable, Codable {
        let cid: String
        let handle: String
        let title: String
        let photoUrl: String?
        let memberCount: Int
        let verified: Bool
        let label: String
        var id: String { cid }
    }

    /// The biggest public groups that pass the owner's panel settings, pinned first.
    static func discover() async throws -> [Discovered] {
        let r = try await fns.httpsCallable("discoverGroups").call([:] as [String: Any])
        let rows = (r.data as? [String: Any])?["groups"] as? [[String: Any]] ?? []
        return rows.compactMap { d in
            guard let cid = d["cid"] as? String, safeId(cid) else { return nil }
            let photo = d["photoUrl"] as? String ?? ""
            return Discovered(cid: cid, handle: d["handle"] as? String ?? "", title: d["title"] as? String ?? "Group",
                              photoUrl: photo.isEmpty ? nil : photo,
                              memberCount: (d["memberCount"] as? NSNumber)?.intValue ?? 0,
                              verified: d["verified"] as? Bool ?? false, label: d["label"] as? String ?? "")
        }
    }

    enum JoinResult { case joined, requested, already }

    static func join(cid: String) async throws -> JoinResult {
        do {
            // 20s, not the default 70: a join that hangs must give the bar back with a message
            // (owner 2026-10-23, "Joining…" stuck).
            let callable = fns.httpsCallable("joinPublicGroup")
            callable.timeoutInterval = 20
            let res = try await callable.call(["cid": cid])
            // A channel joined this way is followed: its count from the server's answer (2026-10-30).
            if let d = res.data as? [String: Any], d["channel"] as? Bool == true {
                await ChannelService.adoptServerCount(cid, r: d)
            }
            switch (res.data as? [String: Any])?["status"] as? String {
            case "requested": return .requested
            case "already": return .already
            default: return .joined
            }
        } catch {
            let ns = error as NSError
            if ns.domain == FunctionsErrorDomain { throw Failure(ns.localizedDescription) }
            throw Failure(NetworkState.shared.isOnline ? "Couldn't join. Try again." : "No internet connection. Try again.")
        }
    }

    /// Opens the join page (`PublicGroupSheet`, presented by the Chats tab). A group I am already in
    /// opens its chat instead.
    /// `push`: slide the chat in from the right (a link tapped inside a chat). Off everywhere else:
    /// from search the Chats tab must REPLACE its path while the search page closes (owner
    /// 2026-10-23: pushing there left the chat list with no top buttons and no tab bar).
    static func open(cid: String?, name: String?, push: Bool = false, hint: PublicGroupTarget? = nil) {
        guard Flags.groupsEnabled else { return }
        if let cid, let mine = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }),
           mine.users.contains(AuthService.shared.uid ?? "") || mine.isFollower(AuthService.shared.uid ?? "") {
            openChat(cid, title: mine.title, photo: mine.avatarUrl, push: push)
            return
        }
        // A group I am in that the loaded part of my chat list does not hold yet (the list is paged):
        // the warmed preview knows, so its chat opens at once instead of a visitor page first.
        if let cid, let p = cachedPreview(name: name, cid: cid), p.isMember {
            openChat(cid, title: p.title, photo: p.photoUrl, push: push)
            return
        }
        // `hint`: what the tapped card knew (name, photo, count), drawn by the page at once.
        var t = hint ?? PublicGroupTarget(cid: cid, name: name)
        t.cid = cid; t.name = name
        AppRouter.shared.pendingPublicGroup = t
    }

    static func openChat(_ cid: String, title: String, photo: String?, push: Bool = false) {
        let router = AppRouter.shared
        if router.activeChatId == cid { router.pendingChatReplaceTop = false; return }
        // owner 2026-10-23: a group link opened the chat with no slide. Without `pendingChatPush` the
        // Chats tab REPLACES its path; a user link sets it and pushes from the right (ProfileCardDoor).
        router.pendingChatPush = push
        router.pendingChatName = title
        router.pendingChatPhoto = photo
        router.pendingChatId = cid
    }
}

/// What the join page is for: a cid (from search) and/or an @name (from a link).
///
/// ⛔ WHAT THE TAP ALREADY KNOWS GOES WITH IT (owner 2026-11-30, his video: a quote card opened
/// the channel on ~3 s of grey skeleton with no name, photo or count). The card that was tapped
/// holds the channel's name, photo and often its follower count; the page draws its header and
/// Follow bar from these on the first frame when no kept preview exists (`PublicGroupSheet.init`).
/// They are a hint only: the server's preview replaces them, and they take no part in equality,
/// so the same page asked for twice is still one page.
struct PublicGroupTarget: Identifiable, Equatable, Hashable {
    var cid: String?
    /// The @name (`username`), when known.
    var name: String?
    var title: String? = nil
    var photo: String? = nil
    /// Followers as the tapped card showed them; nil = not known.
    var followers: Int? = nil
    /// nil = not known (the page then waits for the server before drawing a chat).
    var isChannel: Bool? = nil
    var verified: Bool? = nil
    var id: String { (cid ?? "") + "|" + (name ?? "") }

    static func == (a: Self, b: Self) -> Bool { a.cid == b.cid && a.name == b.name }
    func hash(into h: inout Hasher) { h.combine(cid); h.combine(name) }
}

// MARK: - Explore's last answer, kept on the phone

/// ⛔ EXPLORE OPENS ON WHAT IT SAW LAST (owner 2026-11-11: "this skeleton is taking time"). Both tabs
/// come from callables (`discoverChannels`, `discoverGroups`, me-central1) that can take seconds when
/// cold, so the page stood on grey rows. Now, as large messengers do it: the last answer for each tab
/// is a small JSON in Caches, per account, drawn on the first frame; the server's answer replaces it
/// in place. `warm()` fetches a little after the chat list shows, at low priority, so the first open
/// in a session is usually fresh already. One call at a time per tab: an open during a warm waits for
/// that same call. Wiped by `SessionWipe` (every account's files).
@MainActor enum ExploreCache {
    private static var channels: [ChannelService.Discovered]?
    private static var groups: [GroupDirectory.Discovered]?
    private static var channelsAt: Date?
    private static var groupsAt: Date?
    private static var channelsTask: Task<[ChannelService.Discovered], Error>?
    private static var groupsTask: Task<[GroupDirectory.Discovered], Error>?
    private static var lastWarm: Date?
    /// The account whose copy is in memory; another account reloads from its own file.
    private static var memoryFor = ""

    /// An answer newer than this is shown without asking the server again.
    static let freshFor: TimeInterval = 60
    /// `warm()` at most this often.
    static let warmEvery: TimeInterval = 10 * 60

    private static var uid: String { AuthService.shared.uid ?? "" }

    private static func file(_ kind: String, _ uid: String) -> URL? {
        guard !uid.isEmpty, let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        return dir.appendingPathComponent("explore-\(kind)-\(uid).json")
    }

    /// Memory belongs to the signed-in account; the first ask after launch (or a switch) reads its file.
    private static func syncAccount() {
        let now = uid
        guard now != memoryFor else { return }
        memoryFor = now
        channels = nil; groups = nil; channelsAt = nil; groupsAt = nil
        channelsTask = nil; groupsTask = nil; lastWarm = nil
        if let u = file("channels", now), let d = try? Data(contentsOf: u) {
            channels = try? JSONDecoder().decode([ChannelService.Discovered].self, from: d)
        }
        if let u = file("groups", now), let d = try? Data(contentsOf: u) {
            groups = try? JSONDecoder().decode([GroupDirectory.Discovered].self, from: d)
        }
    }

    /// What to draw on the first frame (memory, else the file). nil = nothing kept.
    static func cachedChannels() -> [ChannelService.Discovered]? { syncAccount(); return channels }
    static func cachedGroups() -> [GroupDirectory.Discovered]? { syncAccount(); return groups }

    /// The kept answer when it is younger than `freshFor`.
    static func freshChannels() -> [ChannelService.Discovered]? {
        syncAccount()
        guard let t = channelsAt, Date().timeIntervalSince(t) < freshFor else { return nil }
        return channels
    }
    static func freshGroups() -> [GroupDirectory.Discovered]? {
        syncAccount()
        guard let t = groupsAt, Date().timeIntervalSince(t) < freshFor else { return nil }
        return groups
    }

    private static func save<T: Encodable>(_ rows: T, kind: String, uid: String) {
        guard let u = file(kind, uid), let data = try? JSONEncoder().encode(rows) else { return }
        Task.detached(priority: .utility) { try? data.write(to: u, options: .atomic) }
    }

    /// The server's channels, kept for next time. Joins a call already on its way.
    static func fetchChannels(priority: TaskPriority? = nil) async throws -> [ChannelService.Discovered] {
        syncAccount()
        if let t = channelsTask { return try await t.value }
        let owner = uid
        let t = Task(priority: priority) { try await ChannelService.discover() }
        channelsTask = t
        do {
            let rows = try await t.value
            if memoryFor == owner {
                channelsTask = nil
                channels = rows; channelsAt = Date()
                save(rows, kind: "channels", uid: owner)
            }
            return rows
        } catch {
            if memoryFor == owner { channelsTask = nil }
            throw error
        }
    }

    /// The server's public groups, kept for next time. Joins a call already on its way.
    static func fetchGroups(priority: TaskPriority? = nil) async throws -> [GroupDirectory.Discovered] {
        syncAccount()
        if let t = groupsTask { return try await t.value }
        let owner = uid
        let t = Task(priority: priority) { try await GroupDirectory.discover() }
        groupsTask = t
        do {
            let rows = try await t.value
            if memoryFor == owner {
                groupsTask = nil
                groups = rows; groupsAt = Date()
                save(rows, kind: "groups", uid: owner)
            }
            return rows
        } catch {
            if memoryFor == owner { groupsTask = nil }
            throw error
        }
    }

    /// A little after the chat list shows, at low priority, at most every `warmEvery`. Channels always;
    /// groups only for an account that has opened the Groups tab before (it has a kept answer), since
    /// that call reads far more on the server.
    static func warm() {
        syncAccount()
        guard !uid.isEmpty, !DemoMode.storeShots else { return }
        if let t = lastWarm, Date().timeIntervalSince(t) < warmEvery { return }
        lastWarm = Date()
        Task(priority: .utility) {
            if freshChannels() == nil { _ = try? await fetchChannels(priority: .utility) }
            if groups != nil, freshGroups() == nil { _ = try? await fetchGroups(priority: .utility) }
        }
    }

    /// Sign-out / account deletion: memory and every account's files (the uid is often gone by then).
    static func wipe() {
        channels = nil; groups = nil; channelsAt = nil; groupsAt = nil
        channelsTask = nil; groupsTask = nil; lastWarm = nil; memoryFor = ""
        let fm = FileManager.default
        if let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("explore-") { try? fm.removeItem(at: f) }
        }
    }
}
