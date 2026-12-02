import SwiftUI
import Foundation

/// ⛔ NORMAL ANIMATED EMOJI FOR THE STORY REACTION STICKER (owner 2026-12-02, screen recording:
/// "it is not using custom emoji: use normal emojis that have animation, not custom"). The sticker's
/// emoji loops as the ordinary emoji, moving, the way the reference app shows it. The art is Google's
/// Noto Emoji Animation (CC BY 4.0, credited in Help & About and in Resources/NotoEmoji/NOTICE.txt).
///
/// Where a file comes from, in order:
/// 1. the app bundle, `NotoEmoji/<cp>.json.gz` (the sticker picker's set, pinned; gzipped, which
///    `TGSDoc` unpacks when it sees the gzip magic);
/// 2. Caches/notoanim/<cp>.json (fetched earlier);
/// 3. a one-off download from Google's font server, checked before it is kept.
/// `cp` is the emoji's scalars in lowercase hex joined by "_" (2764_fe0f, 1f60d). Only codepoints
/// in the bundled index (index.txt, from the project's api.json) are ever asked for, so no request
/// can 404, and one that fails is not asked for again until the app restarts.
enum NotoEmoji {
    private static let remoteBase = "https://fonts.gstatic.com/s/e/notoemoji/latest/"
    /// A real file is 10-300 KB; anything bigger is not one of these.
    private static let maxDownload = 400_000
    /// The download cache's ceiling; the oldest files go first past it.
    private static let diskCap: Int = 10 << 20
    private static let ioQueue = DispatchQueue(label: "NotoEmoji.io", qos: .utility)

    /// Every codepoint Noto has an animation for. Read once, on first use (a static let is lazy and
    /// thread-safe).
    private static let known: Set<String> = {
        guard let url = Bundle.main.url(forResource: "index", withExtension: "txt", subdirectory: "NotoEmoji"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let cp = line.trimmingCharacters(in: .whitespaces).lowercased()
            if !cp.isEmpty { out.insert(cp) }
        }
        return out
    }()

    // Main thread only.
    private static var failed = Set<String>()
    private static var waiting: [String: [(URL?) -> Void]] = [:]

    /// The names to try for an emoji: with the variation selector first, then without it.
    static func codepoints(for emoji: String) -> [String] {
        let scalars: [String] = emoji.unicodeScalars.map { String($0.value, radix: 16) }
        guard !scalars.isEmpty else { return [] }
        var out: [String] = []
        if scalars.contains("fe0f") {
            out.append(scalars.joined(separator: "_"))
        } else if scalars.count == 1 {
            out.append(scalars[0] + "_fe0f")
        }
        let bare = scalars.filter { $0 != "fe0f" }.joined(separator: "_")
        if !bare.isEmpty, !out.contains(bare) { out.append(bare) }
        return out
    }

    /// The codepoint Noto knows this emoji by, if it has it.
    static func codepoint(for emoji: String) -> String? {
        codepoints(for: emoji).first(where: { known.contains($0) })
    }

    static func isAvailable(_ emoji: String) -> Bool { codepoint(for: emoji) != nil }

    /// The Lottie file for `emoji`, or nil. Call on the main thread; `completion` runs on it.
    static func url(for emoji: String, completion: @escaping (URL?) -> Void) {
        guard let cp = codepoint(for: emoji), !failed.contains(cp) else { completion(nil); return }
        if let bundled = Bundle.main.url(forResource: cp + ".json", withExtension: "gz", subdirectory: "NotoEmoji") {
            completion(bundled)
            return
        }
        if waiting[cp] != nil { waiting[cp]?.append(completion); return }
        waiting[cp] = [completion]
        ioQueue.async {
            if let file = cacheFile(cp), FileManager.default.fileExists(atPath: file.path) {
                // Touched, so the cap removes the ones not used for longest.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                finish(cp, file)
                return
            }
            download(cp)
        }
    }

    private static func cacheDir() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent("notoanim", isDirectory: true)
    }

    private static func cacheFile(_ cp: String) -> URL? {
        cacheDir()?.appendingPathComponent(cp + ".json")
    }

    /// Off the main thread. Hands the answer to everyone waiting for `cp`, on the main thread.
    private static func finish(_ cp: String, _ url: URL?) {
        DispatchQueue.main.async {
            if url == nil { failed.insert(cp) }
            let list: [(URL?) -> Void] = waiting.removeValue(forKey: cp) ?? []
            for done in list { done(url) }
        }
    }

    private static func download(_ cp: String) {
        guard let remote = URL(string: remoteBase + cp + "/lottie.json") else { finish(cp, nil); return }
        var request = URLRequest(url: remote)
        request.timeoutInterval = 20
        let task = URLSession.shared.dataTask(with: request) { (data: Data?, response: URLResponse?, error: Error?) in
            ioQueue.async {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard error == nil, status == 200, let data, isLottie(data),
                      let dir = cacheDir(), let file = cacheFile(cp) else {
                    finish(cp, nil)
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try data.write(to: file, options: .atomic)
                } catch {
                    finish(cp, nil)
                    return
                }
                trim(dir, keep: file)
                finish(cp, file)
            }
        }
        task.resume()
    }

    /// A downloaded file is kept only if it is small and is a Lottie document (JSON with layers).
    private static func isLottie(_ data: Data) -> Bool {
        guard data.count > 0, data.count < maxDownload,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return false }
        return dict["layers"] is [Any]
    }

    /// Keeps the download cache under `diskCap`, removing the least recently used first.
    private static func trim(_ dir: URL, keep: URL) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        var entries: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let size = values?.fileSize ?? 0
            total += size
            entries.append((url: file, size: size, date: values?.contentModificationDate ?? .distantPast))
        }
        guard total > diskCap else { return }
        entries.sort { (a: (url: URL, size: Int, date: Date), b: (url: URL, size: Int, date: Date)) -> Bool in
            a.date < b.date
        }
        for entry in entries where total > diskCap {
            if entry.url.lastPathComponent == keep.lastPathComponent { continue }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}

/// The reaction sticker's emoji as a normal animated emoji, looping with no pause from the moment
/// it appears, in a `side` x `side` box (the bubble's emoji box). Drawn the same way as
/// `LoopingCustomEmoji`: the loop is rendered once off the main thread into a strip of frames and a
/// `TimelineView(.animation)` picks the frame for the time, so it moves wherever SwiftUI draws.
/// Until the frames are ready it shows the still glyph exactly as `StoryReactionBubble` draws it,
/// then cross-fades to the frames in 150 ms, so it never blinks. A tap does not restart it.
struct LoopingNotoEmoji: View {
    let emoji: String
    let side: CGFloat

    /// The animated face's size against the box. The Apple glyph (Text at box / 1.2 pt) fills about
    /// 0.86 of the box; Noto's art fills its canvas with a small margin, so drawing the frames at
    /// 0.86 of the box makes the two faces the same size (about 53% of the bubble's diameter, as in
    /// the reference recording) and the cross-fade does not jump.
    static let artScale: CGFloat = 0.86

    /// Bytes per loop for the strip. Noto files are 60 fps and 1-4 s long (median 126 frames, up to
    /// 240); at the default 6 MB a 175 px heart-eyes face drops to 20 fps and the longest to 12 fps,
    /// visibly choppy next to the recording's smooth loop. 12 MB keeps the common ones at 30 fps
    /// (the SPEC's floor) and only one sticker plays at a time.
    static let stripBudget: Int = 12 << 20

    @Environment(\.displayScale) private var displayScale
    @StateObject private var strip = LoopingEmojiStrip()
    @State private var start = Date()
    /// Reduce Motion on: the still glyph only, nothing loaded or ticking.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let art = side * Self.artScale
        let moving = !reduceMotion && !strip.frames.isEmpty
        return ZStack {
            Text(emoji)
                .font(.system(size: max(1, side / 1.2)))
                .lineLimit(1)
                .fixedSize()
                .opacity(moving ? 0 : 1)
            if moving {
                TimelineView(.animation) { ctx in
                    let n = strip.frames.count
                    let t = max(0, ctx.date.timeIntervalSince(start))
                    let i = Int(t * strip.fps) % max(1, n)
                    Image(decorative: strip.frames[min(max(0, i), n - 1)], scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                }
                .frame(width: art, height: art)
                .transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .animation(.easeInOut(duration: 0.15), value: moving)
        .allowsHitTesting(false)
        .onAppear {
            start = Date()
            load()
        }
        .onChange(of: emoji) {
            start = Date()
            load()
        }
        .onChange(of: reduceMotion) {
            start = Date()
            load()
        }
    }

    private func load() {
        guard !reduceMotion else { return }
        let wanted = emoji
        let px = Int((side * Self.artScale * displayScale).rounded())
        let target = strip
        NotoEmoji.url(for: wanted) { (url: URL?) in
            guard let url, let cp = NotoEmoji.codepoint(for: wanted) else { return }
            target.load(url: url, id: "noto:" + cp, px: px, budget: LoopingNotoEmoji.stripBudget)
        }
    }
}
