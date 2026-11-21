import SwiftUI
import PhotosUI
import UIKit

// ⛔ NEW PLAYLIST SHEET — owner 2026-11-21 (approved design PL1/PL2): two or more songs picked
// together open this sheet BEFORE anything is sent. A cover (the first song's own picture by
// default, or a photo from the library), a name (the album tag the songs share, else empty), and the
// songs in the order they will play: hold the handle to move one, the red minus to take one out.
// With one song left the button says "Send Song" and it goes out as an ordinary single song.
//
// One song alone never sees this sheet: a single pick is sent exactly as before.

/// The songs picked for a playlist, copied into a folder of our own the moment they are picked.
/// The picker's addresses are security-scoped and may be closed again by the time the sheet sends,
/// and holding the bytes in memory for as long as the sheet is open would mean ten songs held at once.
struct PlaylistDraft: Identifiable {
    struct Song: Identifiable {
        let id = UUID()
        /// Our copy, inside its own numbered folder, under the name it was picked with (two picked
        /// files can share a name).
        let file: URL
        let title: String
        let artist: String?
        let duration: Double
        /// The song's own picture, small, for its row.
        let thumb: UIImage?
        /// The song's own picture as a playlist cover can carry it (600px JPEG). nil = none.
        let coverJPEG: Data?

        var subtitle: String {
            let who = artist ?? "Unknown artist"
            return duration > 0 ? "\(who) · \(MusicFiles.clock(duration))" : who
        }
    }

    let id = UUID()
    let folder: URL
    let songs: [Song]
    /// The album tag every song shares, else empty.
    let suggestedName: String

    /// The cover's longest side, in pixels. Bigger than a document tile (300px) because the
    /// playlist square and the open sheet draw it larger; still a small sealed file.
    static let coverPixels: CGFloat = 600
    /// The longest name the sheet takes.
    static let nameLimit = 60

    /// Copies the picked songs in, reads their tags, and returns the draft. nil when fewer than two
    /// songs could be taken (the folder is removed then); `refused` counts the ones over the size cap.
    static func prepare(_ urls: [URL]) async -> (draft: PlaylistDraft?, refused: Int) {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("playlist-pick-\(UUID().uuidString)", isDirectory: true)
        var songs: [Song] = []
        var metas: [MusicMeta] = []
        var refused = 0
        for (i, url) in urls.enumerated() {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > Limits.fileUploadBytes { refused += 1; continue }
            let dir = folder.appendingPathComponent("\(i)", isDirectory: true)
            let dest = dir.appendingPathComponent(url.lastPathComponent)
            guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { continue }
            if (try? fm.copyItem(at: url, to: dest)) == nil {
                // Some providers refuse a copy but hand over the bytes; the old send read them this way.
                guard let data = try? Data(contentsOf: url), (try? data.write(to: dest)) != nil else { continue }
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
                              title: meta.title ?? (base.isEmpty ? url.lastPathComponent : base),
                              artist: meta.artist, duration: meta.duration,
                              thumb: thumb, coverJPEG: cover))
        }
        guard songs.count >= 2 else {
            try? fm.removeItem(at: folder)
            return (nil, refused)
        }
        let name = String((MusicFiles.sharedAlbum(metas) ?? "").prefix(nameLimit))
        return (PlaylistDraft(folder: folder, songs: songs, suggestedName: name), refused)
    }
}

struct PlaylistComposeSheet: View {
    /// What Send hands back: the song files in the chosen order, the typed name (may be empty, the
    /// bubble then says "Playlist") and the cover as a JPEG (nil = no cover).
    struct Choice {
        let songs: [URL]
        let name: String
        let cover: Data?
    }

    static let nameLimit = PlaylistDraft.nameLimit

    @State private var songs: [PlaylistDraft.Song]
    @State private var name: String
    /// A photo picked from the library. While nil the cover is the first song's own picture.
    @State private var customCover: Data?
    @State private var customCoverImage: UIImage?
    /// The first song's own picture, decoded once per change of first song (not on every render).
    @State private var defaultCoverImage: UIImage?
    @State private var pickerOpen = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var loadingCover = false
    @FocusState private var nameFocused: Bool
    @Environment(\.dismiss) private var dismiss
    let onSend: (Choice) -> Void

    init(draft: PlaylistDraft, onSend: @escaping (Choice) -> Void) {
        _songs = State(initialValue: draft.songs)
        _name = State(initialValue: draft.suggestedName)
        _defaultCoverImage = State(initialValue: draft.songs.first?.coverJPEG.flatMap { UIImage(data: $0) })
        self.onSend = onSend
    }

    private var shownCover: UIImage? { customCoverImage ?? defaultCoverImage }

    private var countLine: String {
        "\(songs.count) \(songs.count == 1 ? "SONG" : "SONGS") · HOLD TO REORDER"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                List {
                    Section {
                        ForEach(songs) { song in
                            PlaylistSongRow(song: song, fallback: shownCover)
                                .deleteDisabled(songs.count <= 1)
                        }
                        .onMove { from, to in songs.move(fromOffsets: from, toOffset: to) }
                        .onDelete { at in songs.remove(atOffsets: at) }
                    } header: {
                        Text(countLine)
                            .textCase(nil)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                // The red minus and the reorder handle on every row, as the design draws them.
                .environment(\.editMode, .constant(.active))
            }
            .background(Color(.systemGroupedBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .navigationTitle("New Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CloseXToolbarItem { dismiss() } }
            .photosPicker(isPresented: $pickerOpen, selection: $pickedItem, matching: .images)
            .onChange(of: pickedItem) { _, item in
                guard let item else { return }
                pickedItem = nil
                loadCover(item)
            }
            .onChange(of: songs.first?.id) { _, _ in
                defaultCoverImage = songs.first?.coverJPEG.flatMap { UIImage(data: $0) }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Cover and name

    private var header: some View {
        VStack(spacing: 12) {
            Button {
                nameFocused = false
                pickerOpen = true
            } label: {
                coverTile
            }
            .buttonStyle(.plain)
            .disabled(loadingCover)
            .accessibilityLabel(shownCover == nil ? "Add Cover" : "Change Cover")

            TextField("Playlist name", text: $name)
                .font(.system(size: 18, weight: .semibold))
                .focused($nameFocused)
                .submitLabel(.done)
                .onSubmit { nameFocused = false }
                .textInputAutocapitalization(.words)
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(Color(.tertiarySystemFill),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: 320)
                .onChange(of: name) { _, v in
                    if v.count > Self.nameLimit { name = String(v.prefix(Self.nameLimit)) }
                }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private var coverTile: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        if let img = shownCover {
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: 150, height: 150)
                .clipShape(shape)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .padding(8)
                }
                .overlay { if loadingCover { ProgressView().tint(.white) } }
                .contentShape(shape)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "photo")
                    .font(.system(size: 30, weight: .regular))
                Text("Add Cover")
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .frame(width: 150, height: 150)
            .background(Color(.tertiarySystemFill), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.3),
                                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
            .overlay { if loadingCover { ProgressView() } }
            .contentShape(shape)
        }
    }

    /// The picked photo, shrunk to the cover's size as a JPEG (which also drops the camera's
    /// metadata: `downscaledJPEG` rebuilds the picture from its pixels).
    private func loadCover(_ item: PhotosPickerItem) {
        loadingCover = true
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            var jpeg: Data?
            if let data, UIImage(data: data) != nil {
                let j = ChatService.downscaledJPEG(data, maxDimension: PlaylistDraft.coverPixels, quality: 0.8)
                jpeg = j.isEmpty ? nil : j
            }
            let picked = jpeg
            await MainActor.run {
                loadingCover = false
                if let picked, let img = UIImage(data: picked) {
                    customCover = picked
                    customCoverImage = img
                }
            }
        }
    }

    // MARK: - Send

    private var footer: some View {
        VStack(spacing: 10) {
            if shownCover != nil, songs.count >= 2, songs.contains(where: { $0.thumb == nil }) {
                Text("Songs with no picture of their own show the playlist cover.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button(action: send) {
                Text(songs.count >= 2 ? "Send Playlist" : "Send Song")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color.onFariinAction)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Color.fariinAction, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(loadingCover || songs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(Color(.systemGroupedBackground))
    }

    private func send() {
        guard !songs.isEmpty else { return }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        onSend(Choice(songs: songs.map(\.file),
                      name: String(typed.prefix(Self.nameLimit)),
                      cover: customCover ?? songs.first?.coverJPEG))
        dismiss()
    }
}

/// One song in the sheet: its round picture (else the playlist cover, else a note), the title, and
/// "artist · length".
private struct PlaylistSongRow: View {
    let song: PlaylistDraft.Song
    let fallback: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            art
                .frame(width: 42, height: 42)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.system(size: 16))
                    .lineLimit(1)
                Text(song.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var art: some View {
        if let img = song.thumb ?? fallback {
            Image(uiImage: img).resizable().scaledToFill()
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.tertiarySystemFill))
        }
    }
}
