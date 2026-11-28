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
                    circle(silent ? "bell.slash" : "bell", label: silent ? "Send without sound" : "Send with sound") {
                        silent.toggle()
                        Haptics.impact(.light)
                        ToastNotice.show(silent ? "The message will be sent without sound."
                                                : "The message will be sent with sound.")
                    }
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

            if whenOnlineOffered {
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

// MARK: - Scheduled Messages screen (owner 2026-11-28, the reference app's screen in our glass)
//
// Full screen over the chat: round glass X, glass title pill, the chat's photo on the right (opens
// its info). Our real bubbles, grouped under "Scheduled for today" / "Scheduled for November 30" /
// "Scheduled until online", each showing the time it goes. Long press: Send Now, Reschedule, Copy,
// Edit, Delete, Clear All. The composer at the bottom always opens the picker first.
struct ScheduledMessagesView: View {
    let cid: String
    let me: String
    let title: String
    let avatarUrl: String?
    var whenOnlineOffered: Bool
    var nameFor: (String) -> String = { _ in "" }
    var onOpenInfo: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var store: ScheduledMessages { ScheduledMessages.shared }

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
        ZStack {
            Theme.bg(dark).ignoresSafeArea()
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(sections) { s in
                        Text(s.title)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .liquidGlass(Capsule())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        ForEach(s.items) { item in row(item) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            if store.waiting(cid).isEmpty {
                Text("No scheduled messages here yet...")
                    .font(.system(size: 15, weight: .medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .liquidGlass(Capsule())
            }
        }
        .safeAreaInset(edge: .top) { header }
        .safeAreaInset(edge: .bottom) { composer }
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

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(Circle(), interactive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Spacer()
            Text("Scheduled Messages")
                .font(.system(size: 17, weight: .semibold))
                .padding(.horizontal, 18).frame(height: 44)
                .liquidGlass(Capsule())
            Spacer()
            Button {
                dismiss()
                onOpenInfo()
            } label: {
                AvatarView(name: title, photoUrl: avatarUrl, size: 44)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ item: ScheduledItem) -> some View {
        let m = item.message()
        MessageBubble(message: m, isMe: m.authorId == me, dark: dark, cid: cid, nameFor: nameFor)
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
            HStack(alignment: .bottom, spacing: 8) {
                if editing == nil {
                    Menu {
                        Button { showPhotos = true } label: { Label("Photo or Video", systemImage: "photo") }
                        Button { showFiles = true } label: { Label("File", systemImage: "doc") }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 20, weight: .medium)).foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("Attach")
                }
                TextField("Message", text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($fieldFocused)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .frame(minHeight: 44)
                    .liquidGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
                let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button { sendTapped() } label: {
                    // Inside this screen the send glyph is a clock: every send is a schedule.
                    Image(systemName: editing != nil ? "checkmark" : "clock")
                        .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Theme.defaultBubble(dark)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled((empty && editing?.type == "text") || (empty && editing == nil) || busy)
                .opacity(((empty && editing == nil) || busy) ? 0.5 : 1)
                .accessibilityLabel(editing != nil ? "Save" : "Schedule Message")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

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
