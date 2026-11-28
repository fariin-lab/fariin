import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Schedule Message sheet (owner 2026-11-28, the reference app's picker in our glass)
//
// Round glass X on the left, "Schedule Message", round glass mute toggle on the right; a month
// calendar; a Time row; one blue button that says when it goes ("Send today at 10:15 AM"), and
// "Send When Online" under it in a 1:1 whose last seen I can see. Default = the next 5-minute mark;
// earliest one minute from now, latest a year.
struct ScheduleTimeSheet: View {
    var whenOnlineOffered: Bool
    var onPick: (_ at: Date?, _ whenOnline: Bool, _ silent: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var date: Date
    @State private var silent: Bool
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

    /// The next 5-minute mark (14:32 -> 14:35), the reference app's default.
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
        VStack(spacing: 0) {
            ZStack {
                Text("Schedule Message").font(.system(size: 17, weight: .semibold))
                HStack {
                    circle("xmark", label: "Close") { dismiss() }
                    Spacer()
                    // No sound switch here (owner 2026-11-28: only Schedule Message, no Send Without
                    // Sound). An empty circle-sized space keeps the title centred.
                    Color.clear.frame(width: 44, height: 44)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)

            DatePicker("", selection: $date, in: minDate...maxDate, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .tint(Theme.defaultBubble(dark))
                .padding(.horizontal, 11)
                .padding(.top, 4)

            Divider().padding(.horizontal, 39)
            HStack {
                Text("Time").font(.system(size: 17))
                Spacer()
                DatePicker("", selection: $date, in: minDate...maxDate, displayedComponents: .hourAndMinute)
                    .labelsHidden()
            }
            .frame(height: 56)
            .padding(.horizontal, 39)
            Divider().padding(.horizontal, 39)

            Spacer(minLength: 16)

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
            .padding(.horizontal, 30)

            // Owner 2026-11-28: no Send When Online (only Schedule Message). Kept off, not deleted.
            if false && whenOnlineOffered {
                Button {
                    dismiss()
                    onPick(nil, true, silent)
                } label: {
                    Text("Send When Online")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.defaultBubble(dark))
                        .frame(maxWidth: .infinity).frame(height: 52)
                        .background(Capsule().fill(Theme.defaultBubble(dark).opacity(0.1)))
                        .liquidGlass(Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 30)
                .padding(.top, 8)
            }
        }
        .padding(.bottom, 12)
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
    }

    private func circle(_ symbol: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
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

    /// owner 2026-11-28 "make it a sheet": half height for a short list (1 to 3 messages, or none),
    /// full height when there are more, so the list never opens cut in half. Read once at open;
    /// the person drags between the two after that.
    @State private var detent: PresentationDetent
    /// The sheet's own box, so the header band's copy of the wallpaper lines up with the picture.
    @State private var sheetSize: CGSize = .zero

    init(cid: String, me: String, whenOnlineOffered: Bool, nameFor: @escaping (String) -> String = { _ in "" }) {
        self.cid = cid
        self.me = me
        self.whenOnlineOffered = whenOnlineOffered
        self.nameFor = nameFor
        _detent = State(initialValue: ScheduledMessages.shared.waiting(cid).count > 3 ? .large : .medium)
    }

    /// This chat's wallpaper and bubble colour, read the way ThreadView reads them (the `version`
    /// touches make a change in the picker re-render this sheet too).
    private var onWallpaper: Bool {
        let w = WallpaperStore.shared
        _ = w.version
        return w.hasWallpaper(for: cid)
    }
    private var chatColor: ChatColorSpec? {
        _ = ChatColorStore.shared.version
        _ = WallpaperStore.shared.version
        return ChatColorStore.shared.color(for: cid)
    }
    /// The send button wears the chat's colour, exactly as the composer's does (`sendTint`).
    private var sendTint: Color { chatColor?.swatch ?? Theme.defaultBubble(dark) }

    @State private var text = ""
    @State private var editing: ScheduledItem?
    @State private var job: Job?
    @State private var busy = false
    @State private var showPhotos = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFiles = false
    @FocusState private var fieldFocused: Bool

    /// What the picker is open for.
    enum Job: Identifiable {
        case text(String)
        case reschedule(ScheduledItem)
        case photo(Data)
        case video(URL)
        case file(Data, String)
        var id: String {
            switch self {
            case .text: return "text"
            case .reschedule(let i): return "re-" + i.id
            case .photo: return "photo"
            case .video: return "video"
            case .file: return "file"
            }
        }
        var initial: Date? { if case .reschedule(let i) = self { return i.at } else { return nil } }
    }

    private struct DaySection: Identifiable {
        let id: String
        let title: String
        let items: [ScheduledItem]
    }

    private var sections: [DaySection] {
        let cal = Calendar.current
        var out: [DaySection] = []
        for item in store.waiting(cid) {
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
        let count = store.waiting(cid).count
        ZStack {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(sections) { s in
                        datePill(s.title)
                        ForEach(s.items) { item in row(item) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            if count == 0 { emptyState }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header(count) }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        // owner 2026-11-28: the chat's REAL wallpaper behind the list, filling the sheet (the sheet's
        // own rounded corners clip it). With no wallpaper this draws the plain chat background.
        .background {
            ChatWallpaperBackground(cid: cid)
                .ignoresSafeArea()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { s in
                    if s != sheetSize { sheetSize = s }
                }
        }
        // owner 2026-11-28 "make it a sheet, don't make it a full page": our standard page sheet,
        // half and full height with the grabber, like the other Fariin sheets.
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .task { await store.refresh(cid, force: true) }
        .sheet(item: $job) { j in
            ScheduleTimeSheet(initial: j.initial, whenOnlineOffered: whenOnlineOffered) { at, online, silent in
                run(j, at: at, whenOnline: online, silent: silent)
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItem, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task { await pickedLibrary(item) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { ToastNotice.show("This file can't be read."); return }
            job = .file(data, url.lastPathComponent)
        }
    }

    // MARK: Header

    /// owner 2026-11-28: Fariin's own sheet header (the one the tag search sheet wears): round glass
    /// X on the left, "Scheduled" in the middle and the count under it. No avatar. Over the
    /// wallpaper it sits on the chat header's blur band, so the words read on any picture.
    private func header(_ count: Int) -> some View {
        TagPostsHeader(tag: "Scheduled", count: count > 0 ? count : nil,
                       unit: (one: "message", many: "messages"),
                       onClose: { dismiss() })
            .background {
                HeaderBlurBand(shown: count > 0, cid: cid, pictureSize: sheetSize, edgeSize: 36)
                    .padding(.bottom, -36)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
    }

    /// owner 2026-11-28: the chat's own date pill, not a glass capsule: the incoming bubble's
    /// surface (flat grey, or the frosted one on a wallpaper) with the 12pt semibold words and the
    /// 12 / 5 padding `MessageRowLayout` gives a `.pill` notice, and the wallpaper rim.
    private func datePill(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background { ReceivedBubbleSurface(dark: dark, onWallpaper: onWallpaper, blur: nil) }
            .clipShape(Capsule())
            .overlay {
                Capsule().strokeBorder(onWallpaper ? Theme.bubbleRim(dark) : Color.white.opacity(0.06),
                                       lineWidth: onWallpaper ? Theme.hairline : 0.5)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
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

    @ViewBuilder
    private func row(_ item: ScheduledItem) -> some View {
        let m = item.message()
        // owner 2026-11-28: the bubble as THIS chat draws it: its colour for mine, and the wallpaper
        // surface for theirs. No blur slice: that is cut against the full-screen window and the
        // sheet is not it, so a wallpapered sheet takes the frosted fallback (as the chat peek does).
        MessageBubble(message: m, isMe: m.authorId == me, dark: dark, cid: cid,
                      onWallpaper: onWallpaper, wallpaperBlur: nil, nameFor: nameFor,
                      chatColor: chatColor)
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, alignment: m.authorId == me ? .trailing : .leading)
            .contentShape(Rectangle())
            .contextMenu {
                Button { sendNow(item) } label: { Label("Send Now", systemImage: "paperplane") }
                Button { job = .reschedule(item) } label: { Label("Reschedule", systemImage: "calendar.badge.clock") }
                if !m.text.isEmpty {
                    Button {
                        UIPasteboard.general.string = m.text
                        ToastNotice.show("Message copied to clipboard")
                    } label: { Label("Copy", systemImage: "doc.on.doc") }
                }
                if item.authorId == me, ["text", "image", "video", "file"].contains(item.type) {
                    Button {
                        editing = item
                        text = m.text
                        fieldFocused = true
                    } label: { Label("Edit", systemImage: "pencil") }
                }
                Button(role: .destructive) { askDelete(item) } label: { Label("Delete", systemImage: "trash") }
                if store.waiting(cid).count > 1 {
                    Divider()
                    Button(role: .destructive) { askClearAll() } label: { Label("Clear All", systemImage: "trash") }
                }
            }
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 6) {
            if editing != nil {
                HStack {
                    Image(systemName: "pencil").foregroundStyle(Theme.defaultBubble(dark))
                    Text("Edit Message").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button { editing = nil; text = "" } label: {
                        Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel editing")
                }
                .padding(.horizontal, 14).frame(height: 40)
                .liquidGlass(Capsule())
            }
            // ⛔ THE CHAT'S COMPOSER, ON ITS OWN METRICS — owner 2026-11-28 "you are not using my
            // design". The real bar is a UIKit view tied to ThreadView's state (keyboard lift,
            // voice, stickers, mentions), too much to embed here safely, so this bar is drawn to
            // `ChatComposerView`'s numbers instead: 40pt glass "+" with his `ic_composer_plus`,
            // 8pt gaps, a glass pill of radius 20 with a 17pt field on 9 / 14 insets growing to six
            // lines, and the round send in the chat's own colour with the bold 17pt arrow (a tick
            // while editing). Send still opens the schedule picker (`sendTapped`).
            HStack(alignment: .bottom, spacing: Self.gap) {
                if editing == nil {
                    Menu {
                        Button { showPhotos = true } label: { Label("Photo or Video", systemImage: "photo") }
                        Button { showFiles = true } label: { Label("File", systemImage: "doc") }
                    } label: {
                        Image("ic_composer_plus").renderingMode(.template)
                            .resizable().scaledToFit()
                            .frame(width: 17, height: 17)
                            .foregroundStyle(.primary)
                            .frame(width: Self.button, height: Self.button)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("Attach")
                }
                TextField("Message", text: $text, axis: .vertical)
                    .font(.system(size: 17))
                    .lineLimit(1...6)
                    .focused($fieldFocused)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .frame(minHeight: Self.button)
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

    /// `ChatComposerView.M.button` and `.gap` (that enum is private to the UIKit file).
    private static let button: CGFloat = 40
    private static let gap: CGFloat = 8

    // MARK: Actions

    private func sendTapped() {
        if let item = editing {
            let words = text
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await store.edit(item, text: words)
                    editing = nil
                    text = ""
                } catch { ToastNotice.show(ScheduledMessages.message(for: error)) }
            }
            return
        }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        fieldFocused = false
        job = .text(words)
    }

    private func run(_ j: Job, at: Date?, whenOnline: Bool, silent: Bool) {
        // A media item takes the words in the field as its caption, the way a send does.
        let caption: String = { if case .text = j { return "" }; return text.trimmingCharacters(in: .whitespacesAndNewlines) }()
        let typed = text
        if case .reschedule = j {} else { text = "" }
        busy = true
        Task {
            defer { busy = false }
            do {
                switch j {
                case .text(let words):
                    try await store.scheduleText(cid: cid, text: words, at: at, whenOnline: whenOnline, silent: silent)
                case .reschedule(let item):
                    try await store.reschedule(item, at: at, whenOnline: whenOnline)
                case .photo(let data):
                    try await store.schedulePhoto(cid: cid, data: data, caption: caption, at: at, whenOnline: whenOnline, silent: silent)
                case .video(let url):
                    try await store.scheduleVideo(cid: cid, url: url, caption: caption, at: at, whenOnline: whenOnline, silent: silent)
                case .file(let data, let name):
                    try await store.scheduleFile(cid: cid, data: data, fileName: name, at: at, whenOnline: whenOnline, silent: silent)
                }
            } catch {
                if case .reschedule = j {} else if text.isEmpty { text = typed }   // the words come back
                ToastNotice.show(ScheduledMessages.message(for: error))
            }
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

    /// One photo or one video from the library (an album is not scheduled in v1).
    private func pickedLibrary(_ item: PhotosPickerItem) async {
        let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
        if isVideo {
            guard let movie = try? await item.loadTransferable(type: ScheduledMovie.self) else {
                ToastNotice.show("This video can't be sent."); return
            }
            job = .video(movie.url)
        } else {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                ToastNotice.show("This photo can't be sent."); return
            }
            job = .photo(data)
        }
    }
}

/// A picked video copied to a file of our own (the picker's copy goes away after the hand-off).
struct ScheduledMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("sched-\(UUID().uuidString).\(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return ScheduledMovie(url: dest)
        }
    }
}
