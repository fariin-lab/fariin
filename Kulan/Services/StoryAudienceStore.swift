import Foundation
import Observation
import FirebaseFirestore

// MARK: - The audience

/// ONE NAMED AUDIENCE a story can be posted to — the reference app calls these distribution lists, and the
/// reason they exist is that a story's audience is a decision you make once and reuse, not a form
/// you fill in every time you post.
///
/// THE AUDIENCE IS RESOLVED AT POST TIME AND THEN FORGOTTEN. A story carries the `recipientUids` it
/// was posted with; nothing about it points back at the list it came from. That is what makes the
/// owner's rule true by construction rather than by care: editing a list, renaming it, or deleting
/// it outright cannot reach a story that has already gone out. The reference app works the same way
/// and for the same reason.
struct StoryAudience: Identifiable, Codable, Equatable {
    /// The longest a custom story name may be — his 2026-08-12 limit.
    ///
    /// It lives on the model rather than on either screen because there are two ways in: the create
    /// sheet, which clamps as you type, and the rename alert, which cannot (an alert's builder has
    /// no `onChange`) and so trims on save. One number, two enforcement points, no way for them to
    /// drift apart.
    static let nameLimit = 25

    enum Kind: String, Codable {
        /// Everyone on Fariin. Not a feed: people you have interacted with get it in their tray like
        /// any other story, and anybody else can watch it only by reaching your profile. Fixed, not
        /// editable — the owner's rule.
        case everyone
        /// The people you share an accepted chat with, optionally narrowed. The reference app's equivalent audience.
        case myFriends
        /// A named list of specific people.
        case custom
        /// ⛔ GLOWERS — his Glow feature, 2026-09-02. Everyone in a glow relationship with me, in
        /// EITHER direction (people who glowed me, plus people I glowed), which is his ruling: a
        /// glow reaches immediately and "Glow back" is social rather than a key.
        ///
        /// ⚠️ **THE ONLY AUDIENCE THAT IS NOT A SUBSET OF YOUR CHATS, AND THAT IS THE WHOLE
        /// POINT.** Every other kind ends up intersected with the accepted-chat set, because every
        /// other kind describes people you talk to. Glow exists precisely so two people who have
        /// never chatted can reach each other — so intersecting this one would resolve it to
        /// nobody, silently, and the story would upload wearing a normal ring and reach no one.
        /// `rawRecipients` and `StoriesService.resolveAudience` each carry that exception; they are
        /// the two places a Glowers story could be quietly emptied.
        case glowers
        /// NOT AN AUDIENCE. The people hidden from your stories entirely, whichever audience you
        /// pick — "Hide my stories from X" off a viewer row. Stored as a list because it is one,
        /// and kept out of `all` so it can never be posted to.
        case hidden
    }

    /// How the underlying set of people is narrowed. `custom` is always `.only` over its own members.
    enum Mode: String, Codable { case all, except, only }

    let id: String
    var kind: Kind
    /// Custom lists only. The built-ins draw their own titles, and this is never shown to anybody
    /// else — "only you can see the name of this story."
    var name: String
    var mode: Mode
    /// `.except` → the people shut out. `.only` and every custom list → the people let in.
    var members: [String]
    var allowReplies: Bool
    var createdAt: Date
    /// ⛔ A CUSTOM LIST'S OWN EMOJI — owner 2026-10-16: "let the user add an emoji; the icon only by
    /// default". nil or empty = the owner's folder drawing, as before. Optional so a disk mirror
    /// written before this field still decodes.
    var emoji: String? = nil

    /// The fixed ids. Custom lists get a uuid, so none of these can ever be taken.
    static let everyoneId = "everyone"
    static let myFriendsId = "myFriends"
    static let glowersId = "glowers"
    static let hiddenId = "hiddenFrom"

    /// ⚠️ NOT `Date.distantPast`, AND THIS CRASHED THE APP IN BUILD 470.
    ///
    /// The built-ins only need a date that sorts before any real custom story. `.distantPast` looked
    /// like the honest way to say that, and it is **two days below the earliest timestamp Firestore
    /// will accept**: Foundation puts it at -62135769600 seconds from 1970, Firestore's floor is
    /// -62135596800. `FIRTimestamp` does not return an error for that, it raises an NSException —
    /// so toggling "Allow Replies & Reactions" on the My Friends page killed the app, because that
    /// toggle writes the list and the list carried this date.
    ///
    /// The epoch sorts before everything real and is comfortably inside the range. `write` clamps as
    /// well, so no future date from any source can reach Firestore out of range.
    static let sortsFirst = Date(timeIntervalSince1970: 0)

    static let everyone = StoryAudience(id: everyoneId, kind: .everyone, name: "Everyone",
                                        mode: .all, members: [], allowReplies: true,
                                        createdAt: sortsFirst)
    static let defaultMyFriends = StoryAudience(id: myFriendsId, kind: .myFriends, name: "My Chats",
                                                mode: .all, members: [], allowReplies: true,
                                                createdAt: sortsFirst)
    /// ⚠️ ITS PEOPLE ARE THE LIVE RELATIONSHIP; ITS `members` ARE WHO TO LEAVE OUT OF IT.
    ///
    /// This started memberless, on the reasoning that a stored list would be a second copy of an
    /// answer `GlowService` already holds. That is still true of the audience — it is never a list
    /// of glowers — but not of an EXCEPT list, which is a choice the person made and nothing else
    /// knows. Owner, 2026-09-02: "when I click Glowers show a new page that lets me hide the same
    /// user, like the My Friends one". So it stores like `myFriends`: `.all` reaches every glower,
    /// `.except` reaches every glower but these.
    ///
    /// ⚠️ `.only` IS NOT OFFERED for this audience — see `GlowersPrivacyView`. "Only these glowers"
    /// is a custom story with extra steps, and it already exists as one.
    static let glowersAudience = StoryAudience(id: glowersId, kind: .glowers, name: "Glowers",
                                               mode: .all, members: [], allowReplies: true,
                                               createdAt: sortsFirst)

    /// ⚠️ THE LABEL IS "MY CHATS"; THE KIND IS STILL `myFriends` AND ITS STORED VALUE IS UNCHANGED
    /// (owner, 2026-09-11 — a text rename only). The kind's raw value is written into every posted
    /// story's audience field and read by other clients, so it is not the label's to move.
    var title: String {
        switch kind {
        case .everyone: return "Everyone"
        case .myFriends: return "My Chats"
        case .glowers: return "Glowers"
        case .custom: return name
        case .hidden: return ""
        }
    }

    /// How many people this reaches, given the accepted-chat set. Everyone's count is the tray
    /// audience — the profile half has no number, because it is however many people find you.
    func viewerCount(contacts: Set<String>, glow: Set<String> = []) -> Int {
        recipients(contacts: contacts, glow: glow).count
    }

    /// THE ONE PLACE A LIST BECOMES A SET OF PEOPLE. Every caller — the post, the subtitle, the empty
    /// check — goes through this, so they cannot disagree about who an audience means.
    ///
    /// Everything is intersected with the accepted-chat set, so a list holding somebody you have
    /// since blocked or lost the chat with quietly stops reaching them instead of posting into a
    /// hole. Blocked people are already out of `contacts` before it gets here.
    /// ⚠️ `glow` IS PASSED IN, EXACTLY LIKE `contacts`, AND THAT IS NOT A STYLE CHOICE. This type is
    /// a pure value: it is `Sendable`, it is read from background contexts, and it answers questions
    /// off the sets it is HANDED. The first version of the Glowers audience reached into
    /// `GlowService.shared` from in here and the compiler refused it — "main actor-isolated property
    /// cannot be referenced from a nonisolated context", twice — which was the type defending the
    /// pattern. Callers that know the glow set pass it; the ones that cannot pass nothing, and a
    /// Glowers audience then honestly reaches nobody rather than lying from a stale singleton.
    func recipients(contacts: Set<String>, hiddenFrom: Set<String> = [],
                    glow: Set<String> = []) -> Set<String> {
        // ⚠️ NAMING SOMEBODY OUTRANKS HIDING THEM, and it did not. "Hide my stories from X" used
        // to be subtracted from EVERY audience, so a Custom list built by hand and containing one
        // person who happens to be on that list resolved to nobody — the owner hid Jini from
        // Everyone, put Jini in a custom list, and got "No one will see this" (2026-08-19).
        //
        // The two are different kinds of instruction. Hiding is a rule about BROADCAST reach: it
        // answers "when I post to everybody, who is not part of everybody". A custom list is not a
        // broadcast, it is a named set of people, and putting a name in it is a deliberate act that
        // has to beat a standing rule about crowds — otherwise the app silently refuses an
        // instruction it just watched somebody give, which is what he saw.
        //
        // Blocks are NOT affected: those are removed from `contacts` before this is called, in both
        // directions, and no list can put them back.
        let raw = rawRecipients(contacts: contacts, glow: glow)
        return appliesGlobalHide ? raw.subtracting(hiddenFrom) : raw
    }

    /// ⛔ THE HIDE LIST BELONGS TO **EVERYONE**, AND TO NOTHING ELSE (owner, 2026-08-20).
    ///
    /// Each audience keeps its own exclusions and they do not leak into one another. "Hide my
    /// stories from X" is reached from the Everyone page and answers one question — "when I post to
    /// everybody, who is not part of everybody". My Friends already carries its own except-list, a
    /// custom list is a set of names somebody typed, and a one-time story is a person chosen by
    /// hand; none of those should inherit a rule written for the crowd.
    ///
    /// Before this, the hide was subtracted from every audience that did not explicitly name people,
    /// so hiding A from Everyone also removed A from a My Friends post, and the one-time flow
    /// subtracted the list before it even reached here — which is how a story addressed to exactly
    /// one person resolved to nobody and refused to post.
    var appliesGlobalHide: Bool { kind == .everyone }


    /// Does this audience NAME people, or describe a crowd? A named set beats the global hide list;
    /// a crowd does not. See `recipients`.
    var namesPeopleExplicitly: Bool {
        switch kind {
        case .custom:    return true
        case .myFriends: return mode == .only    // "only these people" is a list, the others are rules
        case .everyone:  return false
        // A crowd, like Everyone: "whoever I have a glow with" is a rule, not a set of names
        // somebody typed. It never meets the global hide list anyway (`appliesGlobalHide` is
        // Everyone alone), so this only answers the question honestly rather than changing reach.
        case .glowers:   return false
        case .hidden:    return false
        }
    }

    private func rawRecipients(contacts: Set<String>, glow: Set<String>) -> Set<String> {
        switch kind {
        case .everyone:
            // Delivered to the tray of everyone you have a chat with, exactly like My Friends. What
            // "Everyone" adds is the `isPublic` flag below, which is a PROFILE reach, not a feed.
            return contacts
        case .myFriends:
            switch mode {
            case .all: return contacts
            case .except: return contacts.subtracting(members)
            case .only: return Set(members).intersection(contacts)
            }
        case .custom:
            return Set(members).intersection(contacts)
        case .glowers:
            // ⛔ THE EXCEPT-LIST IS SUBTRACTED HERE — owner, 2026-09-02: hide the story from
            // particular glowers. `.only` never reaches this audience (see `GlowersPrivacyView`),
            // and if one were ever written by hand it would still be a narrowing rather than a way
            // to reach somebody the relationship does not include.
            switch mode {
            case .all: return glow
            case .except: return glow.subtracting(members)
            case .only: return Set(members).intersection(glow)
            }
            // ⛔ NOT INTERSECTED WITH `contacts`, AND THAT IS THE FEATURE. Every branch above ends
            // in the accepted-chat set because every audience above describes people you talk to.
            // Glow exists so two people who have NEVER chatted can reach each other, so an
            // intersection here would resolve this audience to the empty set for exactly the people
            // it was built for — silently, since an empty audience is an accepted post.
            //
            // Either direction, his ruling: people who glowed me plus people I glowed.
        case .hidden:
            return []          // never an audience — see Kind.hidden
        }
    }

    /// Reachable by anyone who lands on your profile. True for Everyone and nothing else.
    var isPublic: Bool { kind == .everyone }

    /// The grey line under the title in every list this appears in.
    func subtitle(contacts: Set<String>, glow: Set<String> = []) -> String {
        switch kind {
        case .everyone: return "All Fariin connections"
        case .myFriends:
            switch mode {
            case .all: return "All chats you accepted"
            case .except: return "All chats you accepted except \(members.count)"
            case .only: return "\(members.count) selected"
            }
        case .glowers:
            // Counted off the live relationship, because `members` here is who to LEAVE OUT rather
            // than who is in — the count has to be what the story will actually reach.
            let n = mode == .except ? glow.subtracting(members).count : glow.count
            if n == 0 { return "People you have a Glow with" }
            let people = "\(n) \(n == 1 ? "person" : "people") you have a Glow with"
            return mode == .except && !members.isEmpty ? "\(people) · \(members.count) hidden"
                                                       : people
        case .custom:
            let n = members.count
            return "Custom story · \(n) \(n == 1 ? "viewer" : "viewers")"
        case .hidden: return ""
        }
    }
}

// MARK: - The store

/// Every audience the user owns, live.
///
/// FIRESTORE IS THE TRUTH AND THE DISK IS THE COPY. The lists live at `users/{me}/storyLists/{id}`
/// so they follow the account to a new phone, but the share sheet opens on a tap and cannot wait for
/// a network round trip to know what to draw — so every load is mirrored to disk and every launch
/// starts from that mirror. A cold start with no network shows the lists you had; the listener
/// corrects them when it arrives.
/// ⛔ WHICH CUSTOM LIST(S) ONE OF MY STORIES WENT TO — owner, 2026-10-11, "make it like" the
/// reference app. Theirs links a sent story to its list by the list's id and reads the name off the
/// list, so a rename follows and a change of members cannot break it; the lists are backed up with
/// the account, so the link survives a sign-out and a reinstall.
///
/// Ours lives at `users/{me}/storyAudiences/{storyId}`: readable and writable by me alone (the
/// rules), never on the story itself, which its recipients can read. `name` is a snapshot of the
/// name(s) at posting, for when a list has since been deleted. The server removes the record with
/// the story (`onStoryDeleted`).
///
/// Before this the only link was a name kept on this phone keyed by story id, which a sign-out
/// wiped, a reinstall lost, another phone never had, and past 300 entries was thrown away whole:
/// every one of those read "Custom".
struct StoryAudienceLink: Equatable {
    var listIds: [String]
    var name: String
}

@Observable
final class StoryAudienceStore {
    static let shared = StoryAudienceStore()

    /// His ceiling ("the maximum number of Custom Stories is 5"). It also bounds the share sheet's
    /// height, which sizes itself to the list — see `ShareStorySheet`.
    static let maxCustom = 5

    /// Fixed. `Everyone` cannot be edited (owner's rule), so it is a constant rather than a document.
    let everyone = StoryAudience.everyone
    /// Editable, and stored — its mode and its except/only list have to follow the account.
    private(set) var myFriends = StoryAudience.defaultMyFriends
    /// Editable and stored, like `myFriends` — its `members` are the people to leave OUT. See the
    /// note on `StoryAudience.glowersAudience`.
    private(set) var glowers = StoryAudience.glowersAudience
    private(set) var custom: [StoryAudience] = []
    /// People hidden from every story, whatever audience it is posted to. See `Kind.hidden`.
    private(set) var hiddenFrom: Set<String> = []

    /// Which audience the next post goes to. Remembered between posts, as every messenger does.
    ///
    /// Written through `select(_:)` rather than by a `didSet`: `@Observable` rewrites every stored
    /// property into a computed one over hidden storage, and a property observer on top of that is
    /// at best undefined. A method is one line longer and cannot be quietly dropped by a macro.
    private(set) var selectedId: String

    func select(_ id: String) {
        guard id != selectedId else { return }
        selectedId = id
        UserDefaults.standard.set(id, forKey: Self.selectedKey)
    }

    private var listener: ListenerRegistration?
    private var linkListener: ListenerRegistration?
    /// Story id -> the list(s) it went to. Mine only; see `StoryAudienceLink`.
    private(set) var storyLinks: [String: StoryAudienceLink] = [:]
    /// The server's answer has arrived at least once. Until then a missing link means "not known
    /// yet", not "none", and nothing may be written over it.
    private(set) var linksLoaded = false
    private var loadedFor = ""
    private var db: Firestore { FirestoreHub.db }
    private static let mirrorKey = "storyAudienceMirror"
    private static let selectedKey = "storyAudienceSelected"

    private init() {
        selectedId = UserDefaults.standard.string(forKey: Self.selectedKey) ?? StoryAudience.myFriendsId
        loadMirror()
        // 2026-10-20 (owner): after `FirestoreHub.swap` both listeners belong to the stuck client.
        // Let go of them off-main and start again on the fresh one for the same account. The lists
        // and links on screen stay (not a sign-out), and so does `linksLoaded`.
        swapObserver = NotificationCenter.default.addObserver(
            forName: FirestoreHub.swapped, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.loadedFor.isEmpty else { return }
            let uid = self.loadedFor
            let wasLoaded = self.linksLoaded
            FirestoreHub.drop([self.listener, self.linkListener])
            self.listener = nil
            self.linkListener = nil
            self.loadedFor = ""
            self.start(uid: uid)
            if wasLoaded { self.linksLoaded = true }
        }
    }
    @ObservationIgnored private var swapObserver: NSObjectProtocol?

    /// Everything the pickers draw, in the order they draw it: the two built-ins, then the custom
    /// lists oldest first so a new one appears at the bottom where it was added.
    /// ⛔ GLOWERS SITS THIRD, AFTER THE TWO BUILT-INS AND BEFORE THE CUSTOM LISTS — his feature,
    /// 2026-09-02. It is a built-in, not a custom list: memberless, never written to Firestore,
    /// and its people are `GlowService`'s live answer. Third rather than second so the two audiences
    /// that have always been there keep their order and their muscle memory.
    ///
    /// ⚠️ IT IS ALWAYS OFFERED, even with no glows yet. A row that appears only once somebody
    /// glows you is a feature nobody discovers — its subtitle carries the count, so an empty one
    /// explains itself, and posting to it is the same accepted-empty case every audience has.
    ///
    /// ⚠️ He has a CUSTOM list literally named "Glowers" from before this existed (his 2026-09-02
    /// screenshot of the share sheet). This does not touch it: it is a different id and a different
    /// kind, so the two can sit in the same sheet. Tell him to delete his by hand if he wants to.
    ///
    /// ⛔ HIDDEN WITH GLOW — owner, 2026-10-11, Glowers still showing in Story privacy and Share
    /// Story. Left out of `all`, so `audience(id:)` cannot find it and a saved Glowers choice falls
    /// back to My Friends through `selected`, the same path as a deleted list.
    var all: [StoryAudience] { (AppFeatures.glow ? [everyone, myFriends, glowers] : [everyone, myFriends]) + custom }

    func audience(id: String) -> StoryAudience? { all.first { $0.id == id } }

    /// The audience the next post should use. Falls back to My Friends rather than to nothing, so a
    /// list deleted while it was selected cannot leave a post with no audience at all.
    var selected: StoryAudience { audience(id: selectedId) ?? myFriends }

    // MARK: Loading

    func start(uid: String) {
        guard !uid.isEmpty, uid != loadedFor else { return }
        stop()
        loadedFor = uid
        // One small document per live story of mine. Read whole; the server removes each with its
        // story, so this never grows past what is up.
        linkListener = db.collection("users").document(uid).collection("storyAudiences")
            .addSnapshotListener { [weak self] snap, _ in
                guard let self, let docs = snap?.documents else { return }
                var links: [String: StoryAudienceLink] = [:]
                for d in docs {
                    let data = d.data()
                    links[d.documentID] = StoryAudienceLink(listIds: data["listIds"] as? [String] ?? [],
                                                            name: data["name"] as? String ?? "")
                }
                self.storyLinks = links
                self.linksLoaded = true
            }
        listener = db.collection("users").document(uid).collection("storyLists")
            .addSnapshotListener { [weak self] snap, _ in
                guard let self, let docs = snap?.documents else { return }
                var friends = StoryAudience.defaultMyFriends
                var glow = StoryAudience.glowersAudience
                var lists: [StoryAudience] = []
                var hidden: Set<String> = []
                for d in docs {
                    guard let a = Self.decode(id: d.documentID, data: d.data()) else { continue }
                    if a.id == StoryAudience.myFriendsId { friends = a }
                    // ⚠️ BY ID, NOT BY KIND, and before the `.custom` test. A decoded document's
                    // kind comes from its own field; the id is the one thing this document cannot
                    // lie about, and it is what `write` filed it under.
                    else if a.id == StoryAudience.glowersId { glow = a }
                    else if a.kind == .hidden { hidden = Set(a.members) }
                    else if a.kind == .custom { lists.append(a) }
                }
                self.myFriends = friends
                self.glowers = glow
                self.hiddenFrom = hidden
                self.custom = lists.sorted { $0.createdAt < $1.createdAt }
                self.saveMirror()
            }
    }

    func stop() {
        listener?.remove()
        listener = nil
        linkListener?.remove()
        linkListener = nil
        linksLoaded = false
        loadedFor = ""
    }

    /// Signing out must not leave the next account looking at this one's lists — the mirror is on
    /// disk and would otherwise outlive the session that wrote it.
    func clear() {
        stop()
        myFriends = .defaultMyFriends
        glowers = .glowersAudience
        custom = []
        hiddenFrom = []
        storyLinks = [:]
        select(StoryAudience.myFriendsId)
        UserDefaults.standard.removeObject(forKey: Self.mirrorKey)
    }

    // MARK: Story links

    /// The name a custom story of mine shows: its list's name NOW, followed by id, so a rename
    /// carries over. A list deleted since falls back to the name it had at posting. Nil when this
    /// story has no link (posted before links existed), and the caller falls back further.
    func storyName(_ storyId: String) -> String? {
        guard let link = storyLinks[storyId] else { return nil }
        let live = link.listIds.compactMap { id in custom.first { $0.id == id }?.name }
            .filter { !$0.isEmpty }
        if !live.isEmpty, live.count == link.listIds.count { return live.joined(separator: ", ") }
        return link.name.isEmpty ? nil : link.name
    }

    /// Record which list(s) a story went to. Called after the story document is written, on posting
    /// and on an audience edit. Any other audience removes the record, so an edited story cannot
    /// keep wearing the name of a list it no longer goes to.
    func linkStory(_ storyId: String, tag: StoryAudienceTag) {
        let uid = loadedFor
        guard !uid.isEmpty, !storyId.isEmpty, !StoriesService.isPending(storyId) else { return }
        let ref = db.collection("users").document(uid).collection("storyAudiences").document(storyId)
        guard tag.label == "custom", !tag.listIds.isEmpty || !tag.name.isEmpty else {
            // Only a story that HAD a link has one to remove; an ordinary post writes nothing.
            guard storyLinks[storyId] != nil else { return }
            DispatchQueue.main.async { self.storyLinks[storyId] = nil }
            ref.delete()
            return
        }
        let link = StoryAudienceLink(listIds: Array(tag.listIds.prefix(StoryAudienceStore.maxCustom)),
                                     name: String(tag.name.prefix(200)))
        DispatchQueue.main.async { self.storyLinks[storyId] = link }
        ref.setData(["listIds": link.listIds, "name": link.name,
                     "createdAt": FieldValue.serverTimestamp()])
    }

    // MARK: Writing

    /// Create a custom story and return it, already visible. The write is fire-and-forget and the
    /// listener will confirm it: the create flow ends by selecting this list and posting, and making
    /// that wait on a round trip is how a story post comes to depend on the network twice.
    var canAddCustom: Bool { custom.count < Self.maxCustom }

    func isHidden(_ uid: String) -> Bool { hiddenFrom.contains(uid) }

    /// "Hide my stories from X", and the same door back out again.
    ///
    /// ⛔ THIS LIST IS THE **EVERYONE** AUDIENCE'S, AND NO OTHER AUDIENCE INHERITS IT (owner,
    /// 2026-08-20, reversing the earlier "not this person, ever" reading). Each audience keeps its
    /// own exclusions: My Friends has its except-list, a custom story has the names in it, a one-time
    /// story has the person picked for it. Hiding somebody from the crowd is not an instruction about
    /// a list you then build by hand. See `StoryAudience.appliesGlobalHide`.
    func setHidden(_ uid: String, _ hidden: Bool) {
        guard !uid.isEmpty else { return }
        let before = Array(hiddenFrom)
        if hidden { hiddenFrom.insert(uid) } else { hiddenFrom.remove(uid) }
        saveMirror()
        write(StoryAudience(id: StoryAudience.hiddenId, kind: .hidden, name: "",
                            mode: .except, members: Array(hiddenFrom), allowReplies: true,
                            createdAt: StoryAudience.sortsFirst), previous: before)
        // ⚠️ AND THE STORIES THAT ARE ALREADY UP, which this did not touch.
        //
        // The hidden list was applied at POST time only (`resolveAudience`), so adding somebody here
        // did nothing to the stories they could already see: for up to 24 hours they kept the ring,
        // kept watching, and kept appearing in the author's Seen by list. Somebody hiding their
        // story from a person is not asking for that to start tomorrow.
        //
        // `revokeAudience` is exactly this operation and already existed — it is what BLOCK calls
        // (ChatService, on block), and it takes the uid out of `recipientUids` on every live story.
        // Hiding was simply never wired to it. Fire and forget for the same reason block does: the
        // list itself is already written above, so this is catching up the past, not the promise.
        //
        // Unhiding deliberately does NOT put them back. A story they were removed from was, from
        // that moment, not addressed to them, and silently restoring reach to something posted
        // while they were excluded is the surprise in the other direction.
        if hidden {
            // `publicOnly`: this list is the EVERYONE audience's. Pulling somebody out of a live
            // custom or one-time story that named them would be the same leak, one day later.
            Task { await StoriesRepository.shared.revokeAudience(for: uid, publicOnly: true) }
        }
    }

    @discardableResult
    func createCustom(name: String, members: [String], allowReplies: Bool, emoji: String? = nil) -> StoryAudience {
        let a = StoryAudience(id: UUID().uuidString, kind: .custom,
                              name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              mode: .only, members: members, allowReplies: allowReplies,
                              createdAt: Date(), emoji: emoji)
        custom.append(a)
        saveMirror()
        write(a)
        return a
    }

    func update(_ a: StoryAudience) {
        let before: [String]
        if a.id == StoryAudience.myFriendsId {
            before = myFriends.members
            myFriends = a
        } else if a.id == StoryAudience.glowersId {
            before = glowers.members
            glowers = a
        } else if let i = custom.firstIndex(where: { $0.id == a.id }) {
            before = custom[i].members
            custom[i] = a
        } else {
            return
        }
        saveMirror()
        write(a, previous: before)
    }

    func delete(_ a: StoryAudience) {
        guard a.kind == .custom else { return }   // neither built-in can be removed
        custom.removeAll { $0.id == a.id }
        if selectedId == a.id { select(StoryAudience.myFriendsId) }
        saveMirror()
        guard !loadedFor.isEmpty else { return }
        db.collection("users").document(loadedFor).collection("storyLists").document(a.id).delete()
    }

    /// `previous`: the members this phone had before the edit. Then only the change is written
    /// (bug hunt K-40): the whole array from a stale phone undid the other device's Hide From.
    private func write(_ a: StoryAudience, previous: [String]? = nil) {
        guard !loadedFor.isEmpty else { return }
        let doc = db.collection("users").document(loadedFor).collection("storyLists").document(a.id)
        var fields: [String: Any] = [
            "kind": a.kind.rawValue,
            "name": a.name,
            "mode": a.mode.rawValue,
            "allowReplies": a.allowReplies,
            "emoji": a.emoji ?? "",
            // CLAMPED, not trusted. Firestore raises rather than returning an error for a date
            // outside 0001-01-01 … 9999-12-31, and a raise from a background write is a crash
            // with no catch anywhere near it. This date comes from a decode, a disk mirror and
            // two constants, so it is exactly the kind of value that only has to be wrong once.
            "createdAt": Timestamp(date: Self.firestoreSafe(a.createdAt)),
        ]
        var removed: [String] = []
        if let previous {
            let added = a.members.filter { !previous.contains($0) }
            if !added.isEmpty { fields["members"] = FieldValue.arrayUnion(added) }
            removed = previous.filter { !a.members.contains($0) }
        } else {
            fields["members"] = a.members
        }
        doc.setData(fields, merge: true)
        // One array operation per field per write: the removal is its own write, sent after.
        if !removed.isEmpty {
            doc.setData(["members": FieldValue.arrayRemove(removed)], merge: true)
        }
    }

    /// Firestore accepts 0001-01-01 through 9999-12-31 and RAISES outside it. Kept a decade inside
    /// each end, because nothing here needs the extremes and an exception on a write we do not await
    /// is a crash rather than a failure.
    private static func firestoreSafe(_ d: Date) -> Date {
        let floor = Date(timeIntervalSince1970: -62135596800 + 315_360_000)   // 0011-01-01
        let ceiling = Date(timeIntervalSince1970: 253402300800 - 315_360_000) // 9989-01-01
        return min(max(d, floor), ceiling)
    }

    private static func decode(id: String, data: [String: Any]) -> StoryAudience? {
        guard let kind = StoryAudience.Kind(rawValue: data["kind"] as? String ?? "") else { return nil }
        var mode = StoryAudience.Mode(rawValue: data["mode"] as? String ?? "") ?? .all
        let members = data["members"] as? [String] ?? []
        // SELF-HEAL AN EMPTY NARROWING. Builds before this one committed the mode on the tap, so
        // anybody who opened "All Except…" and backed out has `except` with nobody in it saved —
        // a mode that reaches exactly the same people as `all` while ticking a different row and
        // reporting "0 excluded". It IS `all`; say so, rather than leaving the screen lying.
        if kind == .myFriends, mode != .all, members.isEmpty { mode = .all }
        return StoryAudience(
            id: id,
            kind: kind,
            name: data["name"] as? String ?? "",
            mode: mode,
            members: members,
            allowReplies: data["allowReplies"] as? Bool ?? true,
            createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date(),
            emoji: (data["emoji"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    // MARK: The disk mirror

    private struct DiskCopy: Codable {
        var myFriends: StoryAudience
        var custom: [StoryAudience]
        /// Optional so a mirror written before hiding existed still decodes.
        var hiddenFrom: [String]? = nil
        /// Optional for the same reason: a mirror written before the Glowers except-list existed
        /// decodes to nil and falls back to the built-in, which is "every glower", the old meaning.
        var glowers: StoryAudience? = nil
    }

    private func saveMirror() {
        let m = DiskCopy(myFriends: myFriends, custom: custom, hiddenFrom: Array(hiddenFrom),
                         glowers: glowers)
        guard let d = try? JSONEncoder().encode(m) else { return }
        UserDefaults.standard.set(d, forKey: Self.mirrorKey)
    }

    private func loadMirror() {
        guard let d = UserDefaults.standard.data(forKey: Self.mirrorKey),
              let m = try? JSONDecoder().decode(DiskCopy.self, from: d) else { return }
        myFriends = m.myFriends
        custom = m.custom
        hiddenFrom = Set(m.hiddenFrom ?? [])
        glowers = m.glowers ?? .glowersAudience
    }
}
