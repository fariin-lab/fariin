import SwiftUI
import UIKit

// "Share with" — the sheet that sends a profile link into one or more chats.
//
// ⛔ REDESIGNED 2026-08-21 TO HIS REFERENCE, WHICH HE ASKED TO BE FOLLOWED EXACTLY. Three things
// moved and they are all in the frame he sent:
//
//   • A HEADER ROW, not a search field. A glass search circle on the left, a two-line title in the
//     middle ("Share with" over "Select chats"), a glass share circle on the right. The field only
//     appears when the circle is tapped — the reference opens on faces, not on a keyboard prompt,
//     because the thing you want is nearly always in the first row.
//   • FIVE PER ROW, not four. That is what makes three rows of people fit above the fold, which is
//     the shape of the whole sheet: you see fifteen chats without scrolling.
//   • ONE WIDE BUTTON AT THE BOTTOM, not a row of small circles. Copy Link fills the width.
//
// ⚠️ THE BOTTOM BUTTON HAS A SECOND STATE AND THE REFERENCE CANNOT SHOW IT. His frame has nobody
// selected, so it reads "Copy Link"; the moment a face is picked that button is the only way to
// send, because the redesign removed the send arrow that used to live in the old bottom row. So it
// becomes Send. Without that, picking somebody would do nothing at all.
struct SendContactSheet: View {
    let contactText: String   // e.g. "Chat with Kasim on Fariin: kulan://u/abdi1"
    /// Messages to FORWARD instead of a text (owner 2026-10-21: the selection bar's Forward opens
    /// this sheet too). Re-encrypted for each chat by `ChatService.forwardMessage`, oldest first.
    var forwardMessages: [Message] = []
    var sourceCid: String = ""
    /// A channel post's share (owner 2026-11-12): starts the post's quote and returns its token
    /// (`QuoteStore.start`). Each chat picked gets `contactText` (the post's link) carrying the quote,
    /// so the bubble shows the post: channel photo and name, its words and picture. A quote that
    /// cannot be made (Quotes off, offline) sends the link with its plain card instead.
    var postQuote: (() -> String)? = nil
    /// "Repost to Story" (owner 2026-11-15): set only for a channel post that may become a story
    /// (`PostToStory.eligible`). It is the grid's first circle; the tap closes the sheet and runs this.
    var repostToStory: (() -> Void)? = nil
    /// Customize screenshot (owner 2026-11-13): pictures sent as photo messages instead of a link
    /// (several go as one album). With pictures, the empty-selection button saves them to Photos and
    /// the round share button opens the system sheet with them.
    var pictures: [UIImage] = []
    /// Called as the sheet closes on Send, before the uploads finish, so the page that opened it
    /// can close too. The result still arrives through `onSent`.
    var onDispatched: () -> Void = {}
    /// A file the round share button hands to the system sheet instead of the link (the video
    /// viewer's Share, owner 2026-11-14). Nil = the link or the pictures, as before.
    var systemShareFile: URL? = nil
    /// False hides the round share button (a chat with No Saving on).
    var allowsSystemShare = true
    /// With nothing picked the wide button runs this as "Save to Photos" (the video viewer).
    var saveToPhotos: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var repo = ConversationsRepository.shared
    @State private var query = ""
    @State private var searching = false
    @State private var selected = Set<String>()
    @State private var sending = false
    @State private var slowNote: String?
    @State private var showSystemShare = false
    /// The grid's own width, so the bottom button can line its edges up with the avatar circles
    /// rather than with the page margin. See `sideInset`.
    @State private var gridWidth: CGFloat = 0
    @FocusState private var searchFocused: Bool
    /// Which height the sheet is at. Half by default; the search takes it to full and the X puts it
    /// back. See the note on `presentationDetents`.
    @State private var detent: PresentationDetent = .medium
    /// Told what was sent and to whom, so the page underneath can say so. The sheet does not show it
    /// itself — it is closing, and a message that leaves with the thing it is about is not a message.
    var onSent: (String) -> Void = { _ in }
    /// How the link left, for callers that count shares: "copy_link" (Copy Link), "chat" (a send that
    /// reached at least one chat), "external" (the system share sheet finished). Not called when the
    /// sheet closes with nothing shared.
    var onShared: (String) -> Void = { _ in }

    /// ⛔ LIGHT MODE NEEDS DIFFERENT PAINT ON THE QUIET BUTTON, and this is the risk I flagged when
    /// the fill went from a blue wash to a neutral one (owner 2026-08-22: "in dark mode it is good,
    /// in light mode the grey I cannot see very well… also make the text black").
    ///
    /// White on a translucent wash works over a dark sheet and disappears over a light one — the
    /// wash has no colour of its own to push against. So light mode gets a fill with real presence
    /// and ink to match it, and dark mode keeps exactly what he already approved.
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var me: String { AuthService.shared.uid ?? "" }

    private var people: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = repo.conversations.filter { ((Flags.groupsEnabled && $0.isGroup) || !$0.otherUid(me).isEmpty) && !$0.isCleared(me) && (Flags.groupsEnabled || !$0.isGroup) }
            // Same two exclusions as the forward picker (audit, 2026-09-24): no blocked person, and
            // no demo chat, whose id is not a real conversation.
            .filter { !$0.isBlockedByMe(me) && !DemoMode.isDemoConversation($0.id) }
            // Only where I can post (owner 2026-10-31), the forward picker's rule.
            .filter { $0.canPostHere(me) }
            // 2026-09-24 decision D10: no incoming request I have not answered; sending the link
            // into it would accept it silently.
            .filter { MessageRequests.stance($0, myUid: me) != .incoming }
        return (q.isEmpty ? list : list.filter { $0.displayName(me).lowercased().contains(q) })
            .sorted { $0.displayUpdatedAt(me) > $1.displayUpdatedAt(me) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // ⛔ SEARCHING REPLACES THE HEADER, IT NO LONGER SITS UNDER IT — owner, 2026-08-23: "top
            // header only show seatch bae and X button".
            //
            // The title and the share circle are not useful while somebody is typing a name, and on
            // a half sheet they were costing a whole row of faces to say "Share with / Select
            // chats" over a keyboard. One row in, one row out.
            if searching { searchHeader.transition(.opacity) } else { header.transition(.opacity) }
            peopleGrid
            // ⚠️ GONE WHILE THE KEYBOARD IS UP (owner 2026-08-22). The sheet is lifted above the
            // keys as one piece, so this button was not hidden BY the keyboard — it was parked on
            // top of it, eating the room the search results need while you are still typing.
            //
            // Safe to drop rather than disable: picking anybody goes through `toggle(_:)`, which
            // already resigns the field for exactly this reason, so the moment the button has
            // something to send the keyboard is on its way down and the button is on its way back.
            if !searchFocused {
                bottomButton.transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: searching)
        .animation(.easeOut(duration: 0.2), value: searchFocused)
        // ⛔ NO `presentationBackground` AT ALL, AND THE ABSENCE IS THE FIX.
        //
        // This line has now been `.regularMaterial` (read as grey), then `.ultraThinMaterial` (still
        // read as grey), and the reason neither worked is that BOTH of them replace the sheet's own
        // chrome. A system sheet on iOS 26 already draws Liquid Glass; setting any background at all
        // — material or colour — takes that away and paints a flat pane where the glass was. Two
        // rounds of picking a thinner material were two rounds of choosing between shades of the
        // wrong thing.
        //
        // His instruction, 2026-08-21: "make it liquid glass exactly like chat wallpaper sheet". So
        // the answer is literally what that sheet does — `WallpaperPickerSheet` sets no presentation
        // background whatsoever, keeps `.presentationDragIndicator(.visible)`, and lets the system
        // own the surface. Copied here by deleting rather than by adding.
        //
        // ⚠️ DO NOT PUT A MATERIAL BACK TO "FIX" CONTRAST. If the names are ever hard to read over a
        // busy photograph, the fix is on the labels (a shadow), not on the surface — covering the
        // glass is what he has rejected twice.
        // ⛔ THE SEARCH OWNS THE HEIGHT — owner, 2026-08-23: "when i click search button open full
        // sheet … when i click x sheet make how its begire like 50%".
        //
        // ⚠️ THE DETENT HAS TO BE BOUND, not just listed. Both sizes were already offered and the
        // sheet simply stayed wherever the finger had left it, so tapping search on a half sheet
        // put a keyboard over two thirds of what was left. `selection:` is the only way to say
        // WHICH of them is in force. It stays two-way, so dragging the grabber still works and the
        // value follows it.
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(sending)
        // The profile card is built while he is still choosing who to send it to, so Send has
        // nothing to wait for. The service keeps it, and `sendAll` asks for the same one.
        .task { _ = await cardPreview() }
        // ⛔ NO SPINNER (owner 2026-08-22: "when I send, it is loading — no need loading"). A wheel
        // over the faces said "wait" for something nobody is waiting on: the sheet is about to close
        // and the sending is the app's problem, not his. The confirmation now arrives afterwards, on
        // the page he lands back on, which is where it is actually read — see `onSent`.
        //
        // `sending` still guards the button and the drag-to-dismiss, so a double tap cannot send
        // twice; it simply no longer draws anything.
        .sheet(isPresented: $showSystemShare) { SystemShareSheet(items: systemShareFile.map { [$0] as [Any] } ?? (pictures.isEmpty ? [link] as [Any] : pictures as [Any]), onCompleted: { onShared("external") }) }
        .alert("Slow mode", isPresented: Binding(get: { slowNote != nil }, set: { if !$0 { slowNote = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(slowNote ?? "") }
    }

    // MARK: - Header

    /// Search · title · share. The two circles are the same size and the same glass, so the title
    /// sits centred between two equal weights rather than being pushed off by one heavy corner.
    private var header: some View {
        ZStack {
            VStack(spacing: 1) {
                Text("Share with").font(.system(size: 17, weight: .semibold))
                Text("Select chats").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            HStack {
                circleButton("magnifyingglass") { openSearch() }
                Spacer()
                if allowsSystemShare {
                    circleButton(pictures.isEmpty && systemShareFile == nil ? "ic_link_share" : "ic_share_up") { showSystemShare = true }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private func openSearch() {
        searching = true
        detent = .large
        searchFocused = true
    }

    /// ⚠️ THE KEYBOARD GOES DOWN BEFORE THE SHEET COMES DOWN, and the order is his report: "when i
    /// click x … clos ekeybaod". A sheet shrinking to half with the keys still up would leave the
    /// grid squeezed into whatever is left of it for the length of the animation.
    private func closeSearch() {
        searchFocused = false
        query = ""
        searching = false
        detent = .medium
    }

    private func circleButton(_ icon: String, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(glyph: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 48, height: 48)
                .liquidGlass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    /// The whole header while searching: the field and the way out, nothing else.
    ///
    /// ⚠️ 48 TALL, WHICH IS THE X BESIDE IT (his numbers, and they are one number). The field was 40
    /// against a 48pt circle, so the row had two different heights in it and the pill sat visibly
    /// short of the button it shares a line with. Matching them is also what makes this a control
    /// row rather than a field with a button parked next to it.
    private var searchHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.system(size: 16))
            .padding(.horizontal, 16)
            .frame(height: 48)
            .liquidGlass(Capsule())

            circleButton("xmark") { closeSearch() }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    // MARK: - The people

    /// ⛔ FOUR ACROSS (his order, 2026-08-21). It was five, counted off his own earlier reference
    /// frame, and he has changed it having seen ours at the reference's real 60pt avatar.
    ///
    /// The two decisions are connected and that is worth saying: at five, a 60pt avatar left about
    /// 3pt of slack per side and the faces nearly touched. At four the cell is roughly 84pt, so the
    /// same 60pt avatar sits with about 12pt either side — which is close to what the reference's
    /// own grid gives it. The avatar size does NOT change with this; `face` stays 60 and `sideInset`
    /// re-derives itself, so the first face still lines up under the header's search button.
    private static let perRow = 4
    // `.top` (owner 2026-11-15): a two-line name ("Repost to Story", "Annas Duldheer") centred its
    // tile in the row, lifting that circle above its neighbours. Tops aligned: every circle on one
    // line, the longer name hangs below.
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: gutter, alignment: .top), count: perRow)
    private static let gutter: CGFloat = 8
    private static let pageInset: CGFloat = 16

    /// ⛔ 60. THEIR NUMBER, FLAT, AND THE 52 THAT STOOD HERE WAS REASONED FROM A LAYOUT THEY DO NOT USE.
    ///
    /// The note this replaces argued that their 60pt avatar lives in an 86pt cell, that the avatar is
    /// therefore 0.70 of its cell, and that five across on a 393pt phone leaves only 66pt of cell — so
    /// holding the RATIO meant shrinking the avatar to 52. Every one of those numbers is real. The
    /// conclusion still does not follow, because their cell has two avatar frames and the reasoning
    /// only ever looked at one:
    ///
    ///     let iconFrame = CGRect(x: 13.0, y: 4.0, width: 60.0, height: 60.0)                 // 86pt cell
    ///     let iconFrame = CGRect(x: (bounds.width - 60.0) / 2.0, y: 4.0, width: 60.0, height: 60.0)
    ///
    /// The second is the one that runs when the cell is not 86 wide, and it CENTRES a 60pt avatar in
    /// whatever width it is given. The size is a constant in both. So their avatar does not scale with
    /// the cell at all, the 0.70 ratio is an artifact of one particular width, and five across on a
    /// phone gives them exactly what it gives us: 60pt faces with the slack spent on the gaps.
    ///
    /// Owner, 2026-08-21, holding the two sheets side by side: "avatars look too small, I think it is
    /// 60pt, check first". He was right, and this is the check.
    ///
    /// The name is 11pt regular and the gap is 4pt, which ARE their numbers exactly, and `sideInset`
    /// re-derives itself from this constant so the first face still lines up with the header button.
    private static let face: CGFloat = 64   // owner 2026-08-22, up from 60

    private var peopleGrid: some View {
        // THE ORDER IS THE CHAT LIST'S: `people` sorts on `displayUpdatedAt`, the same key MainShell
        // sorts the chat list by, so the most recent conversation is first here for the same reason
        // it is first there. Not alphabetical, not arbitrary.
        ScrollView {
            LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 16) {
                // First, before any chat, and not among search results (it is not a chat).
                if let repostToStory, query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button {
                        dismiss()
                        repostToStory()
                    } label: { repostTile }
                    .buttonStyle(.plain)
                    .disabled(sending)
                }
                ForEach(people) { c in
                    Button { toggle(c.id) } label: { personTile(c) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Self.pageInset)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { gridWidth = $0 }
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .modifier(NoBottomScrollEdge())
    }

    /// ⛔ NO WHITE BAND ABOVE THE BUTTON (owner 2026-11-06: "a white bar directly behind Copy Link;
    /// the faces go under it"). iOS 26 draws a soft fade at a scroll view's edge; at the bottom of this
    /// grid it read as a white bar with the faces sliding beneath it. The grid simply ends there now.
    private struct NoBottomScrollEdge: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 26.0, *) {
                content.scrollEdgeEffectHidden(true, for: .bottom)
            } else {
                content
            }
        }
    }

    /// "Repost to Story": a face-sized circle named in two lines in the same type as the chats beside it.
    /// ⛔ OWNER 2026-11-15 (screenshot): the plain grey of a chat with no photo, NO coloured ring, and
    /// the app's own add-story drawing (`ic_stories`, the one profiles and channels use for Add Story).
    private var repostTile: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(AvatarPalette.placeholderFill)
                // Owner 2026-11-15: the same mark as the channel page's add-story button.
                Image("ic_new_story")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    // 0.62 (owner 2026-11-15, "icon looks small"): the drawing carries its own
                    // clear margin, so 0.4 read far smaller than the placeholder person beside it.
                    .frame(width: Self.face * 0.62, height: Self.face * 0.62)
                    .foregroundStyle(.white)
            }
            .frame(width: Self.face, height: Self.face)
            Text("Repost to\nStory")
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .lineLimit(2).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Repost to Story")
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private func personTile(_ c: Conversation) -> some View {
        let picked = selected.contains(c.id)
        VStack(spacing: 4) {   // their gap, from source: avatar, 4pt, name
            ZStack(alignment: .bottomTrailing) {
                // A channel in its own shape, with the megaphone when it has no photo (owner
                // 2026-10-30: the share grid drew channels round, one with a person's silhouette).
                AvatarView(name: c.displayName(me), photoUrl: c.displayPhoto(me), size: Self.face)
                    .avatarSquircle(c.isChannel)
                    .overlay {
                        // The ring is the selection, not a tick floating over a face.
                        if c.isChannel {
                            SquircleShape().strokeBorder(picked ? Color.fariinAction : .clear, lineWidth: 3)
                        } else {
                            Circle().strokeBorder(picked ? Color.fariinAction : .clear, lineWidth: 3)
                        }
                    }
                if picked {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.onFariinAction, Color.fariinAction)
                        .offset(x: 2, y: 2)
                }
            }
            .frame(width: Self.face, height: Self.face)
            HStack(spacing: 2) {
                Text(c.displayName(me))
                    // ⚠️ 13, UP FROM 11 — AND I TOOK IT THE WRONG WAY FIRST. His "also name add size"
                    // alongside the 64pt avatars meant make it BIGGER; I read it as "add a small
                    // size" and took it to 10, which is what he then could not read (2026-08-22).
                    //
                    // A name under a 64pt face is not a caption to be tucked away, it is the only
                    // thing telling you who you are about to send to.
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(2).multilineTextAlignment(.center)
                if !c.isGroup { VerifiedMark(uid: c.otherUid(me), size: 9) }
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    // MARK: - The one button

    /// ⛔ WHERE THE AVATARS ACTUALLY START, which is not where the page margin is.
    ///
    /// His second note: the Copy Link button's left and right edges must line up with the circles
    /// above it. They did not, and the reason is that a `.flexible()` column is wider than the
    /// avatar in it — the first face is centred in its cell, so it begins a few points inside the
    /// margin the grid itself is padded to. A button padded to the same 16 therefore reaches past
    /// every circle above it on both sides.
    ///
    /// The gap is the cell's own leftover, halved. Measured rather than assumed: the grid reports
    /// its width and the cell is that width less the two page insets and the four gutters, over
    /// five — the same arithmetic `columns` performs, from the same numbers, so the two cannot drift.
    private var sideInset: CGFloat {
        guard gridWidth > 0 else { return Self.pageInset }
        // Derived from `perRow` rather than written out, because this arithmetic and `columns` have
        // to agree and they drifted the last time the count changed by hand.
        let cell = (gridWidth - Self.pageInset * 2 - Self.gutter * CGFloat(Self.perRow - 1)) / CGFloat(Self.perRow)
        return Self.pageInset + max(0, (cell - Self.face) / 2)
    }

    /// ⛔ ONE WIDE BUTTON, which in his frame says Copy Link. It says Send once anybody is picked,
    /// because the redesign took away the row of small circles that used to hold the send arrow and
    /// this is now the only way to send — a selection with no way to act on it is worse than either
    /// design. Tinted rather than grey when it sends, so the two states are not one button that
    /// silently changed its mind.
    private var bottomButton: some View {
        Button {
            if !selected.isEmpty { Task { await sendAll() } }
            else if let saveToPhotos { dismiss(); saveToPhotos() }
            else if pictures.isEmpty { copyLink() }
            else { savePictures() }
        } label: {
            Text(selected.isEmpty ? (idleIsEmpty ? "Select chats"
                                     : pictures.isEmpty && saveToPhotos == nil ? "Copy Link" : "Save to Photos")
                                  : "Send to \(selected.count)")
                .font(.system(size: 17, weight: .semibold))
                // ⛔ WHITE IN BOTH STATES (his order, 2026-08-21). It was the accent colour while
                // nothing was picked, which made "Copy Link" the only blue text on a sheet whose
                // every other label is white — it read as a link inside a button rather than as the
                // button's own title. The tinted fill behind it already says the button is the
                // quieter of the two states; the text does not have to say it twice.
                // Black on the light-mode Copy Link, white everywhere else — on the blue Send in
                // both themes, and on the dark-mode wash his 2026-08-21 white-text rule was about.
                .foregroundStyle(Color.onFariinAction)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                // ⛔ GREY WHILE IT COPIES, BLUE ONCE IT SENDS (owner 2026-08-22: "make it grey
                // after select, send button blue, don't touch that"). The quiet state was a wash of
                // the accent colour, which made the resting button a paler version of the acting one
                // — two blues saying different things. A neutral wash says "this is the other thing
                // you could do" without borrowing the send button's meaning.
                //
                // `tertiarySystemFill` rather than a grey of ours: it is the system's own wash for
                // exactly this, it follows the theme, and it carries the same visual weight as the
                // 0.14 it replaces, so nothing but the hue changes.
                // ⚠️ `systemGray3`, TWO STEPS DARKER THAN MY FIRST ANSWER (owner 2026-08-22: "that
                // button you made too white, make it grey"). `systemGray5` is 229 of 255 — a grey on
                // paper, and effectively white against the pale glass this sheet actually sits on.
                // The sheet's own tint is what decides whether a light grey reads as grey at all, and
                // it does not. 199 does.
                //
                // Dark keeps the system's own wash, which reads perfectly well there and is what he
                // signed off.
                // The one action colour in both states (owner 2026-10-31: black, white at night).
                .background(Color.fariinAction, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(sending || (selected.isEmpty && idleIsEmpty))
        .animation(.easeOut(duration: 0.18), value: selected.isEmpty)
        // ⛔ THE AVATARS EDGES, NOT THE PAGE MARGIN. See sideInset above.
        .padding(.horizontal, sideInset)
        .padding(.top, 4)
        .padding(.bottom, 14)
    }

    /// Nothing picked and nothing to copy or save (a forward with no link, No Saving on): the wide
    /// button waits for a chat instead of copying an empty link.
    private var idleIsEmpty: Bool {
        contactText.isEmpty && pictures.isEmpty && saveToPhotos == nil
    }

    /// ⛔ COPY CLOSES THE SHEET — owner 2026-10-15: "when I tap Copy, the sheet should close by
    /// itself". As the reference's share sheet does: copy, close, and say so on the page underneath
    /// with the same notice a send uses, rather than a "Copied" label on a sheet still in the way.
    private func copyLink() {
        UIPasteboard.general.string = link
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
        onSent("Link copied.")
        onShared("copy_link")
    }

    /// Customize screenshot (owner 2026-11-13): nothing picked, so the button keeps the pictures.
    /// The sheet closes; the editor under it stays open, and the Photos result is its own toast.
    private func savePictures() {
        let images = pictures
        dismiss()
        Task { await ScreenshotExporter.save(images) }
    }

    /// Just the url. `contactText` is the sentence that goes into a CHAT bubble; a clipboard or
    /// another app wants the link on its own, or whoever pastes it gets our sentence too.
    private var link: String {
        contactText.split(separator: " ").last.map(String.init) ?? contactText
    }

    private func toggle(_ id: String) {
        // ⚠️ AND IT DROPS THE KEYBOARD. Send lives in the button the keyboard hides, so picking
        // somebody while searching would otherwise select them into a control you cannot see.
        // Tapping a face means you have found who you were looking for; the search is over.
        searchFocused = false
        if selected.contains(id) { selected.remove(id); return }
        // Slow mode (groups audit review 2026-10-26): several forwards are several messages, and the
        // server removes any inside the wait, so the group is refused here instead.
        if let c = repo.conversations.first(where: { $0.id == id }), c.slowsMember(me) {
            let wait = c.slowWaitFromSummary(me, now: Date().timeIntervalSince1970 * 1000)
            if forwardMessages.count > 1 { slowNote = "Slow mode is on in \(c.displayName(me)). Forward one message at a time."; return }
            if wait > 0 { slowNote = "Slow mode is on in \(c.displayName(me)). You can send your next message in \(Conversation.slowWaitText(wait))."; return }   // audit A13
        }
        selected.insert(id)
    }

    private func sendAll() async {
        // The button's `.disabled(sending)` only lands on the next frame; two quick taps could both
        // get here first and send the link twice to everyone picked (audit, 2026-09-24).
        guard !sending else { return }
        sending = true
        // The first name is captured BEFORE the sending, while the selection is still whole and in
        // the order the grid shows it — afterwards there is nothing left to name.
        // 2026-09-24 decision D-composer-5: the toast counts the chats it REALLY reached. It named the
        // whole selection even when every send had failed. None reached → the existing failure line.
        let order = selected.compactMap { id in repo.conversations.first { $0.id == id } }
        let text = contactText
        let forwards = forwardMessages.sorted { $0.createdAt < $1.createdAt }
        let src = sourceCid
        let targets: [(cid: String, group: [String]?)] = selected.map { cid in
            let conv = repo.conversations.first { $0.id == cid }
            return (cid: cid, group: conv?.isGroup == true ? conv?.users : nil)
        }
        // ⛔ THE SHEET CLOSES NOW, THE SENDING HAPPENS BEHIND IT — owner, 2026-09-30: "when I send
        // Share Profile it is taking time". The sheet used to stay up until the card had been built
        // and every chat had answered, one after another. His own 2026-08-22 ruling already says
        // the sending is the app's problem and the confirmation is read on the page he lands back
        // on; this makes the sheet behave that way. The toast still reports what really arrived.
        dismiss()
        onDispatched()
        // Pictures (owner 2026-11-13): encoded once here, then the same bytes go to every chat.
        let photos = pictures.compactMap { $0.jpegData(compressionQuality: 0.92) }
        // The profile card travels with the message, as it does when the same link is typed in a
        // chat (owner, 2026-09-30). Built when the sheet opened, so this is normally a cache read.
        var qid: String? = nil
        if let postQuote { qid = (try? await QuoteStore.shared.made(postQuote()))?.qid }
        let quote = qid
        var card: ChatService.OutgoingLinkPreview? = nil
        if quote == nil { card = await cardPreview() }
        let preview = card
        // Every chat at once: the wait is the slowest one, not all of them added together.
        var reached: [String] = []
        await withTaskGroup(of: String?.self) { tasks in
            for target in targets {
                tasks.addTask {
                    do {
                        if photos.count == 1 {
                            try await ChatService.sendImage(cid: target.cid, data: photos[0], group: target.group)
                        } else if photos.count > 1 {
                            try await ChatService.sendAlbum(cid: target.cid, images: photos, caption: "",
                                                            group: target.group)
                        } else if !forwards.isEmpty {
                            for m in forwards {
                                try await ChatService.forwardMessage(m, from: src, to: target.cid)
                            }
                        } else {
                            try await ChatService.sendText(cid: target.cid, text: text,
                                                           group: target.group, preview: preview, quote: quote)
                        }
                        return target.cid
                    } catch {
                        return nil
                    }
                }
            }
            for await cid in tasks {
                if let cid { reached.append(cid) }
            }
        }
        sending = false
        if reached.isEmpty {
            onSent("Couldn't send. Check your connection and try again.")
        } else {
            let firstName = order.first { reached.contains($0.id) }.map { $0.displayName(me) } ?? "chat"
            onSent(photos.isEmpty ? Self.sentMessage(first: firstName, count: reached.count)
                                  : Self.screenshotSent(first: firstName, count: reached.count))
            onShared("chat")
        }
    }

    /// The card for the profile this sheet shares, or nil when the text carries no https link.
    private func cardPreview() async -> ChatService.OutgoingLinkPreview? {
        guard let url = URL(string: link), url.scheme == "https",
              let draft = await LinkPreviewService.shared.draft(for: url) else { return nil }
        return ChatService.OutgoingLinkPreview(url: draft.url.absoluteString, title: draft.title,
                                               desc: draft.desc, imageJPEG: draft.imageJPEG)
    }

    /// "Link sent to Vzet and 5 other chats." — his wording, 2026-08-22.
    ///
    /// Singular and plural both spelled out rather than an "s" glued on a number: one other chat is
    /// a sentence people read, and "1 other chats" is the kind of thing that makes an app look
    /// unfinished for the sake of one branch.
    /// Customize screenshot (owner 2026-11-13).
    static func screenshotSent(first: String, count: Int) -> String {
        count <= 1 ? "Screenshot sent to \(first)" : "Screenshot sent to \(count) chats"
    }

    static func sentMessage(first: String, count: Int) -> String {
        switch count {
        case ..<1:  return "Link sent."
        case 1:     return "Link sent to \(first)."
        case 2:     return "Link sent to \(first) and 1 other chat."
        default:    return "Link sent to \(first) and \(count - 1) other chats."
        }
    }
}

/// UIActivityViewController bridge. `ShareLink` is a button, and this row needs to PRESENT one from
/// a tap. There is an identical private bridge in `OfficialChatView`; it is private, so this is a
/// second one rather than a shared type nothing else asked for.
struct SystemShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    /// Called when the person finished a share in the sheet (not when it was cancelled).
    var onCompleted: (() -> Void)? = nil
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let onCompleted {
            vc.completionWithItemsHandler = { _, completed, _, _ in
                if completed { onCompleted() }
            }
        }
        return vc
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
