import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import ImageIO

// MARK: - Schedule Message sheet (owner 2026-11-29: Fariin's own short sheet)
//
// ⛔ SHORT, AND OURS — owner 2026-11-29 on build 1273: the month-grid sheet was too tall, half of it
// empty, and looked like the reference app's. Now: our round glass X (`CloseXButton`, 44) on the
// left and the title; ONE grouped card with a Date row and a Time row (the system's compact
// pickers, which open their own calendar / wheel popover when tapped); the button that says when it
// goes ("Send today at 10:15 AM"). The sheet is exactly as tall as that (`presentationDetents` of the
// measured height), never a half-empty page. Default = the next 5-minute mark; earliest one minute
// from now, latest a year. The old "Send When Online" option stays off (owner 2026-11-28).
struct ScheduleTimeSheet: View {
    var whenOnlineOffered: Bool
    var onPick: (_ at: Date?, _ whenOnline: Bool, _ silent: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var date: Date
    @State private var silent: Bool
    /// The content's own height, measured, so the sheet fits it. A first guess until measured.
    @State private var height: CGFloat = 300
    /// The sheet's own bottom safe area (the home indicator strip), read from the system.
    @State private var safeBottom: CGFloat = 0
    private let minDate: Date
    private let maxDate: Date
    private var dark: Bool { scheme == .dark }

    init(initial: Date? = nil, whenOnlineOffered: Bool, silent: Bool = false,
         onPick: @escaping (_ at: Date?, _ whenOnline: Bool, _ silent: Bool) -> Void) {
        let now = Date()
        let cal = Calendar.current
        let floorMinute = cal.date(from: cal.dateComponents([.year, .month, .day, .hour, .minute], from: now)) ?? now
        let earliest = floorMinute.addingTimeInterval(120)   // a full minute from now, at least
        minDate = earliest
        maxDate = cal.date(byAdding: .day, value: 365, to: now) ?? now.addingTimeInterval(365 * 86400)
        _date = State(initialValue: max(initial ?? Self.next5(now), earliest))
        _silent = State(initialValue: silent)
        self.whenOnlineOffered = whenOnlineOffered
        self.onPick = onPick
    }

    /// The next 5-minute mark (14:32 -> 14:35).
    static func next5(_ now: Date) -> Date {
        let cal = Calendar.current
        var c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        let m = c.minute ?? 0
        c.minute = m - m % 5 + 5
        return cal.date(from: c) ?? now.addingTimeInterval(300)
    }

    private var mainTitle: String {
        let t = date.formatted(date: .omitted, time: .shortened)
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Send today at \(t)" }
        if cal.isDateInTomorrow(date) { return "Send tomorrow at \(t)" }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(cal.isDate(date, equalTo: Date(), toGranularity: .year) ? "MMMd" : "MMMdyyyy")
        return "Send on \(f.string(from: date)) at \(t)"
    }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Text("Schedule Message").font(.system(size: 17, weight: .semibold))
                HStack {
                    CloseXButton(diameter: 44) { dismiss() }
                        .accessibilityLabel("Close")
                    Spacer()
                }
            }

            VStack(spacing: 0) {
                pickerRow("Date", components: .date)
                Divider().padding(.leading, 16)
                pickerRow("Time", components: .hourAndMinute)
            }
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground)))

            Button {
                // The sheet may have stood open a while: never earlier than a minute from now.
                let at = max(date, Date().addingTimeInterval(65))
                dismiss()
                onPick(at, false, silent)
            } label: {
                Text(mainTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .background(Capsule().fill(Theme.defaultBubble(dark)))
                    .liquidGlass(Capsule(), interactive: true, tint: Theme.defaultBubble(dark))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 8)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if h > 0, abs(h - height) > 0.5 { height = h }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        // ⛔ PRESENTED LIKE THE SHARE STORY SHEET (owner 2026-11-29 on build 1274: "fix safe areas,
        // DON'T change the background, make it like the share sheet, that one uses safe areas").
        // Our solid ground runs under the home indicator to the screen edge; the content stays
        // inside the safe area, and the detent is the content PLUS the system's bottom safe area
        // (as `ShareStorySheet.sheetHeight` adds `bottomSafeInset`), so the button sits above the
        // indicator by the system's own inset, not a number of ours. The system's corners and
        // grabber, as on the share sheet.
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { b in
            if abs(b - safeBottom) > 0.5 { safeBottom = b }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .presentationDetents([.height(height + SheetBottom.room(safeBottom))])   // just above the home bar (owner)
        .presentationDragIndicator(.visible)
    }

    /// One row of the card: the label, and the system's compact picker on the right.
    private func pickerRow(_ title: String, components: DatePickerComponents) -> some View {
        HStack {
            Text(title).font(.system(size: 17))
            Spacer(minLength: 12)
            DatePicker("", selection: $date, in: minDate...maxDate, displayedComponents: components)
                .labelsHidden()
                .datePickerStyle(.compact)
                .tint(Theme.defaultBubble(dark))
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }
}

// MARK: - Scheduled Messages sheet (owner 2026-11-28, Fariin's own design)
//
// ⛔ A SHEET IN FARIIN'S OWN CHAT LOOK — owner 2026-11-28, on a screenshot of the first version:
// "you copied the reference app, you are not using my design. Also make it a sheet, don't make it
// a full page." So: a page sheet (grabber, half and full height) presented by ThreadView, whose
// inside is THIS chat as the person sees it: the chat's own wallpaper (`ChatWallpaperBackground`),
// the chat's own bubble colour (`ChatColorStore`, the same spec ThreadView hands its bubbles), the
// chat's date pill (the incoming bubble's surface, 12pt semibold, as `RowNoticePillView` draws it),
// our sheet header (round X + title + count, `TagPostsHeader`) and a bottom bar on the composer's
// own metrics. No placeholder avatar (owner 2026-11-28).
// Grouped under "Scheduled for today" / "Scheduled for November 30" / "Scheduled until online",
// each bubble showing the time it goes. Long press: Send Now, Reschedule, Copy, Edit, Delete,
// Clear All. The bar at the bottom always opens the picker first.
struct ScheduledMessagesView: View {
    let cid: String
    let me: String
    var whenOnlineOffered: Bool
    var nameFor: (String) -> String = { _ in "" }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var store: ScheduledMessages { ScheduledMessages.shared }

    /// The sheet's own box, so the header band's copy of the wallpaper lines up with the picture.
    @State private var sheetSize: CGSize = .zero

    /// How THIS chat draws its rows (owner 2026-11-29): group / channel, the bubble-style switches
    /// and the Plus styles, handed in by ThreadView from the same values its own list uses.
    var look: ScheduledRowLook

    init(cid: String, me: String, whenOnlineOffered: Bool, nameFor: @escaping (String) -> String = { _ in "" },
         look: ScheduledRowLook = ScheduledRowLook()) {
        self.cid = cid
        self.me = me
        self.whenOnlineOffered = whenOnlineOffered
        self.nameFor = nameFor
        self.look = look
    }

    /// This chat's wallpaper and bubble colour, read the way ThreadView reads them (the `version`
    /// touches make a change in the picker re-render this sheet too).
    private var onWallpaper: Bool {
        let w = WallpaperStore.shared
        _ = w.version
        return w.hasWallpaper(for: cid)
    }
    /// The chat's message style (owner 2026-12-25): these rows look as they will once sent.
    private var isPlain: Bool {
        _ = WallpaperStore.shared.version
        return WallpaperStore.shared.isPlain(cid)
    }
    private var chatColor: ChatColorSpec? {
        _ = ChatColorStore.shared.version
        _ = WallpaperStore.shared.version
        return ChatColorStore.shared.color(for: cid)
    }
    /// The header's look over this chat's wallpaper: the chat header's own measured answer
    /// (`WallpaperBlur.headerBackdrop`, cached per wallpaper and theme); the app's look without one.
    private var headerScheme: ColorScheme {
        guard onWallpaper else { return scheme }
        switch WallpaperBlur.headerBackdrop(for: cid, dark: dark) {
        case .dark: return .dark
        case .light: return .light
        default: return scheme
        }
    }
    /// The send button wears the chat's colour, exactly as the composer's does (`sendTint`).
    private var sendTint: Color { chatColor?.swatch ?? Theme.defaultBubble(dark) }

    @State private var text = ""
    /// Each row's decoded message, kept while its row is unchanged (decrypting on every body run
    /// was wasted work).
    @State private var decoded = ScheduledDecodeCache()
    @State private var editing: ScheduledItem?
    /// New words shown in a bubble the moment Done is tapped, while the edit is sealed and saved
    /// (owner 2026-11-29: the bubble took a while to change). Dropped once saved or refused.
    @State private var editOverrides: [String: String] = [:]
    @State private var job: Job?
    @State private var busy = false
    // The chat's own attach sheet (owner 2026-11-29: the "+" opened a different menu). The same
    // container (`attachSheet`), photo grid (`AttachRecentsStrip`), editors and Files page as the
    // chat, with this sheet's own state.
    @State private var showAttach = false
    @State private var attachExpandTick = 0
    @State private var attachFull = false
    @State private var attachScrolled = false
    @State private var attachHasSelection = false
    @State private var attachShowAlbums = false
    @State private var attachInAlbum = false
    @State private var attachAlbumsInstant = false
    /// What to open once the attach sheet is really gone (the picker, the Files page).
    @State private var afterAttachClose: (() -> Void)?
    @State private var editPhoto: SchedPhotoWrap?
    @State private var editVideo: SchedVideoWrap?
    @State private var approveMixed: SchedMixedWrap?
    @State private var showFilesPage = false
    /// Files picked on the Files page, scheduled once that page has closed.
    @State private var filesJob: Job?
    /// The chat's GIF and Location pages (owner 2026-11-29: a GIF or a place can be scheduled),
    /// and what was picked on one, scheduled once that page has closed.
    @State private var showGifPage = false
    @State private var showLocationPage = false
    @State private var pageJob: Job?
    @FocusState private var fieldFocused: Bool

    /// Messages being sealed, uploaded and handed to the server right now (owner 2026-11-29).
    @State private var pending: [PendingScheduled] = []

    /// What the picker is open for.
    enum Job: Identifiable {
        case text(String)
        case reschedule(ScheduledItem)
        /// Photos, videos and files, each its own scheduled message, in this order.
        case media([ScheduledMedia])
        /// A GIF from the chat's GIF page, with the words of its "Add Caption" (may be empty).
        case gif(GiphyService.Gif, caption: String)
        /// A place from the chat's Location page; it goes as the chat's location message.
        case location(lat: Double, lon: Double, label: String?)
        var id: String {
            switch self {
            case .text: return "text"
            case .reschedule(let i): return "re-" + i.id
            case .media: return "media"
            case .gif: return "gif"
            case .location: return "location"
            }
        }
        var initial: Date? { if case .reschedule(let i) = self { return i.at } else { return nil } }
    }

    /// One row of the list: a message waiting on the server, or one still on its way there.
    private struct Entry: Identifiable {
        let id: String
        let authorId: String
        let at: Date?
        let whenOnline: Bool
        let shownAt: Date
        var item: ScheduledItem?
        var pending: PendingScheduled?
    }

    private struct DaySection: Identifiable {
        let id: String
        let title: String
        let items: [Entry]
    }

    /// Waiting messages and the ones still uploading, in the order they go (when online last).
    private var entries: [Entry] {
        var out: [Entry] = store.waiting(cid).map {
            Entry(id: $0.id, authorId: $0.authorId, at: $0.at, whenOnline: $0.whenOnline,
                  shownAt: $0.shownAt, item: $0)
        }
        // The sheet's own sends, then the ones made from the chat's field (owner 2026-11-29: the
        // sheet opens before the server has them, so they show as sending bubbles meanwhile).
        out += (pending + (store.sending[cid] ?? [])).map {
            Entry(id: $0.id, authorId: $0.message.authorId, at: $0.at, whenOnline: $0.whenOnline,
                  shownAt: $0.message.createdAt, pending: $0)
        }
        return out.sorted { a, b in
            if a.whenOnline != b.whenOnline { return !a.whenOnline }
            return a.shownAt < b.shownAt
        }
    }

    private var sections: [DaySection] {
        let cal = Calendar.current
        var out: [DaySection] = []
        for item in entries {
            let key: String, label: String
            if item.whenOnline || item.at == nil {
                key = "online"; label = "Scheduled until online"
            } else if let at = item.at, cal.isDateInToday(at) {
                key = "today"; label = "Scheduled for today"
            } else {
                let at = item.at ?? Date()
                let f = DateFormatter()
                f.setLocalizedDateFormatFromTemplate(cal.isDate(at, equalTo: Date(), toGranularity: .year) ? "MMMMd" : "MMMMdyyyy")
                key = f.string(from: at); label = "Scheduled for " + key
            }
            if let last = out.last, last.id == key {
                out[out.count - 1] = DaySection(id: key, title: label, items: last.items + [item])
            } else {
                out.append(DaySection(id: key, title: label, items: [item]))
            }
        }
        return out
    }

    var body: some View {
        let count = store.waiting(cid).count + pending.count + (store.sending[cid]?.count ?? 0)
        ZStack {
            ScrollView {
                // The chat's own rows carry their own margins, date pill and cluster gaps.
                LazyVStack(spacing: 0) {
                    ForEach(sections) { s in
                        ForEach(Array(s.items.enumerated()), id: \.element.id) { i, item in
                            let prev = i > 0 ? s.items[i - 1].authorId : nil
                            let next = i + 1 < s.items.count ? s.items[i + 1].authorId : nil
                            let header = i == 0 ? s.title : nil
                            if let waiting = item.item {
                                row(waiting, header: header,
                                    first: prev != item.authorId, last: next != item.authorId)
                            } else if let p = item.pending {
                                pendingRow(p, header: header,
                                           first: prev != item.authorId, last: next != item.authorId)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            // ⛔ owner 2026-11-29: the header was grey with the keyboard up and navy without. Once the
            // list ran under the header (keyboard up), the system's own top edge drew its grey over
            // our wallpaper band. Off, as on the Tag sheet: the band alone, always the wallpaper.
            .scrollEdgeEffectHidden(true, for: .top)
            if count == 0 { emptyState }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header(count) }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        // owner 2026-11-28: the chat's REAL wallpaper behind the list, filling the sheet. With no
        // wallpaper this draws the plain chat background.
        // ⛔ AS THE SHEET'S OWN BACKGROUND, NOT A LAYER ON TOP OF IT (owner 2026-11-30, build 1282: a
        // thin light line along the top corners). Laid in `.background`, the picture sat over the
        // system sheet background and both were cut by the same rounded corner, so the light sheet
        // showed through the edge's soft pixels as a rim. Now the picture IS the sheet's background.
        .presentationBackground {
            ChatWallpaperBackground(cid: cid)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { s in
                    if s != sheetSize { sheetSize = s }
                }
        }
        // owner 2026-11-29: a sheet that opens at FULL height (it opened at half on 1273), grabber kept.
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task { await store.refresh(cid, force: true) }
        .sheet(item: $job) { j in
            ScheduleTimeSheet(initial: j.initial, whenOnlineOffered: whenOnlineOffered) { at, online, silent in
                run(j, at: at, whenOnline: online, silent: silent)
            }
        }
        .attachSheet(isPresented: $showAttach, expandTick: attachExpandTick,
                     onExpanded: { attachFull = $0 },
                     onDismiss: {
            attachHasSelection = false; attachShowAlbums = false; attachInAlbum = false
            attachFull = false; attachScrolled = false
            editPhoto = nil; editVideo = nil; approveMixed = nil
            if let next = afterAttachClose { afterAttachClose = nil; next() }
        }) {
            attachPanel
        }
        // The chat's Files page (recent files, Browse, photos as files).
        .sheet(isPresented: $showFilesPage, onDismiss: {
            if let j = filesJob { filesJob = nil; job = j }
        }) {
            AttachFilesPage(onBack: { showFilesPage = false },
                            onSendRecent: { url in
                                filesJob = Self.fileJob([url])
                                showFilesPage = false
                            },
                            onImported: { result in
                                if case .success(let urls) = result { filesJob = Self.fileJob(urls) }
                                showFilesPage = false
                            })
                .presentationDragIndicator(.visible)
        }
        // The chat's GIF and Location pages; what was picked opens the schedule picker once the
        // page has closed, as the Files page does.
        .sheet(isPresented: $showGifPage, onDismiss: pageClosed) { gifPage }
        .sheet(isPresented: $showLocationPage, onDismiss: pageClosed) { locationPage }
    }

    private func pageClosed() {
        if let j = pageJob { pageJob = nil; job = j }
    }

    /// The chat's GIF page (`GifPickerView`, embedded as in the attach sheet), with its "Add Caption".
    private var gifPage: some View {
        GifPickerView(onPick: { gif in
                          pageJob = .gif(gif, caption: "")
                          showGifPage = false
                      },
                      embedded: true,
                      onBack: { showGifPage = false },
                      onCaption: { gif in
                          GifCaptionDoor.present(gif) { caption in
                              pageJob = .gif(gif, caption: caption)
                              showGifPage = false
                          }
                      })
            .presentationDragIndicator(.visible)
            .environment(\.colorScheme, scheme)
    }

    /// The chat's Location page. No Share Live Location here: a live share starts now, it cannot wait.
    private var locationPage: some View {
        LocationPickerSheet(onSend: { lat, lon, label in
                                pageJob = .location(lat: lat, lon: lon, label: label)
                                showLocationPage = false
                            },
                            embedded: true,
                            onBack: { showLocationPage = false })
            .presentationDragIndicator(.visible)
    }

    /// Picked files, one scheduled message each. Only the size is looked at here (attributes, not a
    /// read): the chat's 25 MB cap refuses a bigger file at once, with the chat's words. The file
    /// itself is read off the main thread in `scheduleAll`, after its bubble shows (it was read whole
    /// here, on the main thread, before the Files page could even close).
    private static func fileJob(_ urls: [URL]) -> Job? {
        var list: [ScheduledMedia] = []
        var tooBig = false
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            if let size, size > Limits.fileUploadBytes { tooBig = true; continue }
            list.append(.file(url, name: url.lastPathComponent, size: size ?? 0))
        }
        if tooBig { ToastNotice.show(ScheduledMessages.message(for: ScheduledMessages.ScheduleError.fileTooBig)) }
        if list.isEmpty {
            if !urls.isEmpty && !tooBig { ToastNotice.show("This file can't be read.") }
            return nil
        }
        return .media(list)
    }

    /// The whole file, read off the main thread (security-scoped while it reads), checked against
    /// the cap again in case it grew since it was picked.
    private static func readFile(_ url: URL) async throws -> Data {
        let read = await Task.detached(priority: .userInitiated) { () -> Data? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try? Data(contentsOf: url)
        }.value
        guard let data = read else { throw ScheduledMessages.ScheduleError.unreadable }
        guard data.count <= Limits.fileUploadBytes else { throw ScheduledMessages.ScheduleError.fileTooBig }
        return data
    }

    // MARK: Attach (the chat's own sheet)

    /// Closes the attach sheet, then opens the schedule picker for what was chosen.
    private func closeAttach(then j: Job) {
        afterAttachClose = { job = j }
        showAttach = false
    }

    private func openPhoto(_ ui: UIImage, load: AttachPhotoLoad?) {
        // No flight out of the tile here: the editor opens as the chat's does when it has no
        // geometry to fly from, and is fed the better pictures as they arrive.
        let arrival = EditorArrival(landed: true, fullReady: load == nil)
        load?.onScreen = { arrival.image = $0 }
        load?.onFull = { arrival.image = $0; arrival.fullReady = true }
        editPhoto = SchedPhotoWrap(image: ui, arrival: arrival)
    }

    /// Photos and videos in their order; the caption rides on the first. The attach sheet closes
    /// and the time picker opens at once: each photo is made into a JPEG off the main thread in
    /// `scheduleAll`, after its sending bubble shows (all of them were encoded here first, so Send
    /// did nothing visible for a second or more on an album).
    private func scheduleMixed(_ items: [ScheduledPick], caption: String, hd: Bool) {
        var out: [ScheduledMedia] = []
        for it in items {
            let cap = out.isEmpty ? caption : ""
            switch it {
            case .image(let ui): out.append(.image(ui, caption: cap, hd: hd))
            case .video(let url): out.append(.video(url, caption: cap))
            }
        }
        guard !out.isEmpty else { return }
        closeAttach(then: .media(out))
    }

    private var attachPanel: some View {
        AttachRecentsStrip(
            onClose: { showAttach = false },
            onPickPhoto: { ui, _, load in openPhoto(ui, load: load) },
            onPickVideo: { poster, _, load in editVideo = SchedVideoWrap(poster: poster, load: load) },
            onSendVideos: { urls, caption in
                scheduleMixed(urls.map { ScheduledPick.video($0) }, caption: caption, hd: false)
            },
            onSendAlbum: { imgs, caption, _, hd in
                scheduleMixed(imgs.map { ScheduledPick.image($0) }, caption: caption, hd: hd)
            },
            onSendMixed: { items, caption, _, hd in
                scheduleMixed(items.map { ScheduledPick($0) }, caption: caption, hd: hd)
            },
            onOpenMedia: { items, _ in
                if items.count == 1, case .image(_, let ui) = items[0] {
                    openPhoto(ui, load: nil)
                } else if items.count == 1, case .video(_, let url, let thumb, _) = items[0] {
                    let load = AttachVideoLoad()   // the file is already here
                    load.deliverPlayback(url); load.deliverFile(url)
                    editVideo = SchedVideoWrap(poster: thumb, load: load)
                } else {
                    approveMixed = SchedMixedWrap(items: items)
                }
            },
            onCaptionFocused: { attachExpandTick &+= 1 },
            hasSelection: $attachHasSelection,
            showAlbums: $attachShowAlbums,
            inAlbum: $attachInAlbum,
            albumsInstant: $attachAlbumsInstant,
            onScrolledARow: { attachScrolled = $0 },
            sheetFull: attachFull,
            allowViewOnce: false)
            .contentMargins(.bottom, attachHasSelection ? 0 : Self.attachBarHeight - Self.attachRestDip,
                            for: .scrollContent)
            .overlay(alignment: .bottom) { attachSourceBar }
            .overlay(alignment: .topLeading) {
                if attachFull && attachScrolled {
                    CloseXButton(diameter: 44) { showAttach = false }
                        .padding(.leading, 12)
                        .padding(.top, 12)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: attachFull && attachScrolled)
            .onChange(of: attachShowAlbums) { _, _ in attachScrolled = false }
            .onChange(of: attachInAlbum) { _, _ in attachScrolled = false }
            // The editors open OVER the attach sheet, as in the chat; Send closes the whole stack and
            // the schedule picker opens next.
            .fullScreenCover(item: $editPhoto) { w in
                ChatImageEditor(source: w.image,
                                onSend: { data, caption, hd, _ in
                                    closeAttach(then: .media([.photo(data, caption: caption, hd: hd)]))
                                },
                                selfDismissOnSend: false,
                                arrival: w.arrival,
                                allowViewOnce: false)
                    // Scratch Card here too (owner 2026-12-01), as in the chat: not for a channel.
                    // The editor's sticker seed is not carried: a scheduled message takes no clientId
                    // (the server refuses it), so the card seeds by its message id on both phones.
                    .scratchSend(when: !look.isChannel) { data, caption, hd, cover, _ in
                        closeAttach(then: .media([.scratchPhoto(data, caption: caption, hd: hd, cover: cover)]))
                    }
                    .presentationBackground(.clear)
            }
            .fullScreenCover(item: $editVideo) { w in
                VideoApprovalView(pending: w.load,
                                  onSend: { url, caption, _ in
                                      closeAttach(then: .media([.video(url, caption: caption)]))
                                  },
                                  selfDismissOnSend: false, poster: w.poster)
                    .presentationBackground(.clear)
            }
            .fullScreenCover(item: $approveMixed) { w in
                MediaApprovalView(items: w.items,
                                  onSend: { ordered, caption, hd in
                                      scheduleMixed(ordered.map { ScheduledPick($0) }, caption: caption, hd: hd)
                                  },
                                  selfDismissOnSend: false)
                    .presentationBackground(.clear)
            }
    }

    /// The chat's source bar: the Album button and the bar of sources, in the chat's order (GIF,
    /// Files, Location). A GIF goes as the chat's GIF message (type "gif", its public url) and a
    /// place as the chat's location message (text "fariin-location:..."); the server's schedule
    /// queue takes both. No Poll: a poll cannot be scheduled yet.
    @ViewBuilder private var attachSourceBar: some View {
        if !attachHasSelection {
            HStack(spacing: 0) {
                attachAlbumButton
                Spacer(minLength: 12)
                HStack(spacing: 2) {
                    attachTile("ic_gif_tile", "GIF") {
                        afterAttachClose = { showGifPage = true }
                        showAttach = false
                    }
                    attachTile("ic_file_tile", "Files") {
                        afterAttachClose = { showFilesPage = true }
                        showAttach = false
                    }
                    attachTile("ic_location", "Location") {
                        afterAttachClose = { showLocationPage = true }
                        showAttach = false
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: Self.attachBarHeight)
                .liquidGlass(Capsule())
            }
            .padding(.horizontal, 16)
            .modifier(AttachSheetSideMargin())
            .padding(.bottom, -Self.attachRestDip)
            .transition(AttachRecentsStrip.barSwap)
        }
    }

    /// The chat's Album button: Recents -> album list -> a folder, and back one level per tap.
    private var attachAlbumButton: some View {
        Button {
            if attachInAlbum {
                attachAlbumsInstant = false
                attachInAlbum = false
                attachShowAlbums = true
            } else if attachShowAlbums {
                attachAlbumsInstant = true
                attachShowAlbums = false
            } else {
                attachAlbumsInstant = true
                attachShowAlbums = true
            }
        } label: {
            Group {
                if attachShowAlbums || attachInAlbum {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 26, weight: .regular))
                } else {
                    Image("ic_album").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 29, height: 29)
                }
            }
            .foregroundStyle(Color(.label))
            .frame(width: Self.attachBarHeight, height: Self.attachBarHeight)
            .liquidGlass(Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attachShowAlbums || attachInAlbum ? "Back" : "Albums")
    }

    /// One source inside the bar, the chat's `attachTile`: icon over label, no glass of its own.
    private func attachTile(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(icon).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 28, height: 28)
                    .foregroundStyle(.primary)
                Text(label).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.primary).lineLimit(1)
            }
            .frame(width: 72, height: Self.attachBarHeight - 8)
            .contentShape(Capsule())
        }
        .buttonStyle(StoryPressStyle())
    }

    /// The chat's attach bar numbers (`ThreadView.attachBarHeight`, `composerRestDip`).
    private static let attachBarHeight: CGFloat = 56
    private static let attachRestDip: CGFloat = 5

    // MARK: Header

    /// owner 2026-11-28: Fariin's own sheet header (the one the tag search sheet wears): round glass
    /// X on the left, "Scheduled" in the middle and the count under it. No avatar. Over the
    /// wallpaper it sits on the chat header's blur band, so the words read on any picture.
    private func header(_ count: Int) -> some View {
        TagPostsHeader(tag: "Scheduled", count: count > 0 ? count : nil,
                       unit: (one: "message", many: "messages"),
                       onClose: { dismiss() })
            // ⛔ THE WORDS FOLLOW THE WALLPAPER, AS THE CHAT'S HEADER DOES (owner 2026-11-30, build
            // 1282: dark "Scheduled" on a navy wallpaper, phone in light mode). Same measured answer
            // the chat header uses (`WallpaperBlur.headerBackdrop`), so the title, count and X glass
            // read light on a dark picture; no wallpaper keeps the app's own look.
            .environment(\.colorScheme, headerScheme)
            .background {
                HeaderBlurBand(shown: count > 0, cid: cid, pictureSize: sheetSize, edgeSize: 36)
                    .padding(.bottom, -36)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
    }

    /// owner 2026-11-28, our words: what it is, and how to make one.
    private var emptyState: some View {
        VStack(spacing: 4) {
            Text("No scheduled messages")
                .font(.system(size: 15, weight: .semibold))
            Text("Hold Send to schedule a message.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background { ReceivedBubbleSurface(dark: dark, onWallpaper: onWallpaper, blur: nil) }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 32)
    }

    // MARK: Rows

    /// THE CHAT'S OWN ROW, NOT A LOOKALIKE (owner 2026-11-29 on 1273): in a chat with a bubble
    /// style the sheet drew the SwiftUI bubble's colour (a pink-to-purple fill) while the chat drew
    /// its style, and a channel's scheduled posts came out as chat bubbles. Each row is now built by
    /// `MessageRowModelBuilder` and drawn by `MessageRowCell`, exactly as the chat list does, with a
    /// context made from the same values (`look`, the chat colour, the wallpaper): a bubble style, a
    /// Plus style, a group, and a channel's post card all come out as in the chat itself.
    private var rowContext: MessageRowContext {
        let look = self.look
        var ctx = MessageRowContext(
            me: me, cid: cid, isGroup: look.isGroup || look.isChannel, isChannel: look.isChannel,
            channelTitle: look.isChannel ? look.channelTitle : "", channelVerified: look.channelVerified,
            channelReactionsOn: false, channelCanReact: false,
            dark: dark, selecting: false, wasSelecting: false, selectedIds: [],
            highlightId: nil, firstUnreadId: nil, chatColor: chatColor,
            onWallpaper: onWallpaper, wallpaperBlur: nil,
            otherLastReadMillis: 0, iBlocked: false,
            searchTerm: "",
            nameFor: nameFor, avatarFor: look.avatarFor,
            resolveOriginal: { _ in nil })
        ctx.stylesOff = look.stylesOff
        ctx.plusStyleFor = look.plusStyleFor
        // Each bubble shows the time it goes out, not now (the chat clamps a future time).
        ctx.clampTimeToNow = false
        // Not posted yet (owner 2026-11-30, build 1282): no views eye, Reply bar or share arrow.
        ctx.notPostedYet = true
        ctx.plain = isPlain
        return ctx
    }

    /// Everything a row's drawing depends on beyond the message itself.
    private var lookKey: String {
        [dark ? "d" : "l", onWallpaper ? "w" : "p", isPlain ? "plain" : "-", chatColor?.stored ?? "-", look.token,
         look.isChannel ? "c" : (look.isGroup ? "g" : "1"), look.stylesOff ? "s0" : "s1"].joined(separator: "|")
    }

    @ViewBuilder
    private func row(_ item: ScheduledItem, header: String?, first: Bool, last: Bool) -> some View {
        let m = shownMessage(item)
        let override = editOverrides[item.id]
        ScheduledRowView(message: m, ctx: rowContext, cid: cid, header: header, first: first, last: last,
                         key: "\(item.id)|\(item.msgJSON.hashValue)|\(item.shownAt.timeIntervalSince1970)|\(header ?? "-")|\(first)|\(last)|\(lookKey)|\(override ?? "-")",
                         menu: { uiMenu(item, m) })
            .frame(maxWidth: .infinity)
    }

    /// The row's message as drawn: with the new words while an edit is still saving.
    private func shownMessage(_ item: ScheduledItem) -> Message {
        var m = decoded.message(for: item)
        if let t = editOverrides[item.id] { m.text = t }
        return m
    }

    /// The long-press menu (owner 2026-11-29): a UIKit menu on the row itself, so the lift is the
    /// bubble alone, as in the chat (see `ScheduledRowView.Host.bubblePreview`), not the whole row
    /// with its date pill on a grey card, which is what SwiftUI's `.contextMenu` lifted.
    private func uiMenu(_ item: ScheduledItem, _ m: Message) -> UIMenu {
        var main: [UIMenuElement] = [
            UIAction(title: "Send Now", image: UIImage(systemName: "paperplane")) { _ in sendNow(item) },
            UIAction(title: "Reschedule", image: UIImage(named: "ic_schedule")?.withRenderingMode(.alwaysTemplate)) { _ in
                job = .reschedule(item)
            },
        ]
        // A place's words are its marker ("fariin-location:..."): nothing to copy or edit.
        let isPlace = m.locationCard != nil
        if !m.text.isEmpty && !isPlace {
            main.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = m.text
                ToastNotice.show("Message copied to clipboard")
            })
        }
        if item.authorId == me, !isPlace, ["text", "image", "video", "file"].contains(item.type) {
            main.append(UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { _ in
                editing = item
                text = m.text
                fieldFocused = true
            })
        }
        main.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
            askDelete(item)
        })
        var out: [UIMenuElement] = [UIMenu(options: .displayInline, children: main)]
        if store.waiting(cid).count > 1 {
            out.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Clear All", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    askClearAll()
                },
            ]))
        }
        return UIMenu(children: out)
    }

    /// A message on its way (owner 2026-11-29: photos and files took long to appear). Drawn at once
    /// from the phone's own copy, as the chat's sending bubble, while it seals and uploads.
    private func pendingRow(_ p: PendingScheduled, header: String?, first: Bool, last: Bool) -> some View {
        ScheduledRowView(message: p.message, ctx: rowContext, cid: cid, header: header, first: first, last: last,
                         key: "\(p.id)|\(header ?? "-")|\(first)|\(last)|\(lookKey)")
            .frame(maxWidth: .infinity)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 6) {
            // ⛔ THE CHAT'S COMPOSER, ON ITS OWN METRICS — owner 2026-11-28 "you are not using my
            // design". The real bar is a UIKit view tied to ThreadView's state (keyboard lift,
            // voice, stickers, mentions), too much to embed here safely, so this bar is drawn to
            // `ChatComposerView`'s numbers instead: 40pt glass "+" with his `ic_composer_plus`,
            // 8pt gaps, a glass pill of radius 20 with a 17pt field on 9 / 14 insets growing to six
            // lines, and the round send in the chat's own colour with the bold 17pt arrow (a tick
            // while editing). Send still opens the schedule picker (`sendTapped`).
            HStack(alignment: .bottom, spacing: Self.gap) {
                // The chat's attach sheet, not a menu (owner 2026-11-29), from the chat's own "+"
                // button (`ScheduledPlusButton`). Kept while editing, as the chat keeps its +; a
                // scheduled message's media is not replaced in v1, so it says so instead of opening.
                ScheduledPlusButton {
                    if editing != nil {
                        ToastNotice.show("Finish editing first")
                        return
                    }
                    fieldFocused = false
                    showAttach = true
                }
                .frame(width: Self.button, height: Self.button)
                // The chat's edit strip INSIDE the pill, above the words (owner 2026-11-29): the
                // composer's own `ComposerBannerView` with the chat's "Edit Message" banner.
                VStack(spacing: 0) {
                    if let e = editing {
                        ScheduledEditBanner(banner: editBanner(e)) { editing = nil; text = "" }
                    }
                    TextField("Message", text: $text, axis: .vertical)
                        .font(.system(size: 17))
                        .lineLimit(1...6)
                        .focused($fieldFocused)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .frame(minHeight: Self.button)
                }
                .liquidGlass(RoundedRectangle(cornerRadius: Self.button / 2, style: .continuous), interactive: true)
                let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button { sendTapped() } label: {
                    Image(systemName: editing != nil ? "checkmark" : "arrow.up")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        .frame(width: Self.button, height: Self.button)
                        .background(Circle().fill(sendTint))
                        .liquidGlass(Circle(), interactive: true, tint: sendTint)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled((empty && editing?.type == "text") || (empty && editing == nil) || busy)
                .opacity(((empty && editing == nil) || busy) ? 0.5 : 1)
                .accessibilityLabel(editing != nil ? "Save" : "Schedule Message")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    /// The chat's edit banner for this message (`ThreadView`'s `edit:` banner: title "Edit Message",
    /// the message's words as the detail).
    private func editBanner(_ item: ScheduledItem) -> ChatComposerBanner {
        let m = decoded.message(for: item)
        let words: String = {
            if !m.text.isEmpty { return m.text }
            switch item.type {
            case "image": return "Photo"
            case "video": return "Video"
            case "file": return m.fileName ?? "File"
            default: return ""
            }
        }()
        return ChatComposerBanner(id: "edit:\(item.id)", style: .edit, title: "Edit Message",
                                  detail: .text(words), thumb: Self.editThumb(m), footnote: nil)
    }

    /// The media's picture in place of the pencil, as the chat's edit banner shows it
    /// (`ThreadView.replyThumb`, the kinds a scheduled message can be: photo, album, video).
    private static func editThumb(_ m: Message) -> ChatComposerBanner.Thumb? {
        if let local = m.localImageData, let ui = UIImage(data: local) { return .image(ui) }
        if m.isImage, let url = m.imageUrl { return .cached(url: url) }
        if m.isAlbum, let first = m.album.first { return .cached(url: first.imageUrl) }
        if m.isVideo, let url = m.thumbUrl { return .cached(url: url) }
        return nil
    }

    /// `ChatComposerView.M.button` and `.gap` (that enum is private to the UIKit file).
    private static let button: CGFloat = 40
    private static let gap: CGFloat = 8

    // MARK: Actions

    private func sendTapped() {
        if let item = editing {
            // The new words show at once and the bar is free; the seal and the save run behind.
            // Refused: the bubble goes back to its old words, the edit comes back to the bar (if
            // the bar is still empty) and the usual error shows.
            let typed = text
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty || item.type != "text" else { return }
            editOverrides[item.id] = words
            editing = nil
            text = ""
            fieldFocused = false
            Task {
                do {
                    try await store.edit(item, text: typed)
                } catch {
                    // A newer edit of this row is saving (the store runs them in order): its words
                    // stand, this one's do not come back to the bar.
                    if editOverrides[item.id] == words && editing == nil && text.isEmpty {
                        editing = item
                        text = typed
                    }
                    ToastNotice.show(ScheduledMessages.message(for: error))
                }
                // Only our own override: a later edit of this row may still be saving.
                if editOverrides[item.id] == words { editOverrides[item.id] = nil }
            }
            return
        }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        fieldFocused = false
        job = .text(words)
    }

    /// ⛔ THE BUBBLE FIRST, THEN THE WORK (owner 2026-11-29: photos and files sent from this sheet
    /// took a long time to show). Before, nothing appeared until the photo was sealed, uploaded and
    /// the server had answered, and the send button stayed dimmed meanwhile. Now each message shows
    /// at once as the chat's sending bubble (the phone's own preview), and every item seals and
    /// uploads on its own task, side by side, as chat sends do. The server publishes in `at` order,
    /// so items picked together are a millisecond apart and still go out in pick order.
    private func run(_ j: Job, at: Date?, whenOnline: Bool, silent: Bool) {
        switch j {
        case .reschedule(let item):
            Task {
                do { try await store.reschedule(item, at: at, whenOnline: whenOnline) }
                catch { ToastNotice.show(ScheduledMessages.message(for: error)) }
            }
        case .text(let words):
            let typed = text
            text = ""
            let id = Self.localId()
            var bubble = Message(localText: words, authorId: me, clientId: id, replyTo: nil, sendState: .sending)
            bubble.createdAt = at ?? Date()
            pending.append(PendingScheduled(id: id, message: bubble, at: at, whenOnline: whenOnline))
            Task {
                do {
                    try await store.scheduleText(cid: cid, text: words, at: at, whenOnline: whenOnline, silent: silent)
                } catch {
                    if text.isEmpty { text = typed }   // the words come back
                    ToastNotice.show(ScheduledMessages.message(for: error))
                }
                pending.removeAll { $0.id == id }
            }
        case .media(var list):
            // Words left in the field ride as the first item's caption, the way a send does.
            let field = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !field.isEmpty, let first = list.first, first.caption.isEmpty {
                list[0] = first.withCaption(field)
                text = ""
            }
            scheduleAll(list, at: at, whenOnline: whenOnline, silent: silent)
        case .gif(let gif, let picked):
            // Words left in the field ride as the GIF's caption, as they do on a photo.
            let typed = text
            let field = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let tookField = picked.isEmpty && !field.isEmpty
            let caption = tookField ? field : picked
            if tookField { text = "" }
            let id = Self.localId()
            var bubble = Message(localGifUrl: gif.url, width: gif.width, height: gif.height,
                                 authorId: me, clientId: id, sendState: .sending, text: caption)
            bubble.createdAt = at ?? Date()
            pending.append(PendingScheduled(id: id, message: bubble, at: at, whenOnline: whenOnline))
            Task {
                do {
                    try await store.scheduleGif(cid: cid, gif: gif, caption: caption,
                                                at: at, whenOnline: whenOnline, silent: silent)
                } catch {
                    if tookField && text.isEmpty { text = typed }   // the words come back
                    ToastNotice.show(ScheduledMessages.message(for: error))
                }
                pending.removeAll { $0.id == id }
            }
        case .location(let lat, let lon, let label):
            // The chat's location message (`ThreadView.sendLocationShare`): a text marker, sealed
            // like any text. The words in the field stay there.
            let marker = Message.locationMarkerText(lat: lat, lon: lon, label: label)
            let id = Self.localId()
            var bubble = Message(localText: marker, authorId: me, clientId: id, replyTo: nil, sendState: .sending)
            bubble.createdAt = at ?? Date()
            pending.append(PendingScheduled(id: id, message: bubble, at: at, whenOnline: whenOnline))
            Task {
                do {
                    try await store.scheduleText(cid: cid, text: marker, at: at, whenOnline: whenOnline, silent: silent)
                } catch {
                    ToastNotice.show(ScheduledMessages.message(for: error))
                }
                pending.removeAll { $0.id == id }
            }
        }
    }

    private static func localId() -> String { "sched-local-" + UUID().uuidString }

    /// The picked photos, videos and files, in their order. Each bubble shows as soon as its small
    /// preview is made (off the main thread, one at a time, in order). Then the photos still held as
    /// UIImages (album and mixed picks) are made into full JPEGs one after another, never all at
    /// once: each encode decodes the whole bitmap (about 48 MB for 12 MP), and an album encoded in
    /// parallel could get the app killed partway, leaving some photos scheduled and others not.
    /// Each item's seal, upload and hand-over then runs on its own, exactly as `ChatService` does
    /// for a send; the 2 ms steps keep the scheduled order.
    private func scheduleAll(_ list: [ScheduledMedia], at: Date?, whenOnline: Bool, silent: Bool) {
        let me = self.me
        let ids = list.map { _ in Self.localId() }
        let times = list.indices.map { i in at.map { $0.addingTimeInterval(Double(i) * 0.002) } }
        // A box the Task mutates, so the Task never names `list`: a captured `list` would keep every
        // full UIImage alive until the whole loop ends (review 2026-11-29, ~48 MB per photo).
        let box = ScheduledMediaBox(list)
        let count = list.count
        Task {
            for i in 0..<count {
                var bubble = await Self.bubble(for: box.items[i], id: ids[i], me: me)
                bubble.createdAt = times[i] ?? Date()
                pending.append(PendingScheduled(id: ids[i], message: bubble, at: times[i], whenOnline: whenOnline))
            }
            for i in 0..<count {
                let id = ids[i]
                if case .image(let ui, let caption, let hd) = box.items[i] {
                    let data = await ScheduledPreview.jpeg(ui, hd: hd)
                    guard let data else {
                        box.items[i] = .photo(Data(), caption: "", hd: false)   // let the UIImage go
                        ToastNotice.show(ScheduledMessages.message(for: ScheduledMessages.ScheduleError.photo))
                        pending.removeAll { $0.id == id }
                        continue
                    }
                    // The full UIImage is let go here, not kept through the upload.
                    box.items[i] = .photo(data, caption: caption, hd: hd)
                }
                let media = box.items[i], itemAt = times[i]
                box.items[i] = .photo(Data(), caption: "", hd: false)   // the upload Task holds its own copy
                Task {
                    do { try await upload(media, at: itemAt, whenOnline: whenOnline, silent: silent) }
                    catch { ToastNotice.show(ScheduledMessages.message(for: error)) }
                    pending.removeAll { $0.id == id }
                }
            }
        }
    }

    /// The sending bubble for one item, from a small preview made off the main thread.
    private static func bubble(for media: ScheduledMedia, id: String, me: String) async -> Message {
        switch media {
        case .photo(let data, let caption, _), .scratchPhoto(let data, let caption, _, _):
            let pv = await ScheduledPreview.photo(data)
            var bubble = Message(localImageData: pv.thumb, width: Double(pv.size.width), height: Double(pv.size.height),
                                 authorId: me, clientId: id, sendState: .sending)
            bubble.text = caption
            return bubble
        case .image(let ui, let caption, _):
            let pv = await ScheduledPreview.photo(ui)
            var bubble = Message(localImageData: pv.thumb, width: Double(pv.size.width), height: Double(pv.size.height),
                                 authorId: me, clientId: id, sendState: .sending)
            bubble.text = caption
            return bubble
        case .video(let url, let caption):
            let pv = await ScheduledPreview.video(url)
            var bubble = Message(localVideoThumb: pv.thumb, duration: pv.duration,
                                 width: Double(pv.size.width), height: Double(pv.size.height),
                                 authorId: me, clientId: id, sendState: .sending)
            bubble.text = caption
            return bubble
        case .file(_, let name, let size):
            return Message(localFileName: name, fileSize: size, authorId: me, clientId: id, sendState: .sending)
        }
    }

    /// The seal, upload and hand-over of one item.
    private func upload(_ media: ScheduledMedia, at: Date?, whenOnline: Bool, silent: Bool) async throws {
        switch media {
        case .photo(let data, let caption, let hd):
            try await store.schedulePhoto(cid: cid, data: data, caption: caption, quality: PhotoQuality(hd: hd),
                                          at: at, whenOnline: whenOnline, silent: silent)
        case .scratchPhoto(let data, let caption, let hd, let cover):
            try await store.schedulePhoto(cid: cid, data: data, caption: caption, quality: PhotoQuality(hd: hd),
                                          scratch: cover, at: at, whenOnline: whenOnline, silent: silent)
        case .image(let ui, let caption, let hd):
            guard let data = await ScheduledPreview.jpeg(ui, hd: hd) else {
                throw ScheduledMessages.ScheduleError.photo
            }
            try await store.schedulePhoto(cid: cid, data: data, caption: caption, quality: PhotoQuality(hd: hd),
                                          at: at, whenOnline: whenOnline, silent: silent)
        case .video(let url, let caption):
            try await store.scheduleVideo(cid: cid, url: url, caption: caption, at: at, whenOnline: whenOnline, silent: silent)
        case .file(let url, let name, _):
            let data = try await Self.readFile(url)
            try await store.scheduleFile(cid: cid, data: data, fileName: name, at: at, whenOnline: whenOnline, silent: silent)
        }
    }

    private func sendNow(_ item: ScheduledItem) {
        Task {
            do { try await store.sendNow([item.id], cid: cid) }
            catch { ToastNotice.show(ScheduledMessages.message(for: error)) }
        }
    }

    private func askDelete(_ item: ScheduledItem) {
        GlassConfirmDoor.show(title: "Delete Scheduled Message", message: "This message will not be sent.",
                              confirm: "Delete") {
            Task {
                do { try await store.delete([item.id], cid: cid) }
                catch { ToastNotice.show(ScheduledMessages.message(for: error)) }
            }
        }
    }

    private func askClearAll() {
        GlassConfirmDoor.show(title: "Clear Scheduled Messages",
                              message: "This will delete all scheduled messages in this chat.",
                              confirm: "Delete All") {
            let ids = store.waiting(cid).map(\.id)
            Task {
                do {
                    try await store.delete(ids, cid: cid)
                    ToastNotice.show("Scheduled messages cleared")
                } catch { ToastNotice.show(ScheduledMessages.message(for: error)) }
            }
        }
    }

}

/// How a chat draws its rows, for the Scheduled sheet (owner 2026-11-29). ThreadView fills it from
/// the values its own list context uses; `token` changes whenever the Plus styles do.
struct ScheduledRowLook {
    var isGroup = false
    var isChannel = false
    var channelTitle = ""
    var channelVerified = false
    var stylesOff = false
    var plusStyleFor: (String) -> BubbleStyle? = { _ in nil }
    var avatarFor: (String) -> String? = { _ in nil }
    var token = ""
}

/// Decoded scheduled messages by id, reused while the row's data is the same. A reference type so
/// filling it from a view body does not count as a state change.
final class ScheduledDecodeCache {
    private var map: [String: (key: String, message: Message)] = [:]

    func message(for item: ScheduledItem) -> Message {
        let key = "\(item.msgJSON.hashValue)|\(item.shownAt.timeIntervalSince1970)|\(item.authorId)"
        if let hit = map[item.id], hit.key == key { return hit.message }
        let m = item.message()
        map[item.id] = (key, m)
        return m
    }
}

/// One of the chat's real rows (`MessageRowCell`, built by `MessageRowModelBuilder` and laid out by
/// `MessageRowLayout`, as in the chat list) for a scheduled message. Built again only when `key` or
/// the width changes. Not interactive: the sheet's own long-press menu sits on top of it.
struct ScheduledRowView: UIViewRepresentable {
    let message: Message
    let ctx: MessageRowContext
    let cid: String
    var header: String?
    var first = true
    var last = true
    let key: String
    /// The long-press menu; nil = no menu (a message still on its way).
    var menu: (() -> UIMenu?)? = nil

    final class Host: UIView, UIContextMenuInteractionDelegate {
        let cell = MessageRowCell(frame: .zero)
        var key = ""
        var width: CGFloat = 0
        var height: CGFloat = 1
        /// The bubble's frame and corners in this view, for the lift (from the row's plan).
        var bubbleRect: CGRect?
        var bubbleRadii: BubbleRadii?
        var menuProvider: (() -> UIMenu?)? {
            didSet {
                if menuProvider != nil, interaction == nil {
                    let i = UIContextMenuInteraction(delegate: self)
                    addInteraction(i)
                    interaction = i
                }
            }
        }
        private var interaction: UIContextMenuInteraction?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            // The row draws only; the long press is this view's own menu.
            cell.isUserInteractionEnabled = false
            addSubview(cell)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            guard let provider = menuProvider else { return nil }
            // Only a press on the bubble opens it, as in the chat (not the date pill or the margin).
            if let r = bubbleRect, !r.insetBy(dx: -6, dy: -6).contains(location) { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in provider() }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configuration: UIContextMenuConfiguration,
                                    highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
            bubblePreview()
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configuration: UIContextMenuConfiguration,
                                    dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
            bubblePreview()
        }

        /// The bubble alone: the row cut to the bubble's own shape, nothing behind it.
        private func bubblePreview() -> UITargetedPreview? {
            guard window != nil else { return nil }
            let params = UIPreviewParameters()
            params.backgroundColor = .clear
            if let r = bubbleRect, let radii = bubbleRadii {
                let path = BubbleShape.path(r.size, radii, continuous: true)   // the drawn bubble's corners
                path.apply(CGAffineTransform(translationX: r.minX, y: r.minY))
                params.visiblePath = path
                params.shadowPath = path
            }
            return UITargetedPreview(view: self, parameters: params)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            cell.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        }

        /// The row's media plays only while the row is in a window: off when the list drops it
        /// (scrolled away or the sheet closed), back on when it returns.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { cell.setOnScreen(false) } else if !key.isEmpty { cell.setOnScreen(true) }
        }
    }

    func makeUIView(context: Context) -> Host { Host(frame: .zero) }

    static func dismantleUIView(_ host: Host, coordinator: ()) {
        host.cell.setOnScreen(false)
    }

    func updateUIView(_ host: Host, context: Context) {
        host.menuProvider = menu
        show(in: host, width: host.width > 0 ? host.width : AppWindow.bounds.width)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Host, context: Context) -> CGSize? {
        let w = proposal.width ?? AppWindow.bounds.width
        guard w.isFinite, w > 0 else { return nil }
        show(in: uiView, width: w)
        return CGSize(width: w, height: uiView.height)
    }

    private func show(in host: Host, width: CGFloat) {
        let full = key + "|\(Int(width.rounded()))"
        guard full != host.key else { return }
        host.key = full
        host.width = width
        // The chat's own gaps (`ThreadView.rowGeometry`): none under a date pill, 14 above a new
        // cluster, 2 inside one.
        guard let model = MessageRowModelBuilder.model(for: message, at: 0, ctx: ctx,
                                                       isFirstInCluster: first, isLastInCluster: last,
                                                       dateHeader: header,
                                                       topSpacing: header != nil ? 0 : (first ? 14 : 2)) else {
            host.height = 1
            return
        }
        let plan = MessageRowLayout.plan(model, width: width)
        host.height = plan.height
        if case .bubble(let b) = plan.body {
            host.bubbleRect = b.bubble
            host.bubbleRadii = b.radii
        } else {
            host.bubbleRect = nil
            host.bubbleRadii = nil
        }
        host.cell.frame = CGRect(x: 0, y: 0, width: width, height: plan.height)
        host.cell.setOnScreen(false)   // the old row's media stops before the cell shows a new one
        host.cell.configure(model, plan: plan, cid: cid)
        host.cell.setOnScreen(host.window != nil)
        host.setNeedsLayout()
    }
}

/// A photo or a video picked in the attach sheet, in pick order.
enum ScheduledPick {
    case image(UIImage)
    case video(URL)

    init(_ m: ApprovalMedia) {
        switch m {
        case .image(_, let ui): self = .image(ui)
        case .video(_, let url, _, _): self = .video(url)
        }
    }

    init(_ m: SendMedia) {
        switch m {
        case .image(let ui): self = .image(ui)
        case .video(let url, _, _): self = .video(url)
        }
    }
}

struct SchedPhotoWrap: Identifiable {
    let id = UUID()
    let image: UIImage
    let arrival: EditorArrival
}

struct SchedVideoWrap: Identifiable {
    let id = UUID()
    let poster: UIImage?
    let load: AttachVideoLoad
}

struct SchedMixedWrap: Identifiable {
    let id = UUID()
    let items: [ApprovalMedia]
}

/// A scheduled message still on its way to the server, drawn from the phone's own copy.
struct PendingScheduled: Identifiable {
    let id: String
    var message: Message
    let at: Date?
    let whenOnline: Bool
}

/// One picked item for the Scheduled sheet; each becomes its own scheduled message.
/// Holds a schedule's items so the scheduling Task can let each full UIImage go (review 2026-11-29).
@MainActor final class ScheduledMediaBox {
    var items: [ScheduledMedia]
    init(_ items: [ScheduledMedia]) { self.items = items }
}

enum ScheduledMedia {
    case photo(Data, caption: String, hd: Bool)
    /// A picked photo not yet made into a JPEG (an album or mixed pick); `scheduleAll` encodes it
    /// off the main thread after its bubble shows.
    case image(UIImage, caption: String, hd: Bool)
    case video(URL, caption: String)
    /// The picked file's URL (read in `scheduleAll`, off the main thread) and its size on disk.
    case file(URL, name: String, size: Int)
    /// A Scratch Card photo (owner 2026-12-01: "in Scheduled I can't send a scratch card image"):
    /// the editor's JPEG and the cover picked on it.
    case scratchPhoto(Data, caption: String, hd: Bool, cover: ScratchCover)

    var caption: String {
        switch self {
        case .photo(_, let c, _), .image(_, let c, _), .video(_, let c): return c
        case .scratchPhoto(_, let c, _, _): return c
        case .file: return ""
        }
    }

    func withCaption(_ c: String) -> ScheduledMedia {
        switch self {
        case .photo(let d, _, let hd): return .photo(d, caption: c, hd: hd)
        case .scratchPhoto(let d, _, let hd, let cover): return .scratchPhoto(d, caption: c, hd: hd, cover: cover)
        case .image(let ui, _, let hd): return .image(ui, caption: c, hd: hd)
        case .video(let u, _): return .video(u, caption: c)
        case .file: return self
        }
    }
}

/// Small previews for the sending bubble, made off the main thread (no full decode of the photo).
enum ScheduledPreview {
    /// The photo to send, as the album path made it (quality 0.95 for HD, else 0.85).
    static func jpeg(_ image: UIImage, hd: Bool) async -> Data? {
        await Task.detached(priority: .userInitiated) { () -> Data? in
            image.jpegData(compressionQuality: hd ? 0.95 : 0.85)
        }.value
    }

    /// The sending bubble's small picture of a picked photo (at most 800 px on its long side).
    static func photo(_ image: UIImage) async -> (thumb: Data, size: CGSize) {
        await Task.detached(priority: .userInitiated) { () -> (thumb: Data, size: CGSize) in
            let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
            guard px.width >= 1, px.height >= 1 else { return (Data(), CGSize(width: 1, height: 1)) }
            let k = min(1, 800 / max(px.width, px.height))
            let target = CGSize(width: max(1, (px.width * k).rounded()), height: max(1, (px.height * k).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let data = UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: 0.7) { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
            return (data, target)
        }.value
    }

    static func photo(_ data: Data) async -> (thumb: Data, size: CGSize) {
        await Task.detached(priority: .userInitiated) { () -> (thumb: Data, size: CGSize) in
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 800,
            ]
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                return (Data(), CGSize(width: 1, height: 1))
            }
            let ui = UIImage(cgImage: cg)
            return (ui.jpegData(compressionQuality: 0.7) ?? Data(), CGSize(width: cg.width, height: cg.height))
        }.value
    }

    static func video(_ url: URL) async -> (thumb: Data, size: CGSize, duration: Double) {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 800, height: 800)
        let duration = ((try? await asset.load(.duration))?.seconds).flatMap { $0.isFinite ? $0 : nil } ?? 0
        guard let cg = try? await gen.image(at: .zero).image else {
            return (Data(), CGSize(width: 16, height: 9), duration)
        }
        let ui = UIImage(cgImage: cg)
        return (ui.jpegData(compressionQuality: 0.7) ?? Data(), CGSize(width: cg.width, height: cg.height), duration)
    }
}

/// ⛔ THE CHAT'S OWN "+" — owner 2026-11-29 on the shipped build: the sheet's + was a look-alike, and
/// the attach sheet grew out of (and shrank back into) the CHAT's hidden +, leaving a ghost circle
/// beside this one. This is the composer's button itself (`ChatComposerView.glassButton`, the same
/// glass, glyph `ic_composer_plus`, 40pt), and its touch-down makes it the attach sheet's source
/// (`AttachSource.use`), exactly as the composer's + does: the sheet opens from it, lands on it,
/// and hides it (`setLifted`) while its copy is the one moving.
struct ScheduledPlusButton: UIViewRepresentable {
    var action: () -> Void

    final class Coordinator {
        var action: () -> Void = {}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let b = ChatComposerView.glassButton(symbol: "plus", size: 17, weight: .regular, color: .label)
        b.configuration?.image = UIImage(named: "ic_composer_plus")
        b.accessibilityLabel = "Attach"
        let c = context.coordinator
        c.action = action
        b.addAction(UIAction { [weak b] _ in
            Haptics.prepare(.light)
            if let b { ChatComposerView.AttachSource.use(b) }
        }, for: .touchDown)
        // The source is claimed again here: VoiceOver, Full Keyboard Access and Switch Control
        // send only this action, with no touch-down, and the sheet then flew from the chat's +.
        b.addAction(UIAction { [weak b] _ in
            Haptics.impact(.light)
            if let b { ChatComposerView.AttachSource.use(b) }
            c.action()
        }, for: .primaryActionTriggered)
        return b
    }

    func updateUIView(_ b: UIButton, context: Context) { context.coordinator.action = action }

    /// The sheet is closing: the chat's own "+" becomes the attach source again.
    static func dismantleUIView(_ b: UIButton, coordinator: Coordinator) {
        ChatComposerView.AttachSource.release(b)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        CGSize(width: 40, height: 40)
    }
}

/// The composer's own banner view (`ComposerBannerView`), for the Scheduled sheet's edit strip, so
/// it is the chat's drawing and not a copy (owner 2026-11-29).
struct ScheduledEditBanner: UIViewRepresentable {
    let banner: ChatComposerBanner
    var onClose: () -> Void

    func makeUIView(context: Context) -> ComposerBannerView {
        let v = ComposerBannerView()
        v.configure(banner, accent: .label)
        v.onClose = onClose
        return v
    }

    func updateUIView(_ v: ComposerBannerView, context: Context) {
        v.configure(banner, accent: .label)
        v.onClose = onClose
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerBannerView, context: Context) -> CGSize? {
        let w = proposal.width ?? AppWindow.bounds.width
        guard w.isFinite, w > 0 else { return nil }
        return CGSize(width: w, height: ComposerBannerView.height(for: banner))
    }
}
