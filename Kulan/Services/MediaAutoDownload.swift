import Foundation
import Network
import FirebaseFirestore

// Live network state for the auto-download policies (Wi-Fi vs cellular) — and a plain online flag
// for flows that should refuse early instead of opening a doomed sheet (the auth doors: an offline
// "Continue with Google" used to open the web sign-in straight into Safari's connection error page).
final class NetworkState {
    static let shared = NetworkState()
    private let monitor = NWPathMonitor()
    private(set) var isWifi = true     // optimistic until the first path update
    private(set) var isOnline = true   // optimistic until the first path update
    /// 1:1 audit r2 check, 2026-10-08: plainly no path (`.unsatisfied`). `.requiresConnection` (an
    /// on-demand VPN, cellular waking up) is not offline, so a dial is not refused for it.
    private(set) var isUnsatisfied = false
    /// Low Data Mode is on for the current path (Wi-Fi or cellular). The auto-download policies
    /// treat it as cellular (owner 2026-10-23), so a "Wi-Fi only" kind waits for a tap there.
    private(set) var isConstrained = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wasOnline = self.isOnline
            self.isWifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            self.isOnline = path.status == .satisfied
            self.isUnsatisfied = path.status == .unsatisfied
            self.isConstrained = path.isConstrained
            // THE MOMENT THE SIGNAL COMES BACK, and it is announced rather than polled. A send that
            // died on a dropped connection has no way of knowing the line is up again, so it sat
            // there saying "Not delivered" until somebody tapped it — on a phone in a place where
            // the connection drops several times an hour, that is most sends (owner, 2026-08-25:
            // "every corner, even bad network").
            if !wasOnline, self.isOnline {
                DispatchQueue.main.async { NotificationCenter.default.post(name: .networkCameBack, object: nil) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "NetworkState"))
    }
}

extension Notification.Name {
    /// Offline → online. Posted on the main queue, so a view may act on it directly.
    static let networkCameBack = Notification.Name("kulan.networkCameBack")
}

// Media auto-download policies (Settings > Storage and Data), honored for real:
// photos gate their in-bubble auto-load; videos/voice/documents PREFETCH into their
// local caches when a chat is opened and the policy allows the current network.
enum AutoDownloadPrefs {
    enum Kind: String, CaseIterable {
        case photos, videos, audio, documents
        var label: String {
            switch self {
            case .photos: return "Photos"
            case .videos: return "Videos"
            case .audio: return "Audio"
            case .documents: return "Documents"
            }
        }
        // Reference defaults: photos/audio everywhere, videos/documents Wi-Fi only.
        var defaultPolicy: String {
            switch self {
            case .photos, .audio: return "always"
            case .videos, .documents: return "wifi"
            }
        }
    }

    static func policy(_ k: Kind) -> String {
        UserDefaults.standard.string(forKey: "autodl.\(k.rawValue)") ?? k.defaultPolicy
    }
    static func setPolicy(_ k: Kind, _ p: String) {
        UserDefaults.standard.set(p, forKey: "autodl.\(k.rawValue)")
    }
    static func reset() {
        for k in Kind.allCases { UserDefaults.standard.removeObject(forKey: "autodl.\(k.rawValue)") }
    }
    static func label(_ p: String) -> String {
        switch p {
        case "always": return "Wi-Fi and Cellular"
        case "wifi":   return "Wi-Fi"
        default:        return "Never"
        }
    }
    static func allowedNow(_ k: Kind) -> Bool {
        switch policy(k) {
        case "always": return true
        case "wifi":   return currentNetwork == .wifi
        default:        return false
        }
    }

    /// The connection as the policies see it: Wi-Fi only when it is Wi-Fi (or wired) AND not in Low
    /// Data Mode; everything else, no connection included, is cellular (the reference app's rule for
    /// "no connection").
    static var currentNetwork: VoiceAutoDownload.Network {
        VoiceAutoDownload.network(isWifi: NetworkState.shared.isWifi,
                                  isConstrained: NetworkState.shared.isConstrained)
    }

    /// ⛔ THE START OF A VIDEO ON MOBILE DATA (speed plan item 14, 2026-12-02). With videos on
    /// "Wi-Fi" a row on screen over mobile data fetched nothing before the tap, so every tap waited
    /// for the network. Now it fetches a small opening (about 0.5 MB, `ChatVideoStream`) unless this
    /// switch is off (Settings > Storage and Data > Videos), Low Data Mode is on, or videos are set
    /// to "Never". On by default.
    static let videoStartsKey = "autodl.videoStartsCellular"
    static var videoStartsOnCellular: Bool {
        UserDefaults.standard.object(forKey: videoStartsKey) as? Bool ?? true
    }
    /// Whether that small opening may load right now.
    static var smallVideoStartAllowedNow: Bool {
        videoStartsOnCellular && policy(.videos) != "never"
            && NetworkState.shared.isOnline && !NetworkState.shared.isConstrained
    }

    static var voicePolicy: VoiceAutoDownload.Policy {
        VoiceAutoDownload.Policy(rawValue: policy(.audio)) ?? .always
    }
}

// Prefetches a chat's media into the local caches per policy, so tapping plays
// instantly. Files over 200 MB never auto-download (reference rule).
enum MediaAutoDownloader {
    static var maxAutoBytes: Int64 { Int64(ConfigClient.int(ConfigClient.K.autoDownloadMaxMB)) * 1024 * 1024 }   // 200 MB

    /// ⛔ THE CEILING FOR AUTO-DOWNLOADING A PHOTO, his instruction 2026-08-27: "between 1 and 10 MB".
    ///
    /// The reference has no per-photo ceiling at all — their photo preference defaults to
    /// `wifiAndCellular` and the only cap is `neverLimit = 200 MB`, which no photo reaches. The other
    /// app he compares against caps photos at 1 MB in every preset, but it also re-encodes what it
    /// sends, so 1 MB there is a whole photo and here it is barely half of one: a phone camera JPEG
    /// is routinely 2–5 MB, and a 1 MB ceiling would put a Download button on almost every picture
    /// he receives, which is the opposite of what he is asking for.
    ///
    /// 8 MB is the top of the range he gave, minus room to be sure: every ordinary camera photo
    /// lands well under it and arrives on its own, while something pathological — a screenshot burst
    /// stitched into one frame, an exported panorama — waits for a tap. Moving it is this one line.
    ///
    /// ⚠️ MEASURED ON THE CIPHERTEXT, because that is what the response reports and what actually
    /// crosses the network. The padding over plaintext is small and always in the safe direction.
    static var photoAutoBytes: Int64 { Int64(ConfigClient.int(ConfigClient.K.autoDownloadPhotoMB)) * 1024 * 1024 }   // 8 MB

    /// ⛔ VOICE NOTES FETCH AT ONCE, AHEAD OF EVERYTHING ELSE — his report, 2026-08-27: a received
    /// voice message takes too long to become playable, and the reference app he named is instant.
    ///
    /// Read from their `ChatMessageInteractiveFileNode`, which is where the answer turned out to be:
    ///
    ///     if let updatedFetchControls = updatedFetchControls {
    ///         let _ = strongSelf.fetchControls.swap(updatedFetchControls)
    ///         if arguments.automaticDownload {
    ///             updatedFetchControls.fetch(false)      // false = not user-initiated
    ///         }
    ///     }
    ///
    /// That runs as the bubble LAYS OUT. There is no delay, no viewport test and no batching: the
    /// row existing is the trigger. Ours waited on a 1.2s debounce shared with every other kind of
    /// media, so a note arriving while he watched sat untouched for over a second before its
    /// download even began — and then had to finish before it could play, because (see below) it is
    /// never streamed.
    ///
    /// ⚠️ AND THEY DO NOT STREAM VOICE, which is worth stating because it is the opposite of what
    /// one would guess. In the same file, the button state for a file that is not local yet:
    ///
    ///     case .Remote, .Paused:
    ///         if isAudio && !isVoice { state = .play }     // music plays while still remote
    ///         else                   { state = .download } // a voice note must be local first
    ///
    /// Music streams and carries a little cache ring; a voice note shows Download until the bytes
    /// are all here. Their speed is not clever streaming, it is that the fetch started the instant
    /// the message existed. So this is the whole of the fix, and no partial-playback machinery is
    /// needed to match them.
    ///
    /// Kept separate from `sweep` rather than merged into it: the full pass walks videos, documents
    /// and the save-to-photos hook, and it wants its debounce. This one is voice only, so it is
    /// cheap enough to run on every arrival.
    ///
    /// ⛔ ONLY AROUND WHAT IS ON SCREEN — owner 2026-10-23, the reference's rule read from its source
    /// (see `VoiceAutoDownload`). This used to walk EVERY loaded message, so paging back through a
    /// long chat downloaded every voice note in every page it passed, and a one-time note among them
    /// was decrypted into the permanent cache. Now: the notes on screen, the next three in the
    /// reading direction, and nothing else; each one through `VoiceAutoDownload.decide`.
    @MainActor static func sweepVoiceNotes(_ items: [Message], cid: String,
                                           index: (String) -> Int?) {
        let vp = viewports[cid]
        let range: ClosedRange<Int>? = vp.flatMap { v in
            guard let a = index(v.firstId), let b = index(v.lastId), a <= b, b < items.count else { return nil }
            return a...b
        }
        let rows = VoiceAutoDownload.window(count: items.count, visible: range,
                                            followsNewest: vp?.followsNewest ?? true,
                                            towardOlder: vp?.towardOlder ?? true,
                                            isVoice: { items[$0].isAudio })
        for i in rows { MediaFetch.requestVoice(items[i], cid: cid, priority: .auto) }
    }

    /// The list's visible rows for one chat, kept by id because older pages prepend and shift every
    /// index. `towardOlder` is the reading direction the reference prefetches in.
    private struct Viewport { var firstId: String; var lastId: String; var followsNewest: Bool; var towardOlder: Bool }
    @MainActor private static var viewports: [String: Viewport] = [:]

    /// From the message list's settle points: these rows (ids, any order) are on screen now.
    @MainActor static func noteViewport(cid: String, rowIds: [String], items: [Message],
                                        index: (String) -> Int?) {
        let idx = rowIds.compactMap(index).filter { $0 < items.count }
        guard let lo = idx.min(), let hi = idx.max() else { return }
        let prev = viewports[cid]
        var towardOlder = prev?.towardOlder ?? true
        if let p = prev, let oldLo = index(p.firstId), oldLo != lo { towardOlder = lo < oldLo }
        viewports[cid] = Viewport(firstId: items[lo].rowId, lastId: items[hi].rowId,
                                  followsNewest: hi >= items.count - 1, towardOlder: towardOlder)
        sweepVoiceNotes(items, cid: cid, index: index)
    }

    @MainActor static func sweep(_ items: [Message], cid: String) {
        for m in items {
            // "Save to Photos" (Settings > Chats) rides this pass: it is already the one place that
            // walks a chat's media with the keys in hand. It does its own incoming/view-once/
            // already-saved checks, and it is a no-op when the setting is off.
            AutoSaveToPhotos.consider(m, cid: cid)

            // Through the shared downloader with the video finisher, so a clip the sweep is already
            // fetching is JOINED by the bubble and the player instead of fetched again beside it.
            // Never a view-once clip (owner 2026-11-29): its clear copy is made only when it is opened.
            if m.isVideo, !m.viewOnce, AutoDownloadPrefs.allowedNow(.videos), VideoCache.url(for: m.id) == nil,
               !DeadMedia.contains(m.id), let u = m.videoUrl, !u.isEmpty {
                MediaFetch.requestVideo(url: u, enc: m.enc, cid: cid, messageId: m.id,
                                        authorId: m.authorId, priority: .auto)
            }
            // Voice notes are NOT here any more (owner 2026-10-23): this pass walks every loaded
            // message, and a voice note downloads by itself only around the visible rows
            // (`sweepVoiceNotes`).
            // Documents: size cap enforced (fileSize travels in the message doc).
            // 2026-09-24 audit: THIS BRANCH WAS EMPTY, so the Documents row in Storage and Data
            // changed nothing. The file is now fetched, decrypted and written to the exact path
            // ThreadView.openFile opens it from (`DocumentPrefetch.localURL`), and openFile uses that
            // copy when it is there instead of downloading again.
            if m.isFile, AutoDownloadPrefs.allowedNow(.documents), Int64(m.fileSize ?? 0) <= maxAutoBytes,
               let u = m.fileUrl, !u.isEmpty, m.enc != nil,
               DocumentPrefetch.cached(id: m.id, fileName: m.fileName) == nil {
                let dest = DocumentPrefetch.localURL(id: m.id, fileName: m.fileName)
                fetch(id: m.id, url: u, meta: m.enc, cid: cid) { DocumentPrefetch.write($0, to: dest); return true }
            }
        }
    }

    /// One shared job per url (see MediaDownloads): retries, resume and dedup come with it. The old
    /// per-id set here only deduplicated against itself, not against the player or the bubble.
    private static func fetch(id: String, url: String, meta: EncMeta?, cid: String,
                              store: @escaping @Sendable (Data) -> Bool) {
        Task { @MainActor in
            MediaDownloads.shared.request(url, priority: .auto,
                                          finish: MediaFetch.dataFinisher(enc: meta, cid: cid, store: store))
        }
    }
}

/// 2026-09-24 audit: WHERE A DOCUMENT LIVES ONCE IT IS HERE. One folder per message in the temporary
/// directory, holding the file under its sanitised name: the same place and the same name
/// ThreadView.openFile has always written to before opening it, now shared so the auto-download
/// sweep can put a file there ahead of the tap. The name comes from the sender, so it is reduced to
/// its last component with separators stripped (the reasoning is in openFile).
enum DocumentPrefetch {
    static func safeName(_ fileName: String?) -> String {
        let raw = (fileName ?? "file") as NSString
        var safe = raw.lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if safe.isEmpty || safe == "." || safe == ".." { safe = "file" }
        return safe
    }

    static func localURL(id: String, fileName: String?) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("open-\(id)", isDirectory: true)
            .appendingPathComponent(safeName(fileName))
    }

    /// The local copy, if a complete one is there. Written atomically, so a file that exists is whole.
    static func cached(id: String, fileName: String?) -> URL? {
        let u = localURL(id: id, fileName: fileName)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The URL to hand QuickLook. A file sent without an extension ("scan", "notes") reached the
    /// preview as a bare name, and QuickLook decides what it is from the extension alone, so a
    /// perfectly good document showed as unpreviewable. For such a file this sniffs the first bytes
    /// and returns a copy beside it that carries the matching extension. Anything unrecognised, or
    /// a file that already has an extension, comes back unchanged.
    static func previewURL(for local: URL) -> URL {
        guard local.pathExtension.isEmpty,
              let fh = try? FileHandle(forReadingFrom: local) else { return local }
        let head = (try? fh.read(upToCount: 64 * 1024)) ?? Data()
        try? fh.close()
        guard let ext = sniffExtension(head) else { return local }
        let typed = local.appendingPathExtension(ext)
        let fm = FileManager.default
        if !fm.fileExists(atPath: typed.path) {
            guard (try? fm.copyItem(at: local, to: typed)) != nil else { return local }
        }
        return typed
    }

    /// Common document types by their leading bytes. Office files are zips; the part names inside
    /// (word/, xl/, ppt/) sit near the start of the archive and tell them apart.
    static func sniffExtension(_ d: Data) -> String? {
        func starts(_ bytes: [UInt8], at off: Int = 0) -> Bool {
            d.count >= off + bytes.count && d.dropFirst(off).prefix(bytes.count).elementsEqual(bytes)
        }
        if starts([0x25, 0x50, 0x44, 0x46]) { return "pdf" }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if starts(Array("GIF8".utf8)) { return "gif" }
        if starts(Array("RIFF".utf8)), starts(Array("WEBP".utf8), at: 8) { return "webp" }
        if starts(Array("ftyp".utf8), at: 4) {
            let brand = String(decoding: d.dropFirst(8).prefix(4), as: UTF8.self)
            if brand.hasPrefix("hei") || brand.hasPrefix("mif1") { return "heic" }
            if brand.hasPrefix("qt") { return "mov" }
            if brand.hasPrefix("M4A") { return "m4a" }
            return "mp4"
        }
        if starts(Array("ID3".utf8)) { return "mp3" }
        if starts(Array("{\\rtf".utf8)) { return "rtf" }
        if starts([0xD0, 0xCF, 0x11, 0xE0]) { return "doc" }   // legacy Office; QuickLook sorts it out
        if starts([0x50, 0x4B, 0x03, 0x04]) {
            let names = String(decoding: d, as: UTF8.self)
            if names.contains("word/") { return "docx" }
            if names.contains("xl/") { return "xlsx" }
            if names.contains("ppt/") { return "pptx" }
            return "zip"
        }
        // Plain text: valid UTF-8 with no NUL bytes in what we read. The read may have cut the last
        // character in half, so up to three trailing bytes are allowed to be incomplete.
        if !d.isEmpty, !d.contains(0),
           (0...3).contains(where: { String(data: d.dropLast($0), encoding: .utf8) != nil }) { return "txt" }
        return nil
    }
}
