import SwiftUI

// ⛔ LINKS ON A PROFILE — owner, 2026-09-11, with three screenshots: a card under the Bio in Edit
// Profile that opens a page "like username", a Links page carrying an "Add link" row and whatever
// has been added, an editor with "2 Card input one Url and other one Title", a ceiling of two per
// account, and small pills under the bio on the profile itself — on other people's and on his own.
//
// ⚠️ THIS PAGE SAVES AS YOU GO. It is not part of the Edit Profile sheet's Save, deliberately: that
// button also fans the display name out across every conversation the account is in, which is a
// batch write over the whole chat list, and adding a link must not pay for that. It also makes the
// flow he described work — "you can edit again if you want to change something" — without a second
// Save to remember on a page he has already left.

/// The list. Pushed from Edit Profile, so it arrives with a back chevron and keeps that sheet's
/// navigation bar, which is what his screenshot shows.
struct ProfileLinksView: View {
    private var profile = ProfileStore.shared
    /// The working copy. Seeded from the store on appear and written back after every change, so
    /// the page is correct even if the store publishes something new underneath it.
    @State private var links: [ProfileLink] = []
    @State private var editMode: EditMode = .inactive
    @State private var error: String?
    @State private var loaded = false

    private var atCeiling: Bool { links.count >= ProfileLink.maxPerUser }

    var body: some View {
        Form {
            Section {
                // ⚠️ HIDDEN WHILE EDITING, and hidden at the ceiling. In edit mode every row in a
                // section grows a delete control, and a delete control beside "Add link" is an
                // offer to delete the button itself. At the ceiling it would be a row that can
                // only refuse.
                if editMode == .inactive && !atCeiling {
                    NavigationLink {
                        ProfileLinkEditView(existing: nil) { saved in add(saved) }
                    } label: {
                        // Owner 2026-09-25: the 40pt disc made this one row taller than a system
                        // row. A plain glyph and title is the height Settings uses.
                        Label {
                            Text("Add Link").foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "plus").foregroundStyle(.primary)
                        }
                    }
                }
                ForEach(links) { link in
                    NavigationLink {
                        ProfileLinkEditView(existing: link) { saved in
                            replace(link, with: saved)
                        } onDelete: {
                            remove(link)
                        }
                    } label: {
                        row(icon: "link", title: link.title, subtitle: link.displayUrl, emphasised: false)
                    }
                }
                .onDelete { offsets in
                    links.remove(atOffsets: offsets)
                    save()
                }
                .onMove { from, to in
                    links.move(fromOffsets: from, toOffset: to)
                    save()
                }
            } footer: {
                // Says the rule rather than letting the Add row vanish without explanation, which is
                // the only state on this page that could look like a bug.
                if atCeiling {
                    Text("You can have up to \(ProfileLink.maxPerUser) links on your profile.")
                }
            }
            if let error {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Links")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Only when there is something to edit — an Edit button over an empty list does
            // nothing, and his screenshot has a link in it.
            if !links.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
        }
        .environment(\.editMode, $editMode)
        // ONCE. Audit 2026-09-24: this also ran on the way back from Add/Edit Link, straight after
        // `add` had appended the new link and before its save had come back — so the new link
        // vanished from the list, and offline (where the save waits) it stayed gone. The onChange
        // below still follows the saved profile.
        .onAppear {
            guard !loaded else { return }
            loaded = true
            links = profile.me?.links ?? []
        }
        // The store is the truth; if it publishes while this page is open (another device, or the
        // write below landing) the page follows. Not while editing, so rows do not move under a
        // finger that is dragging one.
        .onChange(of: profile.me?.links ?? []) { _, new in
            guard editMode == .inactive else { return }
            links = new
        }
    }

    /// One row of the card: a glyph in a soft disc, a title, and the address under it.
    private func row(icon: String, title: String, subtitle: String?, emphasised: Bool) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color(.systemGray5))
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.primary)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body.weight(emphasised ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func add(_ link: ProfileLink) {
        guard links.count < ProfileLink.maxPerUser else { return }
        links.append(link)
        save()
    }

    private func replace(_ old: ProfileLink, with new: ProfileLink) {
        guard let i = links.firstIndex(of: old) else { return }
        links[i] = new
        save()
    }

    private func remove(_ link: ProfileLink) {
        links.removeAll { $0 == link }
        save()
    }

    /// ⚠️ THE WRITE IS FIRE-AND-REPORT, NOT FIRE-AND-FORGET. The page has already redrawn with the
    /// new list, so a refusal has to be said out loud or the link looks saved and is not — and the
    /// list is put back from the store rather than guessed at, because the server is what decides.
    private func save() {
        let snapshot = links
        Task {
            do {
                try await profile.updateLinks(snapshot)
                await MainActor.run { error = nil }
            } catch {
                await MainActor.run {
                    self.error = "Your links could not be saved. \(error.localizedDescription)"
                    self.links = profile.me?.links ?? []
                }
            }
        }
    }
}

/// The editor: two cards, one for the address and one for the name people read. New when `existing`
/// is nil, otherwise editing that one, with a Delete at the bottom.
struct ProfileLinkEditView: View {
    let existing: ProfileLink?
    let onSave: (ProfileLink) -> Void
    var onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var title = ""
    @State private var confirmDelete = false
    @FocusState private var urlFocused: Bool

    /// ⚠️ VALIDATED THROUGH `openURL`, WHICH IS THE SAME CODE THE PILL USES TO OPEN IT. Checking the
    /// text one way here and opening it another way there is how a link saves cleanly and then does
    /// nothing when somebody taps it.
    private var candidate: ProfileLink? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !u.isEmpty else { return nil }
        let link = ProfileLink(title: String(t.prefix(ProfileLink.maxTitleChars)),
                               url: String(u.prefix(ProfileLink.maxUrlChars)))
        guard link.openURL != nil else { return nil }
        return link
    }

    var body: some View {
        Form {
            Section {
                TextField("https://example.com", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .focused($urlFocused)
                    .submitLabel(.next)
            } header: {
                Text("URL")
            } footer: {
                // Only once there is something to complain about — an error under an empty field is
                // a telling-off for not having typed yet.
                if !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, candidate == nil,
                   !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("That does not look like a web address.")
                        .foregroundStyle(.red)
                }
            }

            Section {
                TextField("My website", text: $title)
                    .onChange(of: title) { _, v in
                        if v.count > ProfileLink.maxTitleChars {
                            title = String(v.prefix(ProfileLink.maxTitleChars))
                        }
                    }
            } header: {
                Text("Title")
            } footer: {
                Text("This is the name shown on your profile.")
            }

            if existing != nil, onDelete != nil {
                Section {
                    Button("Delete Link", role: .destructive) { confirmDelete = true }
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .navigationTitle(existing == nil ? "Add Link" : "Edit Link")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") {
                    guard let link = candidate else { return }
                    onSave(link)
                    dismiss()
                }
                .fontWeight(.semibold)
                .disabled(candidate == nil || candidate == existing)
            }
        }
        .confirmationDialog("Delete this link?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Link", role: .destructive) {
                onDelete?()
                dismiss()
            }
            Button("Cancel", role: .cancel) { }
        }
        .onAppear {
            guard let existing else {
                // A new link opens with the keyboard on the address, because that is the field
                // nobody can leave empty and the title often follows from it.
                urlFocused = true
                return
            }
            url = existing.url
            title = existing.title
        }
    }
}

/// ⛔ THE PILLS UNDER THE BIO — his third screenshot: two small capsules side by side, a link glyph
/// and the title, sitting between the bio and the action circles.
///
/// ⚠️ ONE VIEW FOR EVERY PROFILE THAT DRAWS THEM. The contact page has two hero layouts of its own
/// and the Glow profile is a third, so a capsule written three times is a capsule that ends up three
/// slightly different sizes. Nothing here knows whose profile it is.
///
/// ⚠️ `.ultraThinMaterial` RATHER THAN A COLOUR, because these sit on a photograph on two of those
/// three pages and on a plain background on the last. A fixed grey is either invisible on a dark
/// picture or a grey smear on a light one.
/// The action circles' glass (`PosterGlassSchemeFix` in ProfilePoster), in a capsule, with the tint
/// handed in rather than read from `\.profilePalette`, which only one of the two profile pages sets.
private struct LinkChipGlass: ViewModifier {
    let tint: Color?
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            // ⛔ EXACTLY THE CIRCLES' GLASS ON iOS 27 — owner, 2026-11-17, pill ringed: "use exactly
            // the liquid glass and colour the call, video, mute buttons use". On 27 the circles are
            // plain interactive glass that takes its colour from the photo behind it
            // (`PosterGlassSchemeFix`), so the pill is the same call in a capsule. The flat fill
            // below stays for iOS 26 only, where tinted glass at this size drew the shadow he
            // removed on 2026-09-27.
            //
            // ⛔ AND NO SHADOW ON 27 EITHER — owner 2026-11-29, the pill ringed again on iOS 27: "I
            // see shadow". Glass this small draws its own drop shadow on 27 too, and glass has no
            // switch for it. The shadow lies OUTSIDE the capsule, so the glass is clipped to its own
            // capsule: everything inside (refraction, rim, colour from the photo) stays, the shadow
            // cannot be drawn. Not interactive: the press bloat would be cut by the same clip.
            content.liquidGlass(Capsule(), interactive: false)
                .clipShape(Capsule())
        } else if let tint {
            // ⛔ NO SHADOW ON A COLOURED PROFILE — owner, 2026-09-27, the pills ringed over a
            // coloured profile: "the link badge has a shadow, remove it, make it like the buttons".
            // A small TINTED glass capsule draws its own drop shadow on iOS 26 (the 70pt circles
            // below hide theirs at that size), and glass has no switch for it. So with a profile
            // colour the pill is that same colour, flat, with the circles' thin light rim: what the
            // circles look like, without the shadow. No colour: plain glass, unchanged.
            content
                .background(Capsule().fill(tint))
                .overlay(Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.5))
        } else {
            // No profile colour: plain glass, clipped for the same reason as on 27 (no shadow).
            content.liquidGlass(Capsule(), interactive: false)
                .clipShape(Capsule())
        }
    }
}

struct ProfileLinkChips: View {
    let links: [ProfileLink]
    /// ⛔ THE PROFILE'S OWN COLOUR — owner, 2026-09-11, with the two pills ringed: "fix colour
    /// please. When I add links to my profile and I click my profile, the link badges — make it
    /// colour, look like my colour, every colour must follow."
    ///
    /// ⚠️ THEY WERE THE ONLY THING ON THAT PAGE NOT FOLLOWING IT. Every card there takes its fill
    /// from `ProfilePalette`, which is derived from the person's own photograph, and these pills
    /// were `.ultraThinMaterial` — a frosted grey that is the same on every profile in the app.
    /// Against a page tinted from a picture that reads as a foreign element rather than a subtle
    /// one, which is exactly what he ringed.
    ///
    /// Passed in rather than read from `\.profilePalette`, because only one of the two pages that
    /// draw these publishes that environment, and a pill that follows the colour on one profile and
    /// not the other is worse than one that follows it on neither.
    /// USED AGAIN since 2026-09-25, as the tint of the glass (see the fill below), the same colour
    /// the action circles are tinted with. Nil means plain glass.
    var tint: Color?

    var body: some View {
        // Every profile that shows links draws them through here, so the switch is in one place.
        if Flags.profileLinksEnabled && !links.isEmpty {
            // Wraps rather than truncating: two long titles at a large text size do not fit one
            // line on a narrow phone, and a clipped pill reads as a bug.
            HStack(spacing: 8) {
                ForEach(links) { link in
                    Button {
                        // The in-app browser, not Safari (owner, 2026-10-13: links stay inside Kulan).
                        if let u = link.openURL { WebLink.open(u) }
                    } label: {
                        // ⛔ SMALLER — owner, 2026-09-16: "make small badge". One step down on both
                        // the glyph and the label, and the gutters tightened to match, so the pill
                        // shrinks around its text instead of just losing its type size.
                        // ⛔ OWNER 2026-11-15, reference screenshot (two pills above the action
                        // circles): equal-width pills, a glyph, the TITLE bold, then " - site" in a
                        // lighter weight and colour, one line, cut with "…". Two links share the row
                        // half and half; one link sits centred at its own width.
                        // ⛔ SMALLER AGAIN — owner 2026-11-17, reference photo of a small pill under the
                        // name: 24pt tall, 13pt type, 11pt glyph (measured off his screenshot).
                        HStack(spacing: 5) {
                            Image(systemName: "link")
                                .font(.system(size: 11, weight: .semibold))
                            (Text(link.title).font(.system(size: 13, weight: .semibold))
                             + Text(Self.siteSuffix(link)).font(.system(size: 13, weight: .regular))
                                .foregroundColor((tint == nil ? Color.primary : Color.white).opacity(0.6)))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .frame(maxWidth: links.count > 1 ? .infinity : nil)
                        // ⛔ THE PALETTE TINT IS OFF — owner, 2026-09-16, TWO reports in one sitting
                        // that are the same fill seen against two backgrounds. Over his snow photo
                        // the extracted card colour came out pale grey and he read it as a drop
                        // shadow under the pill ("link profile badge has shadow, remove the
                        // shadow"); on an account with NO photo the palette falls back to the letter
                        // gradient, which is blue, and he got two blue capsules under a blue letter
                        // avatar ("when user dont have profile picture badge links looks like blue").
                        //
                        // ⚠️ THIS REVERSES HIS OWN 2026-09-11 "colour the link pills" (`003ca014`),
                        // five days old and one build in his hands. The frosted fill was already the
                        // no-palette fallback in that same commit, so this is not a new design — it
                        // is the one branch of it, taken always, which is the only way the pill reads
                        // the same on a photograph, on a letter avatar and in both themes.
                        //
                        // ⛔ LIQUID GLASS IN THE PROFILE'S COLOUR — owner, 2026-09-25: "make it liquid
                        // glass, looks like profile colour, visible, professional". It is now the
                        // exact glass the five action circles under it use: the same helper, tinted
                        // with the same `card` colour, so pill and circles read as one set. The two
                        // 09-16 complaints stay answered: the glass keeps an edge of its own (no grey
                        // smear that reads as a shadow), and with no photo it is plain glass, as the
                        // circles are, never a blue capsule.
                        //
                        // ⛔ SOLID PROFILE COLOUR, NO SHADOW — owner, 2026-09-25 (later): on his
                        // snow photo the glass pills came out pale grey with a drop shadow, not the
                        // profile's colour. Glass refracts what is behind it and carries its own
                        // shadow, so it can never be exactly the colour. Now a flat fill of the SAME
                        // `card` colour the cards below are painted with, a hairline edge so it holds
                        // its shape on any photo, and no shadow. No photo: a plain quiet fill.
                        //
                        // ⛔ LIQUID GLASS AGAIN — owner, 2026-09-26: "I miss the liquid glass link
                        // profile badge". The SAME glass as the five action circles under it
                        // (`PosterGlassSchemeFix`): on iOS 27 plain glass, which reads the backdrop
                        // itself; on iOS 26 glass tinted with the profile's `card` colour, because
                        // 26's glass has nothing to refract and resolves dark on this page. No photo:
                        // plain glass, as the circles are. Not the 09-25 version, which drew its own
                        // tint the circles did not share; this is their rule exactly.
                        .foregroundStyle(tint == nil ? Color.primary : Color.white)
                        .modifier(LinkChipGlass(tint: tint))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 6)
            .padding(.horizontal, 20)
        }
    }

    /// " - abdi.com": the link's site, without the path, after the bold title. Empty when the title
    /// already is the site, so it never reads "abdi.com - abdi.com".
    static func siteSuffix(_ link: ProfileLink) -> String {
        let site = link.displayUrl.split(separator: "/").first.map(String.init) ?? link.displayUrl
        guard !site.isEmpty, site.lowercased() != link.title.lowercased() else { return "" }
        return " - " + site
    }
}
