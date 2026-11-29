import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// ⛔ THE SONG SEND SHEET — owner 2026-11-21 (approved designs W3, W4, W5). Any song in a file pick
// opens this sheet BEFORE anything is sent; the other files in the same pick go out at once and
// never come here (ThreadView.handlePickedFile).
//
//   • The small sheet (W3): only as tall as its content, over the chat. The cover square (the
//     first song's own picture, a chosen photo, or a music note, never a blank box), the name
//     ("Playlist" or the typed name for two songs or more, the song's title for one), a line under
//     it, a caption field, and Edit (glass) + Send side by side. Send sends exactly as a pick used
//     to: one song is a song message, two or more one playlist message. Swiping it down sends
//     nothing.
//   • Edit (W4): a large sheet. Cover (Choose Photo, Take Photo, Remove), the name and the caption
//     in one rounded box, the songs: hold and drag to move one, swipe left to take one out, tap one
//     to rename its title and artist, Add Songs for more. ✕ throws the edits away; Done brings
//     them back to the small sheet (W5).

/// What the sheet hands a single song's send: its caption, the title and artist typed for it (nil =
/// its own tags), and the cover to carry as its preview picture (nil = none).
struct SongSendExtras {
    var caption: String
    var title: String?
    var artist: String?
    var cover: Data?
}

/// The picked songs, copied into a folder of our own the moment they are picked. The picker's
/// addresses are security-scoped and may be closed again by the time the sheet sends, and holding
/// the bytes in memory for as long as the sheet is open would mean every song held at once.
struct PlaylistDraft: Identifiable {
    struct Song: Identifiable {
        let id = UUID()
        /// Our copy, inside its own folder, under the name it was picked with (two picked files can
        /// share a name).
        let file: URL
        /// The song's own title (its tags, else the file name) and artist.
        let tagTitle: String
        let tagArtist: String?
        let duration: Double
        /// The song's own picture, small, for its row.
        let thumb: UIImage?
        /// The song's own picture as a cover can carry it (600px JPEG). nil = none.
        let coverJPEG: Data?
        /// What was typed in Edit, as typed (may be empty while the field is being cleared).
        var title: String? = nil
        var artist: String? = nil

        var displayTitle: String {
            let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? tagTitle : t
        }
        var displayArtist: String? {
            let a = (artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return a.isEmpty ? tagArtist : a
        }
        /// The renamed title and artist to send: nil when nothing different from the song's own was typed.
        var sentTitle: String? {
            let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (t.isEmpty || t == tagTitle) ? nil : String(t.prefix(PlaylistDraft.songFieldLimit))
        }
        var sentArtist: String? {
            let a = (artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (a.isEmpty || a == tagArtist) ? nil : String(a.prefix(PlaylistDraft.songFieldLimit))
        }
        var subtitle: String {
            let who = displayArtist ?? "Unknown artist"
            return duration > 0 ? "\(who) · \(MusicFiles.clock(duration))" : who
        }
    }

    let id = UUID()
    let folder: URL
    let songs: [Song]
    /// The album tag every song shares, else empty.
    let suggestedName: String

    /// The cover's longest side, in pixels. Bigger than a document tile (300px) because the
    /// playlist square and the edit sheet draw it larger; still a small sealed file.
    static let coverPixels: CGFloat = 600
    /// The longest playlist name the sheet takes.
    static let nameLimit = 60
    /// The longest renamed title or artist.
    static let songFieldLimit = 100

    /// Copies the picked songs in, reads their tags, and returns the draft. nil when no song could be
    /// taken (the folder is removed then); `refused` counts the ones over the size cap.
    static func prepare(_ urls: [URL]) async -> (draft: PlaylistDraft?, refused: Int) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("playlist-pick-\(UUID().uuidString)", isDirectory: true)
        let (songs, metas, refused) = await copySongs(urls, into: folder)
        guard !songs.isEmpty else {
            try? FileManager.default.removeItem(at: folder)
            return (nil, refused)
        }
        let name = songs.count >= 2 ? String((MusicFiles.sharedAlbum(metas) ?? "").prefix(nameLimit)) : ""
        return (PlaylistDraft(folder: folder, songs: songs, suggestedName: name), refused)
    }

    /// Copies songs into `folder`, each in a folder of its own, and reads their tags. Used by the
    /// first pick and by Edit's Add Songs. Runs off the main thread (a nonisolated async function).
    static func copySongs(_ urls: [URL], into folder: URL) async -> (songs: [Song], metas: [MusicMeta], refused: Int) {
        let fm = FileManager.default
        var songs: [Song] = []
        var metas: [MusicMeta] = []
        var refused = 0
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > Limits.fileUploadBytes { refused += 1; continue }
            let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let dest = dir.appendingPathComponent(url.lastPathComponent)
            guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { continue }
            if (try? fm.copyItem(at: url, to: dest)) == nil {
                // Some providers refuse a copy but hand over the bytes; the old send read them this way.
                guard let data = try? Data(contentsOf: url), (try? data.write(to: dest)) != nil else {
                    try? fm.removeItem(at: dir)
                    continue
                }
            }
            if let size = (try? fm.attributesOfItem(atPath: dest.path))?[.size] as? Int,
               size > Limits.fileUploadBytes {
                refused += 1
                try? fm.removeItem(at: dir)
                continue
            }
            let meta = await MusicFiles.readMeta(dest)
            metas.append(meta)
            var thumb: UIImage?
            var cover: Data?
            if let art = meta.artwork, let img = UIImage(data: art) {
                thumb = img.preparingThumbnail(of: CGSize(width: 132, height: 132))
                let jpeg = ChatService.downscaledJPEG(art, maxDimension: coverPixels, quality: 0.8)
                cover = jpeg.isEmpty ? nil : jpeg
            }
            let base = (url.lastPathComponent as NSString).deletingPathExtension
            songs.append(Song(file: dest,
                              tagTitle: meta.title ?? (base.isEmpty ? url.lastPathComponent : base),
                              tagArtist: meta.artist, duration: meta.duration,
                              thumb: thumb, coverJPEG: cover))
        }
        return (songs, metas, refused)
    }

    /// A photo shrunk to the cover's size as a JPEG, which also drops the camera's metadata
    /// (`downscaledJPEG` rebuilds the picture from its pixels). nil = not a picture.
    static func coverJPEG(from data: Data) -> Data? {
        guard UIImage(data: data) != nil else { return nil }
        let j = ChatService.downscaledJPEG(data, maxDimension: coverPixels, quality: 0.8)
        return j.isEmpty ? nil : j
    }
}

/// The cover the sheet will send.
enum SongSheetCover: Equatable {
    /// The first song's own picture (none when it has none).
    case own
    /// A photo chosen or taken in Edit, already a cover-sized JPEG.
    case picked(Data)
    /// Removed in Edit.
    case none

    func jpeg(_ songs: [PlaylistDraft.Song]) -> Data? {
        switch self {
        case .own: return songs.first?.coverJPEG
        case .picked(let d): return d
        case .none: return nil
        }
    }
}

// MARK: - The small sheet (W3 / W5)

struct PlaylistComposeSheet: View {
    /// What Send hands back: the songs in the chosen order with what was typed for each, the
    /// playlist's name ("" for one song, or when none was typed), the caption, and the cover JPEG.
    struct Choice {
        struct Song {
            let file: URL
            let title: String?
            let artist: String?
            /// The song's own picture, for a song that ends up going out alone.
            let ownCover: Data?
        }
        let songs: [Song]
        let name: String
        let caption: String
        let cover: Data?
    }

    let folder: URL
    @State private var songs: [PlaylistDraft.Song]
    @State private var name: String
    @State private var caption = ""
    @State private var cover: SongSheetCover = .own
    @State private var coverImage: UIImage?
    @State private var editing = false
    @State private var height: CGFloat = 280
    @Environment(\.dismiss) private var dismiss
    let onSend: (Choice) -> Void

    init(draft: PlaylistDraft, onSend: @escaping (Choice) -> Void) {
        folder = draft.folder
        _songs = State(initialValue: draft.songs)
        _name = State(initialValue: draft.suggestedName)
        _coverImage = State(initialValue: draft.songs.first?.coverJPEG.flatMap { UIImage(data: $0) })
        self.onSend = onSend
    }

    private var isPlaylist: Bool { songs.count >= 2 }

    private var shownName: String {
        if isPlaylist {
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? "Playlist" : n
        }
        return songs.first?.displayTitle ?? "Song"
    }

    private var subtitle: String {
        if isPlaylist {
            return "\(songs.count) songs · " + songs.map(\.displayTitle).joined(separator: ", ")
        }
        return songs.first?.displayArtist ?? "Unknown artist"
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                SongCoverSquare(image: coverImage, side: 64, radius: 14, glyph: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(shownName)
                        .font(.system(size: 18, weight: .bold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            TextField("Add a caption…", text: $caption, axis: .vertical)
                .font(.system(size: 16))
                .lineLimit(1...5)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 46)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 23, style: .continuous))
                .onChange(of: caption) { _, v in
                    if v.count > Limits.captionMaxChars { caption = String(v.prefix(Limits.captionMaxChars)) }
                }

            HStack(spacing: 10) {
                Button { editing = true } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .liquidGlass(Capsule(), interactive: true)

                Button(action: send) {
                    Text("Send")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Color.onFariinAction)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.fariinAction, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 26)   // under the grabber
        .padding(.bottom, 12)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if abs(h - height) > 0.5 { height = h }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $editing) {
            PlaylistEditSheet(folder: folder, songs: songs, name: name, caption: caption, cover: cover) { r in
                songs = r.songs
                name = r.name
                caption = r.caption
                cover = r.cover
                refreshCover()
            }
        }
    }

    private func refreshCover() {
        coverImage = cover.jpeg(songs).flatMap { UIImage(data: $0) }
    }

    private func send() {
        guard !songs.isEmpty else { return }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        onSend(Choice(songs: songs.map { Choice.Song(file: $0.file, title: $0.sentTitle,
                                                       artist: $0.sentArtist, ownCover: $0.coverJPEG) },
                      name: isPlaylist ? String(typed.prefix(PlaylistDraft.nameLimit)) : "",
                      caption: String(words.prefix(Limits.captionMaxChars)),
                      cover: cover.jpeg(songs)))
        dismiss()
    }
}

/// The cover square: the picture, else a music note on a faint fill (never a blank box).
private struct SongCoverSquare: View {
    let image: UIImage?
    let side: CGFloat
    let radius: CGFloat
    let glyph: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: glyph, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.1))
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}

// MARK: - Edit (W4)

struct PlaylistEditSheet: View {
    struct Edits {
        let songs: [PlaylistDraft.Song]
        let name: String
        let caption: String
        let cover: SongSheetCover
    }

    let folder: URL
    @State private var songs: [PlaylistDraft.Song]
    @State private var name: String
    @State private var caption: String
    @State private var cover: SongSheetCover
    @State private var coverImage: UIImage?
    @State private var photoPickerOpen = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var cameraOpen = false
    @State private var loadingCover = false
    @State private var addingSongs = false
    @State private var importing = false
    @State private var addNote: String?
    @State private var renameId: UUID?
    @State private var renameTitle = ""
    @State private var renameArtist = ""
    @State private var renameOpen = false
    /// How far the keys reach up over the bottom of the list, in the list's points (0 = no keys).
    /// The list draws under the keys (it ignores the keyboard safe area) and gets a clear row this
    /// tall at its end instead, so every row can be scrolled up above the keys. Measured by hand
    /// because the system's own keyboard inset did not reach this sheet's list on device.
    @State private var keyboardRoom: CGFloat = 0
    /// The room row's height: the measured keys, or a keyboard's height while a field or the
    /// rename alert has the keys up and the probe has not answered.
    private var typingRoom: CGFloat {
        let typing = focus != nil || renameOpen
        return typing ? max(keyboardRoom, 360) : keyboardRoom
    }
    /// The name or caption field being typed in.
    @FocusState private var focus: Field?
    private enum Field: Hashable { case name, caption }
    /// Scroll target for the name row.
    private static let nameRow = "playlist-name-row"
    @Environment(\.dismiss) private var dismiss
    let onDone: (Edits) -> Void

    init(folder: URL, songs: [PlaylistDraft.Song], name: String, caption: String, cover: SongSheetCover,
         onDone: @escaping (Edits) -> Void) {
        self.folder = folder
        _songs = State(initialValue: songs)
        _name = State(initialValue: name)
        _caption = State(initialValue: caption)
        _cover = State(initialValue: cover)
        _coverImage = State(initialValue: cover.jpeg(songs).flatMap { UIImage(data: $0) })
        self.onDone = onDone
    }

    private var isPlaylist: Bool { songs.count >= 2 }

    /// Two songs or more: the playlist's name. One: that song's title (the same title its row shows).
    private var nameField: Binding<String> {
        Binding(
            get: {
                if isPlaylist { return name }
                guard let first = songs.first else { return "" }
                return first.title ?? first.tagTitle
            },
            set: { v in
                if isPlaylist {
                    name = String(v.prefix(PlaylistDraft.nameLimit))
                } else if !songs.isEmpty {
                    songs[0].title = String(v.prefix(PlaylistDraft.songFieldLimit))
                }
            })
    }

    var body: some View {
        NavigationStack {
          ScrollViewReader { proxy in
            List {
                Section {
                    coverMenu
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                Section {
                    TextField(isPlaylist ? "Playlist name" : "Song title", text: nameField)
                        .font(.system(size: 17, weight: .semibold))
                        .textInputAutocapitalization(.words)
                        .submitLabel(.next)
                        .focused($focus, equals: .name)
                        .id(Self.nameRow)
                    TextField("Add a caption…", text: $caption, axis: .vertical)
                        .font(.system(size: 15))
                        .lineLimit(1...5)
                        .focused($focus, equals: .caption)
                        .onChange(of: caption) { _, v in
                            if v.count > Limits.captionMaxChars { caption = String(v.prefix(Limits.captionMaxChars)) }
                        }
                }

                Section {
                    ForEach(songs) { song in
                        SongEditRow(song: song, fallback: coverImage)
                            .contentShape(Rectangle())
                            .onTapGesture { startRename(song) }
                            .deleteDisabled(songs.count <= 1)
                            // The song being renamed is lit lightly while its alert is open.
                            .listRowBackground(renameId == song.id ? renameHighlight : nil)
                    }
                    .onMove { from, to in
                        songs.move(fromOffsets: from, toOffset: to)
                        if cover == .own { refreshCover() }
                    }
                    .onDelete { at in
                        songs.remove(atOffsets: at)
                        if cover == .own { refreshCover() }
                    }
                    Button { addingSongs = true } label: {
                        HStack(spacing: 8) {
                            Text("Add Songs")
                            if importing { ProgressView().controlSize(.small) }
                        }
                        .font(.system(size: 16))
                        .foregroundStyle(.tint)
                    }
                    .disabled(importing)
                } header: {
                    Text("\(songs.count) \(songs.count == 1 ? "SONG" : "SONGS")")
                        .textCase(nil)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                } footer: {
                    if let addNote { Text(addNote) }
                }

                // Room under the last row as tall as the keys. A real row, not contentMargins: with
                // contentMargins the page did not scroll on device (build 1255).
                // ⛔ THE ROOM NEVER DEPENDS ON THE PROBE ALONE (owner 2026-11-22, build 1258: "when
                // keyboard open I can't scroll up to see songs"). The probe read 0 in this sheet on his
                // phone, so no room row came and the short page could not scroll. While a field is
                // being typed in, the room is at least a keyboard's height whatever the probe says.
                if typingRoom > 0 {
                    Section {
                        Color.clear
                            .frame(height: typingRoom)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                            .accessibilityHidden(true)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .background { KeyboardOverlapProbe(overlap: $keyboardRoom) }
            // Name or caption: move the name row to the top so the field and the songs under it
            // sit above the keys. Once now (the keys may already be up), again when they land.
            .onChange(of: focus) { _, f in
                guard f != nil else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showFocused(proxy) }
            }
            // Rename: bring that song into view once the alert's keys are up. Once now (the keys
            // may already be up from the caption, so no frame change comes), again when they move.
            .onChange(of: renameId) { _, id in
                guard id != nil else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showRenamed(proxy) }
            }
            .onChange(of: typingRoom) { _, _ in
                // After the room row is laid out, so the scroll can reach it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if renameId != nil { showRenamed(proxy) } else { showFocused(proxy) }
                }
            }
            .navigationTitle(isPlaylist ? "Edit Playlist" : "Edit Song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CloseXToolbarItem { dismiss() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: done) {
                        // One line always: the bar proposed a narrow width and it broke as "Don" / "e".
                        Text("Done")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Color.onFariinAction)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 16)
                            .frame(height: 38)
                            .background(Color.fariinAction, in: Capsule())
                            .contentShape(Capsule())
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingCover || importing || songs.isEmpty)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .photosPicker(isPresented: $photoPickerOpen, selection: $pickedItem, matching: .images)
            .onChange(of: pickedItem) { _, item in
                guard let item else { return }
                pickedItem = nil
                loadPhoto(item)
            }
            .fullScreenCover(isPresented: $cameraOpen) {
                CameraPicker { data in useCover(data) }
                    .ignoresSafeArea()
            }
            .fileImporter(isPresented: $addingSongs, allowedContentTypes: [.audio],
                          allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty else { return }
                addSongs(urls)
            }
            .alert("Rename Song", isPresented: $renameOpen) {
                TextField("Title", text: $renameTitle)
                TextField("Artist", text: $renameArtist)
                Button("Cancel", role: .cancel) { renameId = nil }
                Button("Save") { applyRename() }
            }
          }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: Cover

    private var coverMenu: some View {
        Menu {
            Button { photoPickerOpen = true } label: { Label("Choose Photo", systemImage: "photo.on.rectangle") }
            Button { cameraOpen = true } label: { Label("Take Photo", systemImage: "camera") }
            if coverImage != nil {
                Button(role: .destructive) {
                    cover = .none
                    refreshCover()
                } label: { Label("Remove", systemImage: "trash") }
            }
        } label: {
            VStack(spacing: 10) {
                SongCoverSquare(image: coverImage, side: 130, radius: 24, glyph: 40)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "pencil")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.black.opacity(0.55), in: Circle())
                            .padding(8)
                    }
                    .overlay { if loadingCover { ProgressView() } }
                Text(coverImage == nil ? "Add Cover" : "Change Cover")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tint)
            }
            .contentShape(Rectangle())
        }
        .disabled(loadingCover)
        .accessibilityLabel(coverImage == nil ? "Add Cover" : "Change Cover")
    }

    private func refreshCover() {
        coverImage = cover.jpeg(songs).flatMap { UIImage(data: $0) }
    }

    private func loadPhoto(_ item: PhotosPickerItem) {
        loadingCover = true
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            await MainActor.run {
                loadingCover = false
                if let data { useCover(data) }
            }
        }
    }

    private func useCover(_ data: Data) {
        guard let jpeg = PlaylistDraft.coverJPEG(from: data) else { return }
        cover = .picked(jpeg)
        refreshCover()
    }

    // MARK: Keyboard

    /// The song being renamed, moved to just under the bar: the alert sits in the middle of the
    /// room above the keys, so the top of that room is where the row stays in sight.
    private func showRenamed(_ proxy: ScrollViewProxy) {
        guard let id = renameId else { return }
        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .top) }
    }

    /// The name row moved to just under the bar: the caption and the songs follow it, above the keys.
    private func showFocused(_ proxy: ScrollViewProxy) {
        guard focus != nil else { return }
        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(Self.nameRow, anchor: .top) }
    }

    private var renameHighlight: some View {
        Color(uiColor: .secondarySystemGroupedBackground)
            .overlay(Color.fariinAction.opacity(0.14))
    }

    // MARK: Songs

    private func startRename(_ song: PlaylistDraft.Song) {
        renameId = song.id
        renameTitle = song.displayTitle
        renameArtist = song.displayArtist ?? ""
        renameOpen = true
    }

    private func applyRename() {
        guard let id = renameId, let i = songs.firstIndex(where: { $0.id == id }) else { return }
        renameId = nil
        let t = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = renameArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        // Cleared or unchanged = the song's own again.
        songs[i].title = (t.isEmpty || t == songs[i].tagTitle) ? nil : String(t.prefix(PlaylistDraft.songFieldLimit))
        songs[i].artist = (a.isEmpty || a == songs[i].tagArtist) ? nil : String(a.prefix(PlaylistDraft.songFieldLimit))
    }

    private func addSongs(_ urls: [URL]) {
        importing = true
        addNote = nil
        let into = folder
        Task {
            let (added, _, refused) = await PlaylistDraft.copySongs(urls, into: into)
            await MainActor.run {
                importing = false
                let hadFirst = songs.first?.id
                songs.append(contentsOf: added)
                if cover == .own, songs.first?.id != hadFirst { refreshCover() }
                if refused > 0 {
                    addNote = refused == 1
                        ? "A song is too large to send (max \(Limits.fileUploadBytes / (1024*1024)) MB)."
                        : "\(refused) songs are too large to send (max \(Limits.fileUploadBytes / (1024*1024)) MB)."
                }
            }
        }
    }

    private func done() {
        onDone(Edits(songs: songs, name: name, caption: caption, cover: cover))
        dismiss()
    }
}

/// One song in Edit: its round picture (else the cover, else a note), its title over "artist ·
/// length", and the handle that says it can be moved.
private struct SongEditRow: View {
    let song: PlaylistDraft.Song
    let fallback: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            art
                .frame(width: 40, height: 40)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(song.displayTitle)
                    .font(.system(size: 16))
                    .lineLimit(1)
                Text(song.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Double-tap to rename. Swipe left to remove.")
    }

    @ViewBuilder
    private var art: some View {
        if let img = song.thumb ?? fallback {
            Image(uiImage: img).resizable().scaledToFill()
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.primary.opacity(0.1))
        }
    }
}

/// Sits behind a view and reports how far the keys reach up over that view's bottom edge, in the
/// view's own points (0 = no keys, or keys that end above it). The keyboard's frame comes in
/// screen points and is converted here, so it holds in a sheet and in any window size. If the
/// system has already lifted the view above the keys, its bottom is the keys' top and this is 0,
/// so the room is never counted twice.
struct KeyboardOverlapProbe: UIViewRepresentable {
    @Binding var overlap: CGFloat
    /// true: a change that comes with the keys moving is written inside an animation on the keys'
    /// own duration and curve, so whatever is laid out from `overlap` moves with the keys from
    /// their first frame. The caller must not add its own `.animation(value: overlap)`, which would
    /// replace it. false (the playlist sheet): written plainly, as before.
    var ridesKeys = false

    func makeUIView(context: Context) -> OverlapProbeView {
        let v = OverlapProbeView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ v: OverlapProbeView, context: Context) {
        let binding = $overlap
        v.ridesKeys = ridesKeys
        v.onChange = { h, keys in
            guard abs(binding.wrappedValue - h) > 0.5 else { return }
            if let keys {
                withAnimation(keys) { binding.wrappedValue = h }
            } else {
                binding.wrappedValue = h
            }
        }
    }
}

final class OverlapProbeView: UIView {
    /// The new overlap, and the keys' own animation when the change comes with them (nil otherwise).
    var onChange: ((CGFloat, Animation?) -> Void)?
    /// See `KeyboardOverlapProbe.ridesKeys`.
    var ridesKeys = false
    /// The keys' last end frame, in screen points. nil = hidden.
    private var keys: CGRect?
    private var reported: CGFloat = -1

    override init(frame: CGRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(keysMoved(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keysHidden(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func keysMoved(_ n: Notification) {
        keys = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        report(Self.keysAnimation(n))
    }

    @objc private func keysHidden(_ n: Notification) {
        keys = nil
        report(Self.keysAnimation(n))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        report(nil)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        report(nil)
    }

    /// The keys' move as a SwiftUI animation: their duration, on the system keyboard's curve
    /// (UIKit's private curve 7, which this timing curve follows closely). nil for no move at all.
    private static func keysAnimation(_ n: Notification) -> Animation? {
        let d = (n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        guard d > 0 else { return nil }
        return .timingCurve(0.38, 0.7, 0.125, 1.0, duration: d)
    }

    private func report(_ move: Animation?) {
        var h: CGFloat = 0
        if let keys, keys.height > 1, let window {
            let local = convert(keys, from: window.screen.coordinateSpace)
            h = max(0, bounds.maxY - local.minY)
        }
        guard abs(h - reported) > 0.5 else { return }
        reported = h
        let anim = ridesKeys ? move : nil
        // Never inside SwiftUI's own update or layout pass (a focus change can bring the keys up
        // from inside one). One turn of the main queue later is the same frame the keys start in.
        DispatchQueue.main.async { [weak self] in self?.onChange?(h, anim) }
    }
}
