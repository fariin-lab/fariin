import UIKit
import AVFoundation
import UniformTypeIdentifiers

// ⛔ MUSIC FILES PLAY IN THE CHAT — owner 2026-11-21: "music/audio files play inside the chat, like
// big messengers", and a pick of several songs goes out as ONE playlist message.
//
// Nothing here plays anything. Playback is `VoiceNotePlayer`'s, the one audio engine in the app, so a
// song and a voice note can never sound at the same time, the lock screen and the floating bar
// work for songs too, and a call still owns the session over both. This file only knows what a song
// is, where its bytes live on the phone, and what its tags say.
//
// THE BYTES COME THROUGH THE DOCUMENT PATH. A song is a file message, downloaded and decrypted by the
// same shared downloader a document uses (`MediaDownloads`) into the same place a document is opened
// from (`DocumentPrefetch`), so a song the auto-download already fetched plays at once, a song that
// was opened as a file is not fetched again, and nothing new is asked of the server: no transcoding,
// no second copy, no extra upload.

/// One song a music row can play.
struct MusicTrackRef: Equatable {
    /// The player's and the cache's key. A single song and a playlist's FIRST track use the message
    /// id, which is the key the document path already uses for the message's own file; the other
    /// tracks are "<messageId>-t<index>".
    var id: String
    /// The sealed file's address. Empty while it is still uploading.
    var url: String
    var enc: EncMeta?
    var fileName: String
    var fileSize: Int
    /// The sender's own copy in the temporary folder ("sent-file-…"), so my own song plays without
    /// downloading and decrypting my own upload. nil on the receiving side.
    var ownCopy: String? = nil
    /// The title and artist the sender typed (owner 2026-11-21, the send sheet's Edit). They win over
    /// the song's own tags wherever the song is named. nil = not renamed.
    var title: String? = nil
    var artist: String? = nil

    /// The name to show before the tags are known: the file name without its extension.
    var plainTitle: String {
        let base = (fileName as NSString).deletingPathExtension
        return base.isEmpty ? fileName : base
    }
}

/// What a song's own tags say (ID3, iTunes atoms), read once the file is on the phone.
struct MusicMeta: Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var artwork: Data?
    var duration: Double = 0
}

enum MusicFiles {
    /// Played in the chat. By extension first, because a received file has nothing else; the system's
    /// own type table catches the rest (".alac", ".m4b" and friends).
    static let extensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac",
                                          "aif", "aiff", "caf", "m4b"]
    /// L-44: Ogg and Opus files the iPhone player cannot open: drawn and sent as documents, not
    /// as songs whose play button does nothing.
    static let unplayable: Set<String> = ["ogg", "oga", "opus"]

    static func isAudio(fileName: String?) -> Bool {
        guard let n = fileName, !n.isEmpty else { return false }
        let ext = (n as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, !unplayable.contains(ext) else { return false }
        if extensions.contains(ext) { return true }
        if let t = UTType(filenameExtension: ext), t.conforms(to: .audio) { return true }
        return false
    }

    /// A picked file: its name, or the type the Files app reports (the MIME half of the rule).
    static func isAudio(url: URL) -> Bool {
        if isAudio(fileName: url.lastPathComponent) { return true }
        if unplayable.contains(url.pathExtension.lowercased()) { return false }   // L-44
        if let t = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return t.conforms(to: .audio)
        }
        return false
    }

    /// The most songs one playlist message carries. The photo album's own ceiling, and for the same
    /// reason: every track carries its own key (one wrap per member in a sealed group), and the whole
    /// message has to stay far under the database's 1 MiB per document. More songs go out as more
    /// playlist messages.
    static let maxTracks = 10

    /// The song's file on this phone, if it is here. The sender's own copy is moved into the shared
    /// place the first time it is asked for, so every later read is the plain cache hit.
    static func cachedFile(_ t: MusicTrackRef) -> URL? {
        if let u = DocumentPrefetch.cached(id: t.id, fileName: t.fileName) { return u }
        guard let own = t.ownCopy else { return nil }
        let src = FileManager.default.temporaryDirectory.appendingPathComponent(own)
        guard FileManager.default.fileExists(atPath: src.path) else { return nil }
        let dest = DocumentPrefetch.localURL(id: t.id, fileName: t.fileName)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if (try? FileManager.default.copyItem(at: src, to: dest)) != nil { return dest }
        return nil
    }

    /// Here, or fetched now at tap priority through the shared downloader (joining an automatic
    /// download of the same file if one is running), decrypted into the document cache.
    @MainActor
    static func fetch(_ t: MusicTrackRef, cid: String) async -> URL? {
        if let u = cachedFile(t) { return u }
        guard !t.url.isEmpty, let enc = t.enc else { return nil }
        let dest = DocumentPrefetch.localURL(id: t.id, fileName: t.fileName)
        let ok = await MediaDownloads.shared.download(
            t.url, priority: .user,
            finish: MediaFetch.dataFinisher(enc: enc, cid: cid) { data in
                DocumentPrefetch.write(data, to: dest)
                return true
            })
        guard ok else { return nil }
        return DocumentPrefetch.cached(id: t.id, fileName: t.fileName)
    }

    /// The tags. Async loads only: the synchronous metadata properties are deprecated and block.
    static func readMeta(_ file: URL) async -> MusicMeta {
        let asset = AVURLAsset(url: file)
        var m = MusicMeta()
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if let s = try? await item.load(.stringValue) { m.title = clean(s) }
                case .commonKeyArtist:
                    if let s = try? await item.load(.stringValue) { m.artist = clean(s) }
                case .commonKeyAlbumName:
                    if let s = try? await item.load(.stringValue) { m.album = clean(s) }
                case .commonKeyArtwork:
                    if m.artwork == nil, let d = try? await item.load(.dataValue) { m.artwork = d }
                default:
                    break
                }
            }
        }
        if let d = try? await asset.load(.duration), d.seconds.isFinite, d.seconds > 0 {
            m.duration = d.seconds
        }
        return m
    }

    private static func clean(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The cover, small, as a sealed thumbnail can carry it: the same 300px JPEG a PDF's first page
    /// becomes (`ChatService.documentPreviewJPEG`). nil when the song has no picture.
    static func artworkJPEG(_ art: Data?) -> Data? {
        guard let art, UIImage(data: art) != nil else { return nil }
        let jpeg = ChatService.downscaledJPEG(art, maxDimension: 300, quality: 0.8)
        return jpeg.isEmpty ? nil : jpeg
    }

    /// Reads a picked file's tags from its bytes (the picker hands a security-scoped URL that may be
    /// gone by the time the send runs, so the bytes are written to a scratch file first).
    static func readMeta(data: Data, fileName: String) async -> MusicMeta {
        let ext = (fileName as NSString).pathExtension
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-meta-\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "mp3" : ext)
        guard (try? data.write(to: tmp)) != nil else { return MusicMeta() }
        defer { try? FileManager.default.removeItem(at: tmp) }
        return await readMeta(tmp)
    }

    /// "3:07".
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.isFinite ? seconds.rounded(.down) : 0))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// The playlist's title: the album name when every track says the same one, else nil (the
    /// bubble then says "Playlist").
    static func sharedAlbum(_ metas: [MusicMeta]) -> String? {
        let names = metas.map { $0.album ?? "" }
        guard let first = names.first, !first.isEmpty, names.allSatisfy({ $0 == first }) else { return nil }
        return first
    }
}

/// Carries a decoded cover from the background read to the main actor. UIImage is not Sendable; one
/// thread touches it at a time and this hand-off is the only crossing (same shape as the player's).
private final class CoverBox: @unchecked Sendable {
    let image: UIImage?
    init(_ image: UIImage?) { self.image = image }
}

/// Every song's tags and cover, read once per launch, the first time its file is on the phone.
@MainActor
final class MusicMetaStore: ObservableObject {
    static let shared = MusicMetaStore()
    /// Moves whenever any song's tags arrive, so a row can repaint its words and its cover.
    @Published private(set) var version = 0
    private var metas: [String: MusicMeta] = [:]
    private var covers: [String: UIImage] = [:]
    private var reading: Set<String> = []

    func meta(_ id: String) -> MusicMeta? { metas[id] }
    func cover(_ id: String) -> UIImage? { covers[id] }

    /// Cheap to call on every configure: does nothing unless the file is here and unread.
    func ensure(_ t: MusicTrackRef) {
        guard metas[t.id] == nil, !reading.contains(t.id), let file = MusicFiles.cachedFile(t) else { return }
        reading.insert(t.id)
        let id = t.id
        Task.detached(priority: .utility) {
            var m = await MusicFiles.readMeta(file)
            // The cover is decoded and shrunk here, off main; the row only ever draws it at 52pt.
            let box = CoverBox(m.artwork.flatMap { UIImage(data: $0)?.preparingThumbnail(of: CGSize(width: 160, height: 160)) })
            m.artwork = nil   // the decoded copy is all that is kept
            let meta = m
            await MainActor.run {
                let store = MusicMetaStore.shared
                store.reading.remove(id)
                store.metas[id] = meta
                if let img = box.image { store.covers[id] = img }
                store.version += 1
            }
        }
    }
}

/// Which playlists are open on screen. Not saved: an expanded playlist folds again next launch, the
/// way a long caption's "more" does in the reference app. The chat rebuilds its rows on the
/// notification, because opening one makes that bubble taller.
@MainActor
enum MusicPlaylistUI {
    private static var expanded: Set<String> = []

    static func isExpanded(_ messageId: String) -> Bool { expanded.contains(messageId) }

    static func toggle(_ messageId: String) {
        if expanded.contains(messageId) { expanded.remove(messageId) } else { expanded.insert(messageId) }
        NotificationCenter.default.post(name: .musicPlaylistToggled, object: messageId)
    }
}

extension Notification.Name {
    /// A playlist bubble opened or folded (object: the message id). Posted on main.
    static let musicPlaylistToggled = Notification.Name("fariin.musicPlaylistToggled")
}
