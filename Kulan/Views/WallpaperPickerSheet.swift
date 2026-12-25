import SwiftUI
import PhotosUI
import UIKit

// "Select Theme" sheet, our own look. A native sheet with a row of gradient swatches
// + None (+ a Photos tile when a custom photo is the pick). Picking a swatch LIVE-previews it on the
// chat behind. The bottom button is contextual: "Choose Wallpaper from Photos" when nothing new is
// selected (settled), and morphs to "Apply Wallpaper" — tinted with the pick's own colour — the
// moment you choose a DIFFERENT wallpaper. On open it auto-scrolls to the wallpaper you're using so
// you can see it selected. Local per-chat only, except in a group (`sharedGroup`, owner 2026-10-18),
// where Apply sets the group's wallpaper for everyone. Closing without applying reverts.
struct WallpaperPickerSheet: View {
    let cid: String
    // Settings > Appearance entry: cid is the DEFAULT slot itself and the one primary button
    // is "Apply For All Chats" (sets the default + clears every per-chat pick). From a chat,
    // the primary Apply stays per-chat and a smaller all-chats button rides under it.
    var globalOnly: Bool = false
    /// owner 2026-10-18: a GROUP's picker, opened only for someone who may change group info.
    /// The tiles preview on this phone alone; Apply and Reset Wallpaper set the group's wallpaper
    /// for every member (`WallpaperStore.publishGroupWallpaper`). The chat colour stays per phone.
    var sharedGroup: Bool = false
    /// A channel: posts are drawn plain, so Bubble Styles shows greyed out and can't be picked
    /// (owner 2026-11-07: "the user must feel it can't be used").
    var channel: Bool = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private var store: WallpaperStore { .shared }

    @State private var selected: ChatWallpaper
    @State private var selectedColor: ChatColorSpec?   // live-preview bubble colour (not saved until Apply)
    @State private var committed = false          // Apply pressed → keep it; otherwise revert on close
    @State private var photoItem: PhotosPickerItem?
    @State private var showCustomColor = false    // "+" → Custom Color editor
    /// ⛔ THE SECOND BUTTON WAITS FOR THE SHEET — owner, 2026-09-27: picking a wallpaper for the first
    /// time, the Chat Color row jumped up over the wallpapers. The pending change grows the detent by
    /// 44 AND the bar by 40 ("Apply For All Chats" under "Apply Wallpaper"), but the bar grows at once
    /// while the sheet is still animating up, so for that moment the 40 came out of the rows above it.
    /// "Apply Wallpaper" takes the Photos button's place at once (same 50pt, nothing moves); this row
    /// arrives once the sheet has grown into the room for it. It leaves at once, which only gives the
    /// rows more room while the sheet shrinks.
    @State private var showAllChatsRow = false
    private var colorStore: ChatColorStore { .shared }
    /// The Bubble Styles row (owner 2026-11-07, "also here add Bubble Styles"). A tap here saves at
    /// once, as Save does on the full page.
    /// ⛔ THIS CHAT ONLY (owner 2026-11-07: a style picked in a friend's chat changed every chat).
    /// The row and its "See all" read and write this chat's own pick (`BubbleStyles.chatKey`);
    /// `globalStyleId` is the all-chats default it falls back to (Settings > Appearance).
    @AppStorage(BubbleStyles.key) private var globalStyleId = ""
    @AppStorage private var chatStyleId: String
    /// The style in effect in this chat: its own pick, else the default ("none" = Default here).
    private var bubbleStyleId: String {
        if globalOnly { return globalStyleId }
        if chatStyleId.isEmpty { return globalStyleId }
        return chatStyleId == BubbleStyles.noneId ? "" : chatStyleId
    }
    @State private var showBubbleStyles = false
    /// ⛔ A COLOUR AND A PICTURE STYLE NEVER BOTH APPLY (owner 2026-11-07: "picking a colour changes
    /// nothing, the bubbles keep the picture style"). A colour circle tapped while a style is on
    /// clears the style on Apply, as Default does in Bubble Styles; a style picked afterwards brings
    /// it back. Closing without Apply keeps the style.
    @State private var colourTapped = false
    private var hasActiveStyle: Bool { BubbleStyles.find(bubbleStyleId) != nil }
    private var clearsStyle: Bool { colourTapped && hasActiveStyle }
    /// Not in a group or a channel (owner 2026-11-07): their wallpaper sheet is the shared wallpaper only.
    private var showsBubbleRow: Bool { !globalOnly && !sharedGroup && !channel && BubbleStyles.shown }
    /// What the Bubble Styles row adds to the sheet's fixed height.
    private static let bubbleRowHeight: CGFloat = 100
    /// What the Bubble Color row takes: its label (20) + 8 + the 52pt circles with 2 above and below
    /// (56) + the body's 16pt spacing above it.
    private static let colorRowHeight: CGFloat = 100
    // The wallpaper/colour in use when the sheet OPENED — must be @State: the live preview writes to the
    // observed store, which re-creates this struct, and a plain `let` re-captured the PREVIEWED value as
    // "original" (hasPendingChange went false → no Apply button, closes acted like auto-apply).
    @State private var original: ChatWallpaper
    @State private var originalColor: ChatColorSpec?

    /// Did this chat have its OWN wallpaper when the sheet opened, or was it inheriting the
    /// all-chats default? `wallpaper(for:)` answers with the resolved value either way, so cancelling
    /// used to write that resolved value back as a per-chat pick — pinning today's default onto a
    /// chat that had no override, and losing the difference between "none set" and "set to this"
    /// (audit). Recorded here so the cancel path can restore the real state.
    private let hadOwnWallpaper: Bool
    /// owner 2026-11-19, Fariin Plus `sharedWallpaper`: this one-to-one chat shows a wallpaper set
    /// for BOTH people. Tiles preview in memory (as in a group); applying one's own, or Reset, means
    /// "use my own" here (`WallpaperStore.useOwnWallpaper`); closing changes nothing.
    private let pairPreview: Bool
    /// The Fariin Plus page, from "Set for Both" when this account may see Plus but has no Plus.
    @State private var showPlusPage = false
    /// The Fariin Plus note for a locked picture style tapped in the Bubble Styles row (the same
    /// note the See all page shows).
    @State private var pictureNote = false
    init(cid: String, globalOnly: Bool = false, sharedGroup: Bool = false, channel: Bool = false) {
        self.cid = cid
        self.globalOnly = globalOnly
        self.sharedGroup = sharedGroup && !globalOnly
        self.channel = channel
        self.pairPreview = !globalOnly && !sharedGroup && !channel && WallpaperStore.shared.pairApplying(cid) != nil
        self.hadOwnWallpaper = WallpaperStore.shared.hasOwnPick(for: cid)   // not the group's shared copy
        _chatStyleId = AppStorage(wrappedValue: "", BubbleStyles.chatKey(cid))
        let cur = WallpaperStore.shared.chosenWallpaper(for: cid)
        _selected = State(initialValue: cur)
        _original = State(initialValue: cur)
        // The chat's OWN pick, nil = Auto — not the resolved colour, which would turn "following the
        // wallpaper" into a fixed copy of today's colour the moment Apply or Cancel wrote it back.
        let col = ChatColorStore.shared.chosenColor(for: cid)
        _selectedColor = State(initialValue: col)
        _originalColor = State(initialValue: col)
        _originalStyleId = State(initialValue: UserDefaults.standard.string(forKey: BubbleStyles.chatKey(cid)) ?? "")
    }

    /// ⛔ A BUBBLE STYLE WAITS FOR APPLY TOO (owner 2026-11-13: picking a bubble style showed no
    /// Apply button). A tap on the strip wrote the chat's style at once, so nothing looked pending
    /// and the bottom stayed "Choose Wallpaper from Photos". The pick still previews live on the
    /// chat behind; it now counts as a pending change, Apply keeps it, and closing without Apply
    /// puts the style that was on when the sheet opened back, as the wallpaper and colour do.
    @State private var originalStyleId: String
    private var styleChanged: Bool { !globalOnly && !sharedGroup && chatStyleId != originalStyleId }

    private var dark: Bool { scheme == .dark }
    // A pending change if the wallpaper, the bubble colour or the bubble style differs from what was
    // in use on open.
    private var hasPendingChange: Bool {
        selected != original || selectedColor?.stored != originalColor?.stored || clearsStyle || styleChanged
    }

    /// Apply's half for the bubble style: a colour was picked, so the style goes back to Default.
    /// In a chat that is this chat's explicit "none"; the all-chats style is left alone.
    private func clearStyleIfColourPicked() {
        guard clearsStyle else { return }
        if globalOnly { globalStyleId = "" } else { chatStyleId = BubbleStyles.noneId }
    }

    // Stable id per selection, for the auto-scroll on open.
    private func tileID(_ w: ChatWallpaper) -> String {
        switch w {
        case .none:            return "none"
        case .gradient(let g): return g
        case .photo(let id):   return "p-\(id)"
        case .color(let hex):  return "c-\(hex)"
        case .preset(let id):  return "b-\(id)"
        case .animated(let id): return "a-\(id)"
        }
    }

    // The vivid colour of the current pick → the Apply button's Liquid Glass tint.
    // A photo has no representative colour, so it uses a fixed brand blue — Theme.accent is
    // white in dark mode, which made the Apply button a white capsule with invisible white text.
    private var applyTint: Color {
        switch selected {
        case .gradient(let id): return ChatWallpapers.gradient(id)?.tint ?? Color(hex: 0x3DA1FD)
        case .photo, .preset, .animated: return Color(hex: 0x3DA1FD)
        case .color(let hex):   return Color(hex: hex)
        case .none:             return selectedColor?.swatch ?? Color.secondary   // colour-only change → tint with it
        }
    }

    var body: some View {
        // Observe the store's version so picking a DIFFERENT photo re-renders the tile (the photo
        // caches are observation-ignored, and `selected` stays .photo, so without this the tile kept
        // showing the first photo). Keyed on the photo id below so the Image reloads too.
        let _ = store.version
        // The detent is a fixed number; a phone held sideways (or a short iPad window) can be
        // shorter than it, and the rows were cut off. Exactly the old stack when it fits, the same
        // stack scrolling when it does not.
        ViewThatFits(in: .vertical) {
            pickerStack.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { pickerStack }.scrollBounceBehavior(.basedOnSize)
        }
        // ⛔ THE HEADER IS A TOP BAR FOR THE SAME REASON THE BUTTONS ARE A BOTTOM ONE — owner,
        // 2026-09-02, ringing the ✕ and Reset and sending the rule a fourth time: content inside the
        // safe area is APP CONTENT; edge-attached chrome is a SYSTEM BAR. The ✕ and Reset are chrome
        // — they act on the sheet, not on anything in it — and they were the first row of a VStack,
        // which is app content wearing a system control's clothes.
        //
        // ⚠️ AND IT IS WHY THE GRABBER GAP STOPS BEING A NUMBER. The 8 that was here was clearing the
        // system's own drag indicator by hand. `safeAreaBar` places the bar under it.
        // ⛔ THE HEADER IS ORDINARY CONTENT AGAIN — owner, 2026-09-11: "chat wallpaper sheet looks
        // different, the header sheet and other areas look different, fix, and also give space
        // between wallpaper and the header sheet".
        //
        // ⚠️ THIS IS THE COST OF MAKING THE SHEET CLEAR, and the two changes are one story. While
        // the sheet had a surface, a top BAR and the body sat on the same ground and read as one
        // thing. With `presentationBackground(.clear)` the body has no ground at all — so the bar,
        // which brings its own, became the only lit band on the screen. That band is what he has
        // ringed: not a colour anybody chose, but the one piece of this sheet still carrying a
        // material after the rest stopped.
        //
        // ⚠️ AND IT REVERSES HIS 2026-09-02 RULING that this header is a system bar rather than the
        // first row of a stack. That ruling was right for a sheet with a surface and is wrong for a
        // clear one; he is looking at the clear one. The note on `header` is kept as history.
        //
        // `safeAreaInset` keeps the header pinned to the top edge and out of the scrolling content —
        // so nothing about where it sits changes — while drawing no background of its own, which is
        // what makes the whole sheet one surface again.
        .safeAreaInset(edge: .top, spacing: 0) { header }
        // ⛔ THE BUTTON IS SYSTEM CHROME, SO IT SITS WHERE SYSTEM CHROME SITS — owner,
        // 2026-08-24, third time he has sent the same rule: "use system chrome / edge-attached UI,
        // system-positioned", with the space under Apply Wallpaper circled.
        //
        // ⚠️ AND HIS "29" WAS NEVER AN ARBITRARY NUMBER — I read it as one and got it wrong twice on
        // the attach bar. This app already states the rule, in the composer: a system-positioned
        // control rests at the safe-area line LESS a small dip INTO the indicator band, which is how
        // the system's own bars sit. That dip is `composerRestDip`, 5. On his phone the band is 34,
        // so the resting gap is 29 — his number, derived rather than picked, and device-correct
        // everywhere instead of on one handset.
        //
        // What was here was 12 ON TOP OF the full band, about 46, which is the "still too big" he
        // reported. The old note was right that the indicator must be accounted for and wrong about
        // clearing all of it and then some.
        //
        // ⛔ AND THE ONLY WAY TO SIT WHERE SYSTEM CHROME SITS IS TO BE SYSTEM CHROME — owner,
        // 2026-09-02, sending the rule itself this time: content inside the safe area is APP
        // CONTENT; an edge-attached control is a SYSTEM BAR, system-positioned. Hand-padding the
        // bottom of a VStack is the first thing, however carefully the number is derived, and a
        // derived number was still a number this file was choosing.
        //
        // `safeAreaBar` is the second thing. It hands the buttons to the system as an edge-attached
        // bar: the system decides the rest above the indicator, and the rest of the sheet is inset
        // to clear it. That is the same treatment the tab bar and the composer get, so the gap under
        // Apply Wallpaper now matches them by construction instead of by arithmetic.
        //
        // ⚠️ THE DETENT STILL MEASURES FROM THE BOTTOM OF THE SCREEN and still has to cover the bar,
        // which is why the band term stays in the height below even though nothing pads by it now.
        // The buttons take the same treatment as the header, and for the same reason: a bar's own
        // material is the thing that no longer matches a clear sheet. They stay edge-attached and
        // above the home indicator; only the background they were carrying is gone.
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .onChange(of: hasPendingChange) { _, pending in
            guard pending else { showAllChatsRow = false; return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard hasPendingChange else { return }
                withAnimation(.easeOut(duration: 0.2)) { showAllChatsRow = true }
            }
        }
        // ⛔ THE HEIGHT CAME DOWN 48 — owner, 2026-09-02, ringing the dead band above Apply
        // Wallpaper. Moving both bars out of the VStack did not shrink the sheet with them: a fixed
        // detent is a number, it does not follow its content, so the space the two rows used to
        // occupy inside the stack stayed reserved and showed up as the gap he circled.
        //
        // Recomputed rather than nudged. The old 372 was 8 (grabber pad) + 48 (header) + three 16pt
        // gaps + 54 (button) + 29 (hand-padded bottom) + 185 of strip and colour rows. What is left
        // in the stack is those 185 plus their one 16pt gap; the header and the button are now bars
        // the system measures, and the indicator band comes back as the sheet's own safe area rather
        // than as `bottomChromeGap`, which is why this term is the FULL inset and not the dipped one.
        //
        // ⚠️ 44 apart, not 48: the secondary "Apply For All Chats" row is 34 and its gap is 6, plus
        // the 4 the taller button block adds. Both bases move by the same amount so that stays true.
        // ⚠️ +26 ON BOTH, for the header's new 14 above and 12 below. A fixed detent does not follow
        // its content, so padding the bar without paying for it here would just take the room out of
        // the wallpaper strip — which is the half of his report about the tiles being cut off.
        // ⚠️ +10 ON BOTH, FOR THE HEADER'S NEW GAP. A fixed detent does not follow its content, so
        // the 10 points the header's bottom padding just gained (12 → 22) would otherwise be taken
        // out of the wallpaper strip rather than added to the sheet — which is the half of his
        // 2026-09-02 report about the tiles being cut off, and the same arithmetic as the +26 that
        // note records.
        // One height now: the in-chat sheet has no second row under Apply (see the button block).
        // The Bubble Styles row (in a chat only) adds its own height.
        // A channel has no Bubble Color row (see the body), so its height comes off too (owner
        // 2026-11-10: an empty band sat between the wallpapers and the button).
        .presentationDetents([.height(355 - (channel ? Self.colorRowHeight : 0)
                                      + (showsBubbleRow ? Self.bubbleRowHeight : 0) + Self.bottomInset)])
        .presentationDragIndicator(.visible)
        // ⛔ CLEAR — owner, 2026-09-11: "Chat Wallpaper sheet looks different colors top header and
        // bottom ... that sheet make clear". The system's glass sheet was tinting the two bar bands
        // differently from the body; with no surface at all there is nothing to tint, and the chat
        // behind — wearing the wallpaper being previewed — is the sheet's background. The tiles and
        // buttons are glass of their own, so they keep their shape over whatever is back there.
        //
        // ⚠️ `SendContactSheet` still copies this sheet's OLD look (no background at all) on his
        // 2026-08-21 word; he has not asked for that one to follow.
        .presentationBackground(.clear)
        .sheet(isPresented: $showCustomColor) {
            CustomColorView(cid: cid) { spec in
                colorStore.addCustom(spec)   // save into the reusable custom library (deduped)
                colourTapped = true
                chooseColor(spec)            // live preview, ACTIVE colour not saved until Apply
            }
        }
        .sheet(isPresented: $showBubbleStyles) {
            NavigationStack {
                // This chat's style and colour. A colour saved there is this chat's from then on,
                // so closing this sheet without Apply keeps it (it becomes the "original").
                BubbleStylesPage(cid: cid) { spec in
                    colourTapped = false
                    selectedColor = spec; originalColor = spec
                    originalStyleId = chatStyleId   // the full page's Save keeps its style too
                }
            }
                .presentationDetents([.fraction(BubbleStylesPage.sheetFraction)])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPlusPage) {
            NavigationStack { PlusView(asSheet: true) }
        }
        .alert("Fariin Plus", isPresented: $pictureNote) {
            Button("Learn More") { PlusStore.presentLocked(feature: "pictureBubbles", after: 0.35) }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Picture bubble styles are part of Fariin Plus. Colors stay free for everyone.")
        }
        // Selecting a wallpaper OR a colour LIVE-PREVIEWS it on the chat behind, but nothing is SAVED
        // until Apply. Closing without Apply reverts both to the originals.
        // A one-to-one chat showing a wallpaper set for both (`pairPreview`) previews the same way
        // a group does: in memory, so trying tiles never writes the shared picture as this phone's own.
        .onAppear { if sharedGroup || pairPreview { store.beginGroupEdit(cid) } }
        .onDisappear {
            // A group keeps nothing on the phone: the preview goes, Apply already published.
            if sharedGroup {
                store.endGroupEdit(cid)
                if !committed { colorStore.set(originalColor, for: cid) }
                return
            }
            // The shared one-to-one wallpaper stays as it was unless a button below changed it.
            if pairPreview {
                store.endGroupEdit(cid)
                if !committed {
                    colorStore.set(originalColor, for: cid)
                    if styleChanged { chatStyleId = originalStyleId }
                }
                return
            }
            if !committed {
                // Restore the REAL previous state: a chat that was inheriting the default goes back
                // to inheriting it, instead of gaining a per-chat copy of it (see hadOwnWallpaper).
                if hadOwnWallpaper { store.set(original, for: cid) }
                else { store.clearOverride(for: cid) }
                colorStore.set(originalColor, for: cid)
                if styleChanged { chatStyleId = originalStyleId }   // the strip's pick was a preview
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   // 2026-09-24 audit: decode, downscale, encode and hash OFF the main thread; a
                   // full-size camera photo froze the picker while this ran on it.
                   let prepared = await Task.detached(priority: .userInitiated, operation: {
                       UIImage(data: data).flatMap { WallpaperStore.prepareForLibrary($0) }
                   }).value {
                    await MainActor.run {
                        // Import into the persistent LIBRARY (dedup by content) and select the tile.
                        // The new id differs from `original`, so hasPendingChange is true and the
                        // Apply button ALWAYS appears — including when replacing an active photo
                        // wallpaper with another photo (the old identity-less .photo compared equal
                        // to itself, which is exactly why Apply used to vanish).
                        if let id = store.addPrepared(prepared) { preview(.photo(id)) }
                        photoItem = nil   // reset so re-picking (even the same item) fires again
                    }
                } else {
                    // Audit 2026-09-24: the failure path skipped that reset, so after one photo that
                    // would not load, picking it again did nothing.
                    await MainActor.run { photoItem = nil }
                }
            }
        }
    }

    /// The strip and the rows, between the header and the bottom bar.
    private var pickerStack: some View {
        VStack(spacing: 16) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        noneTile.id("none")
                        // Moving wallpapers (owner 2026-11-06), playing in their tiles. In a group
                        // too (his word): admins set it (server setGroupWallpaper accepts "a:"),
                        // every member sees it; members on older builds see no wallpaper.
                        ForEach(AnimatedWallpapers.listed) { a in animatedTile(a).id("a-\(a.id)") }
                        ForEach(ChatWallpapers.listed) { g in gradientTile(g).id(g.id) }   // built-ins: never deletable
                        // The user's WALLPAPER LIBRARY: every gallery photo ever imported, newest first,
                        // always shown (full history, not just the current one). Long-press → Delete.
                        ForEach(store.libraryIds, id: \.self) { pid in
                            libraryTile(pid).id("p-\(pid)")
                        }
                    }
                    // ⛔ THE LEAD-IN IS SPLIT BETWEEN THE CONTENT AND THE VIEWPORT NOW — owner,
                    // 2026-09-11, ringing both ends of this row: "wallpaper left and right angles,
                    // make like an inner border, fix, make like image 2 — image 2 is not cutting
                    // the corners like this. Only the angles, don't touch other areas."
                    //
                    // ⚠️ ALL TWENTY POINTS USED TO BE ON THE CONTENT, AND CONTENT PADDING SCROLLS
                    // AWAY. It gives a gap before the first tile at rest and nothing at all once the
                    // row has moved — and this row opens ALREADY SCROLLED, to centre whichever
                    // wallpaper is in use. So in practice the first thing he ever sees is a tile
                    // sliced off flat against the sheet's own edge, its rounded corner gone, at both
                    // ends at once. That is the picture he ringed.
                    //
                    // Padding the SCROLL VIEW instead insets the viewport, so the clip happens 16
                    // points in from the sheet and a strip of sheet shows either side however far
                    // the row is scrolled — which is the inner border his reference has. The 4 left
                    // on the content keeps the at-rest gap at the same 20 it has always been, so
                    // nothing about the resting layout moves.
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
                .padding(.horizontal, 16)
                // Open scrolled to the wallpaper currently in use, so it's visible + clearly selected.
                .onAppear {
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(tileID(selected), anchor: .center) }
                    }
                }
                // Picking a photo appends its tile at the far right — scroll to whatever's selected
                // so the chosen photo (or gradient) always scrolls into view.
                .onChange(of: selected) { _, w in
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(tileID(w), anchor: .center) }
                }
            }
            // In a group the colour row works (owner 2026-11-09): the colour is this person's own,
            // kept on their phone; Apply sends nothing to the group (see the bottom bar). In a
            // channel there is no colour row at all (owner 2026-11-09; was greyed out since 11-07).
            if !channel { chatColorSection }
            if showsBubbleRow { bubbleStyleSection }
        }
    }

    // A user-library photo tile: tap to live-preview + select; long-press → native Delete menu.
    // Only library photos are deletable — built-in gradients have no menu at all.
    private func libraryTile(_ pid: String) -> some View {
        tile(isSelected: selected == .photo(pid)) {
            Group {
                if let img = store.libraryImage(pid) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.secondary.opacity(0.12))
                }
            }
        } action: { preview(.photo(pid)) }
        .contextMenu {
            Button(role: .destructive) { deleteLibraryPhoto(pid) } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // Remove a photo from the library. Only the library entry is deleted — if it was the live
    // selection (or the active wallpaper), fall back cleanly so no chat points at a missing file.
    private func deleteLibraryPhoto(_ pid: String) {
        // The store clears every chat and the default that used this photo, so an inherited photo
        // is just gone here and this chat is not pinned to its own "none".
        store.deleteFromLibrary(pid)
        if original == .photo(pid) { original = .none }
        if selected == .photo(pid) {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { selected = original }
            // Drop the live preview: back to the chat's own pick, or to following the default.
            if hadOwnWallpaper { store.set(original, for: cid) } else { store.clearOverride(for: cid) }
        }
    }

    // Something of this chat's own is in use or being tried → offer Reset. Each reset in the menu
    // appears only when there is something of that kind to reset.
    // Nothing to reset once a chat is already on the defaults the resets give (2026-09-28): the
    // default blue, and its own plain wallpaper.
    private var canResetColor: Bool {
        let blue = ChatColors.presets.first
        return (originalColor != nil && originalColor != blue) || (selectedColor != nil && selectedColor != blue)
    }
    private var canResetWallpaper: Bool { (hadOwnWallpaper && original != .none) || selected != original }
    /// A picture style is in effect in this chat (its own, or the all-chats one it follows).
    private var canResetStyle: Bool { !globalOnly && hasActiveStyle }
    private var hasCustom: Bool { canResetColor || canResetWallpaper || canResetStyle }

    private var header: some View {
        ZStack {
            Text("Chat Wallpaper").font(.headline)
            HStack {
                // 48pt Liquid Glass X, top-leading, vertically centred with the title.
                Button { dismiss() } label: {   // X = cancel (onDisappear reverts)
                    Image(systemName: "xmark").font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 48)
                        .liquidGlass(Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                Spacer()
                // Reset back to the default (no wallpaper + default chat color) — only when a custom
                // wallpaper or chat color is set.
                // ⛔ TWO RESETS, AS THE REFERENCE HAS — owner, 2026-09-27: "reset this chat's color,
                // reset this chat's wallpaper". Same Reset capsule; it opens a menu now.
                if canRemoveForBoth {
                    // owner 2026-11-19: the person who set a wallpaper for both may take it off for
                    // both; Reset for Me is this chat's one Reset, as below.
                    Menu {
                        Button { resetChat() } label: { Label("Reset for Me", systemImage: "arrow.counterclockwise") }
                        Button(role: .destructive) { removeForBoth() } label: {
                            Label("Remove for Both", systemImage: "trash")
                        }
                    } label: {
                        Text("Reset").font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                            .frame(height: 48).padding(.horizontal, 18)
                            .liquidGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else if hasCustom && !sharedGroup && !globalOnly {
                    // ⛔ ONE RESET IN A CHAT (owner 2026-11-07): the chat goes back to the app's
                    // default look in one tap, plain wallpaper, no picture style, default colour.
                    Button { resetChat() } label: {
                        Text("Reset").font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                            .frame(height: 48).padding(.horizontal, 18)
                            .liquidGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else if hasCustom {
                    Menu {
                        if canResetColor || canResetStyle {
                            Button { resetColorOnly() } label: { Label("Reset Bubble Color", systemImage: "paintpalette") }
                        }
                        if canResetWallpaper {
                            Button { resetWallpaperOnly() } label: { Label("Reset Wallpaper", systemImage: "photo") }
                        }
                    } label: {
                        Text("Reset").font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                            .frame(height: 48).padding(.horizontal, 18)   // 48pt — matches the X (user spec)
                            .liquidGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        // ⛔ THE BAR NEEDS ITS OWN ROOM — owner, 2026-09-02: "the chat wallpaper sheet header looks
        // broken, the buttons are touching the top edge and the wallpapers below".
        //
        // ⚠️ I ASSUMED `safeAreaBar` WOULD CLEAR THE GRABBER AND IT DOES NOT. Its own note said so
        // in as many words ("the grabber gap stops being a number, safeAreaBar places the bar under
        // it") and that was a guess about a modifier I could not run. The bar is placed at the
        // sheet's edge and its content is exactly its content, so a 48pt button drawn there sits on
        // the sheet's top corner with the drag indicator over it, and its bottom edge is the
        // wallpaper strip's top edge.
        //
        // 14 above clears the indicator; 12 below is the gap the strip should have had all along.
        .padding(.top, 14)
        // ⛔ 22, UP FROM 12 — owner, 2026-09-11: "give space between wallpaper and the header
        // sheet". The tiles were starting straight under the title with the 12 that was measured
        // when this header still had a bar's own material behind it: a band reads as a divider, so
        // 12 was enough to separate two SURFACES. With the sheet clear there is no band, the header
        // and the strip are on one ground, and the only thing keeping them apart is this number.
        //
        // 22 rather than a round 24 so the space above the title (14) and the space below it stay
        // in the ratio a header's own padding should have — the gap under a heading belongs to what
        // follows it, which is the same rule the chat list's section headings are built on.
        .padding(.bottom, 22)
    }

    private func resetToDefault() {
        committed = true                       // persist the reset (don't let onDisappear revert it)
        if sharedGroup {
            store.publishGroupWallpaper(.none, for: cid)
            colorStore.resetChatColor(for: cid)
        } else if globalOnly {
            // Global reset: plain app look everywhere (default cleared + all per-chat picks). The one
            // path that still clears chats' own picks — an explicit "reset all", as the reference has.
            store.applyToAllChats(.none, clearingChatPicks: true)
            colorStore.resetAllColors()
            BubbleStyles.current = nil         // the all-chats bubble style too
        } else {
            store.clearOverride(for: cid)
            colorStore.resetChatColor(for: cid)
        }
        selected = .none; selectedColor = nil
        original = .none; originalColor = nil
        dismiss()
    }

    /// "Reset Bubble Color": this chat's bubbles go back to the app's default BLUE. A wallpaper being
    /// tried is dropped, and the one the chat had is put back as it was (its own, or following Settings).
    ///
    /// ⛔ BLUE, NOT AUTO — owner, 2026-09-28: "when the user resets the chat colour, use blue, the
    /// default colour". Auto on a themed wallpaper is that theme's colour, so a reset to Auto came
    /// back pink on the pink theme (his screenshot). The default blue is the palette's first entry.
    private func resetColorOnly() {
        committed = true
        colorStore.set(ChatColors.presets.first, for: cid)
        // The default bubble, no picture style. Not in a shared group: its sheet has no bubble row,
        // so "Reset Bubble Color" there resets the colour only and leaves the chat's style alone.
        if !globalOnly && !sharedGroup { chatStyleId = BubbleStyles.noneId }
        if sharedGroup { store.endGroupEdit(cid) }   // drop the tried wallpaper; the group's stays
        else if hadOwnWallpaper { store.set(original, for: cid) } else { store.clearOverride(for: cid) }
        dismiss()
    }

    /// "Reset Wallpaper": this chat's background goes PLAIN — the app's own white in light mode and
    /// black in dark (`ChatWallpaper.none`, which draws `Theme.bg`). A colour being tried is dropped;
    /// the chat's chosen colour, or Auto, stays (Auto on plain is blue, see `autoColor`).
    ///
    /// ⛔ PLAIN, NOT "FOLLOW SETTINGS" — owner, 2026-09-28: "when the user resets the wallpaper use
    /// the default: white in light mode, black in dark". It used to clear the chat's own pick, which
    /// put back whatever theme Settings had (the pink pattern, his screenshot).
    private func resetWallpaperOnly() {
        committed = true
        if sharedGroup { store.publishGroupWallpaper(.none, for: cid) }   // plain for the whole group
        else { store.set(.none, for: cid) }
        colorStore.set(originalColor, for: cid)
        dismiss()
    }

    /// The chat's one Reset (owner 2026-11-07): plain wallpaper, as "Reset Wallpaper", and the
    /// bubble back to the app's default, no picture style here (even one set for all chats) and the
    /// chat's colour cleared. The bubble half is `BubbleStyles.resetLook`, the same as the Bubble
    /// Styles page's Reset. On the plain wallpaper the cleared colour draws the default blue.
    private func resetChat() {
        committed = true
        // A wallpaper set for both: Reset is "my own, plain" here; theirs stays as they set it.
        if pairPreview {
            store.endGroupEdit(cid)
            store.useOwnWallpaper(for: cid)
        }
        store.set(.none, for: cid)
        BubbleStyles.resetLook(for: cid)
        selected = .none; selectedColor = nil
        original = .none; originalColor = nil
        colourTapped = false
        dismiss()
    }

    // ── Set for Both (Fariin Plus sharedWallpaper, owner 2026-11-19) ──

    /// A one-to-one chat with someone else, from inside the chat.
    private var pairChat: Bool {
        !globalOnly && !sharedGroup && !channel && SharedWallpaperService.isPairChat(cid)
    }

    /// What "Set for Both" is for this account: `.on` sets it, `.locked` opens the Fariin Plus page,
    /// `.off` (Plus not visible to this account, or the feature off) shows today's one button.
    private var bothState: PlusStore.State {
        pairChat ? PlusStore.shared.state("sharedWallpaper") : .off
    }

    /// The two buttons replace "Apply Wallpaper" only when a new wallpaper is being tried. A colour
    /// or bubble style alone is this phone's own and keeps the one button.
    private var showsBothButtons: Bool {
        bothState != .off && selected != original && selected != .none
    }

    /// The person who set the wallpaper both see may take it off for both.
    private var canRemoveForBoth: Bool {
        guard pairChat, let s = store.pairSharedInfo(cid) else { return false }
        let me = ChatService.uid
        return !me.isEmpty && s.by == me
    }

    /// Apply (or "Set for Me"): the tried wallpaper becomes this phone's own for this chat.
    private func applyHere() {
        committed = true                  // keep the live-previewed wallpaper + colour
        // A colour-only change in a group sends nothing to the group.
        if sharedGroup { if selected != original { store.publishGroupWallpaper(selected, for: cid) } }
        else if pairPreview {
            // Over a wallpaper set for both: a new pick is "use my own" from now on; a colour or
            // style alone leaves the shared one showing.
            store.endGroupEdit(cid)
            if selected != original {
                store.useOwnWallpaper(for: cid)
                store.set(selected, for: cid)
            }
        }
        // A style-only Apply must not turn an inherited wallpaper into this chat's own copy.
        else if selected != original || hadOwnWallpaper { store.set(selected, for: cid) }
        colorStore.set(selectedColor, for: cid)
        clearStyleIfColourPicked()
        dismiss()
    }

    /// "Set for Both": shown at once, sent to the server for both people. This phone's own pick is
    /// left as it was before the sheet opened, so removing the shared one later brings it back.
    private func setForBoth() {
        guard bothState == .on else { PlusStore.presentLocked(feature: "sharedWallpaper"); return }
        committed = true
        store.publishPairWallpaper(selected, for: cid, me: ChatService.uid)   // pending: drawn at once
        if pairPreview { store.endGroupEdit(cid) }
        else if hadOwnWallpaper { store.set(original, for: cid) }
        else { store.clearOverride(for: cid) }
        colorStore.set(selectedColor, for: cid)
        clearStyleIfColourPicked()
        dismiss()
    }

    /// "Remove for Both" (the setter): both phones go back to their own wallpaper.
    private func removeForBoth() {
        committed = true
        if pairPreview { store.endGroupEdit(cid) }
        else if hadOwnWallpaper { store.set(original, for: cid) }
        else { store.clearOverride(for: cid) }
        store.removePairWallpaper(for: cid)
        colorStore.set(originalColor, for: cid)
        if styleChanged { chatStyleId = originalStyleId }
        dismiss()
    }

    private func applyForAllChats() {
        committed = true
        // Every chat without its own pick follows this; the chat it was pressed in joins them. Other
        // chats' own picks are kept (owner, 2026-09-27: a chat's own wallpaper beats the default).
        store.applyToAllChats(selected, alsoFor: cid)
        colorStore.applyToAllChats(selectedColor, alsoFor: cid)
        clearStyleIfColourPicked()
        dismiss()
    }

    // Contextual bottom button: a pending wallpaper/colour change → "Apply Wallpaper" (commits both);
    // otherwise → "Choose Wallpaper from Photos".
    /// The home indicator's strip, read from the window. A sheet's own safe area does not reach a
    /// fixed-height detent's arithmetic, which is what has to know about it here.
    /// ⛔ NOTHING USES THIS ANY MORE and it is kept only as the record of a wrong turn. It computed
    /// where a system-positioned control should rest — the indicator's band less the 5pt dip the
    /// system's own bars take into it — so this file could pad by that number itself. The whole
    /// point of `safeAreaBar` is that the number is not ours to compute; the system rests its own
    /// bar and the sheet's safe area accounts for the band. Reviving this would be re-introducing
    /// the hand-padding it took three of his reports to remove.
    static var bottomChromeGap: CGFloat { max(0, bottomInset - 5) }

    /// The indicator band, read from the window. A sheet's own safe area does not reach a
    /// fixed-height detent's arithmetic, which is what still has to know about it.
    static var bottomInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.bottom }
            .first ?? 0
    }

    @ViewBuilder private var bottomBar: some View {
        Group {
            if hasPendingChange && showsBothButtons {
                // owner 2026-11-19 (Fariin Plus sharedWallpaper): no switch; two buttons where Apply
                // was. "Set for Me" is Apply; "Set for Both" gives the other person the same one.
                HStack(spacing: 10) {
                    Button { applyHere() } label: {
                        Text("Set for Me")
                            .fontWeight(.semibold).font(.system(size: 17))
                            .foregroundStyle(Color.primary)
                            .frame(maxWidth: .infinity).frame(height: 50)
                            .liquidGlass(Capsule(), interactive: true)
                    }
                    Button { setForBoth() } label: {
                        HStack(spacing: 6) {
                            Text("Set for Both")
                            // Locked: the Plus star after the words, white like them because the
                            // button is Plus blue (a blue star would vanish on it); the tap opens
                            // the locked-feature sheet (owner 2026-11-20). A Plus member sees none.
                            if bothState == .locked {
                                Image("ic_plus_badge")
                                    .renderingMode(.template)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 17, height: 17)
                                    .accessibilityLabel("Fariin Plus")
                            }
                        }
                            .fontWeight(.semibold).font(.system(size: 17))
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity).frame(height: 50)
                            .liquidGlass(Capsule(), interactive: true, tint: Color(hex: 0x3DA1FD))
                    }
                }
                .transition(.opacity)
            } else if hasPendingChange {
                VStack(spacing: 6) {
                    Button {
                        if globalOnly { applyForAllChats(); return }
                        applyHere()
                    } label: {
                        Text(globalOnly ? "Apply For All Chats"
                             : (styleChanged && selected == original && selectedColor?.stored == originalColor?.stored
                                ? "Apply Bubble Style" : "Apply Wallpaper"))
                            .fontWeight(.semibold).font(.system(size: 17))
                            .foregroundStyle(selected == .none && selectedColor == nil ? Color.primary : Color.white)
                            .frame(maxWidth: .infinity).frame(height: 50)
                            .liquidGlass(Capsule(), interactive: true, tint: applyTint)
                            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: applyTint)
                    }
                    // ⛔ NO "APPLY FOR ALL CHATS" FROM INSIDE A CHAT (owner, 2026-10-12: "if a user wants
                    // a wallpaper for all chats they can use Settings; don't show it in this sheet").
                    // Settings opens this same sheet with `globalOnly`, whose one button IS that.
                }
                .transition(.opacity)
            } else {
                PhotosPicker(selection: $photoItem, matching: .images, photoLibrary: .shared()) {
                    HStack(spacing: 8) {
                        Image(systemName: "photo.on.rectangle.angled")
                        Text("Choose Wallpaper from Photos").fontWeight(.semibold)
                    }
                    .font(.system(size: 16)).foregroundStyle(.primary)
                    .frame(maxWidth: .infinity).frame(height: 50)
                    .liquidGlass(Capsule(), interactive: true)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    // Chat Color row: the app-default swatch + presets + a "+" to open the Custom Color editor. Picking
    // LIVE-PREVIEWS on the chat behind but is saved only on Apply (same as wallpaper).
    private var chatColorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bubble Color").font(.subheadline.weight(.semibold)).padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    defaultColorCircle
                    ForEach(ChatColors.presets) { colorCircle($0) }
                    // The user's CUSTOM color library: every colour ever built in the Custom Color
                    // editor, saved permanently and reusable. Long-press → Delete (presets never are).
                    ForEach(colorStore.customColors) { spec in
                        colorCircle(spec)
                            .contextMenu {
                                Button(role: .destructive) {
                                    if selectedColor?.stored == spec.stored { chooseColor(nil) }
                                    colorStore.removeCustom(spec)
                                } label: { Label("Delete", systemImage: "trash") }
                            }
                    }
                    addColorButton
                }
                .padding(.horizontal, 20).padding(.vertical, 2)
            }
        }
    }

    /// ⛔ AUTO — the reference app's first circle (owner, 2026-09-27). Picking it stores no colour, so
    /// the chat follows its wallpaper's paired colour (see `ChatColorStore.autoColor`). Filled with what
    /// Auto gives right now, so it changes as wallpapers are tried above it (the body reads the
    /// wallpaper store's version, and a tried wallpaper is written live as this chat's own).
    private var defaultColorCircle: some View {
        let isAuto = selectedColor == nil
        let auto = colorStore.autoColor(for: cid)
        return Button { colourTapped = true; chooseColor(nil) } label: {
            Circle().fill(auto.map { AnyShapeStyle($0.fill) } ?? AnyShapeStyle(Theme.defaultBubble(dark)))
                .frame(width: 52, height: 52)
                .overlay(Text("Auto").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white))
                .overlay(Circle().strokeBorder(isAuto ? Color.primary : .clear, lineWidth: 3))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Auto bubble color")
    }

    private func colorCircle(_ p: ChatColorSpec) -> some View {
        let isSel = selectedColor?.stored == p.stored
        return Button { colourTapped = true; chooseColor(p) } label: {
            Circle().fill(p.fill).frame(width: 52, height: 52)
                .overlay(Circle().strokeBorder(isSel ? Color.primary : .clear, lineWidth: 3))
        }.buttonStyle(.plain)
    }

    // ── Bubble Styles row ──

    /// Six picture styles, always in the same order so a tapped one stays where it was. A picture
    /// in use that is not among the first six takes the last place, so the one in use always shows.
    private var stripStyles: [BubbleStyle] {
        var out = Array(BubbleStyles.listed.filter { $0.picture != nil }.prefix(6))
        if let cur = BubbleStyles.find(bubbleStyleId), cur.picture != nil, !out.contains(cur), !out.isEmpty {
            out[out.count - 1] = cur
        }
        return out
    }

    private var bubbleStyleSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Bubble Styles").font(.subheadline.weight(.semibold))
                Spacer()
                if !channel {
                    Button("See all") { showBubbleStyles = true }
                        .font(.subheadline)
                }
            }
            .padding(.horizontal, 20)
            .opacity(channel ? 0.4 : 1)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(stripStyles) { bubbleThumb($0) }
                }
                .padding(.horizontal, 20).padding(.vertical, 3)
            }
            .disabled(channel)
            .opacity(channel ? 0.35 : 1)
            .saturation(channel ? 0 : 1)
            Text(channel ? "Bubble styles aren't used in channels" : "Only this chat")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 20)
        }
        // A style saved from See all wins over a colour tapped before it.
        .onChange(of: chatStyleId) { _, _ in colourTapped = false }
    }

    private func bubbleThumb(_ s: BubbleStyle) -> some View {
        // A colour picked here shows the row with nothing ringed: Apply will put the style away.
        let isOn = !colourTapped && bubbleStyleId == s.id
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let locked = BubbleStyles.pictureLocked(s)
        return Button {
            // A picture style that is Fariin Plus for this account: the Plus note, as on See all.
            if locked {
                Haptics.impact(.light)
                pictureNote = true
                return
            }
            guard !isOn, BubbleStyles.mayUse(s) else { return }
            colourTapped = false       // the style comes back; Apply leaves it on
            chatStyleId = s.id         // this chat's own pick, the key Save writes on the full page
            Haptics.impact(.light)
        } label: {
            Group {
                if let p = s.picture { PictureThumb(style: p) }
            }
            // As wide as the wallpaper tiles above (owner 2026-11-07: "cards look small").
            .frame(width: 92, height: 58)
            .padding(5)
            .liquidGlass(shape, interactive: true)
            .overlay {
                if isOn { shape.strokeBorder(Theme.accent(dark), lineWidth: 2.5) }
            }
            .overlay(alignment: .topTrailing) {
                // Locked: the Plus star in the corner on a small round backing (owner 2026-11-20).
                if locked { PlusCornerMark(size: 20).padding(8) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(locked ? "\(s.name), Fariin Plus" : s.name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var addColorButton: some View {
        Button { showCustomColor = true } label: {
            Image(systemName: "plus").font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 52, height: 52).background(Color(.systemGray5), in: Circle())
        }.buttonStyle(.plain)
    }

    // "None" swatch — clears back to the default app background.
    private var noneTile: some View {
        tile(isSelected: selected == .none) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.bg(dark))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(.secondary.opacity(0.3), lineWidth: 1))
                .overlay {
                    VStack(spacing: 6) {
                        Image(systemName: "slash.circle").font(.system(size: 22, weight: .regular))
                        Text("None").font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
        } action: { preview(.none) }
    }

    /// A moving wallpaper's tile: the real animation at tile size, with a small "play" mark so it
    /// reads as animated even while motion is off.
    private func animatedTile(_ a: AnimatedWallpaper) -> some View {
        tile(isSelected: selected == .animated(a.id)) {
            // Only the chosen tile moves (5-angle check: fourteen moving tiles was heavy); the
            // rest show a still frame of their look.
            AnimatedWallpaperView(wallpaper: a, dark: dark, preview: true,
                                  animates: selected == .animated(a.id))
                .overlay(alignment: .topLeading) {
                    Image("ic_wallpaper").renderingMode(.template)   // the wallpaper icon, not a sparkle (owner 2026-11-07)
                        .resizable().scaledToFit().frame(width: 13, height: 13)
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Circle().fill(.black.opacity(0.35)))
                        .padding(6)
                }
                .accessibilityLabel("\(a.name), animated")
                // ⛔ THE WALLPAPER VIEW TAKES NO TOUCHES (`allowsHitTesting(false)`, right for a chat
                // background), which left the tile with nothing to tap (owner 2026-11-06: "I tap an
                // animated wallpaper and nothing happens"). A near-clear layer gives the button its area.
                .overlay(Color.white.opacity(0.001))
        } action: { preview(.animated(a.id)) }
    }

    private func gradientTile(_ g: WallpaperGradient) -> some View {
        tile(isSelected: selected == .gradient(g.id)) {
            // Shows the theme's real image (falls back to its gradient), clipped to the tile.
            GradientWallpaperView(g: g, dark: dark)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        } action: { preview(.gradient(g.id)) }
    }

    // Common swatch frame + selection ring + spring pop.
    private func tile<Content: View>(isSelected: Bool,
                                     @ViewBuilder _ content: () -> Content,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) { tileFrame(isSelected: isSelected, content) }
            .buttonStyle(.plain)
    }

    private func tileFrame<Content: View>(isSelected: Bool,
                                          @ViewBuilder _ content: () -> Content) -> some View {
        // ⛔ THE RING MOVES THE MOMENT THE TILE IS TAPPED — owner, 2026-09-27, a frame where the chat
        // behind was already on the new wallpaper and the ring was still on the old tile: "it changes
        // the colour, but it still is not going to the wallpaper I click". The ring and tick were
        // inside the tile's spring and faded across over ~0.3s while the preview applied at once, so
        // the sheet disagreed with the chat for that long. The ring and tick now appear and leave with
        // no animation at all; only the tile's small pop keeps its spring.
        content()
            .frame(width: 76, height: 108)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Theme.accent(dark), lineWidth: 3)
                        .transition(.identity)   // in and out at once, never a fade
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Theme.accent(dark))
                        .padding(6)
                        .transition(.identity)   // in and out at once, never a fade
                }
            }
            .scaleEffect(isSelected ? 1.04 : 1.0)   // gentle pop on the selected swatch
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isSelected)
    }

    // Select + LIVE-PREVIEW on the chat behind (store is observed). Not persisted until Apply — the
    // onDisappear revert restores the original if the user closes without applying.
    private func preview(_ w: ChatWallpaper) {
        // No animation on the selection itself: the ring must land in the same frame the chat behind
        // changes (see `tileFrame`). The tile's pop has its own spring.
        selected = w
        store.set(w, for: cid)   // live preview only — Apply commits it, close reverts it
    }

    // Live-preview a bubble colour (or nil = default). Saved only on Apply.
    private func chooseColor(_ spec: ChatColorSpec?) {
        selectedColor = spec
        colorStore.set(spec, for: cid)
    }
}
