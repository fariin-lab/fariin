import UIKit

/// ⛔ THE PICTURES THE NOTIFICATION BANNER SHOWS FOR A CUSTOM EMOJI (owner 2026-11-29, see
/// Shared/NotifEmoji.swift). The notification extension cannot play a .tgs (no rlottie there, ~24 MB
/// of memory), so this app draws one still of each custom emoji, the same fullest frame the bubbles
/// use (`TGSDoc.fullestStill`), and leaves it as a PNG in the App Group (`NotifEmoji.stillFile`).
/// The extension only copies that file onto the banner.
///
/// Which: all 181 built-in ones (they ship in the app, so a banner can show one this phone never
/// drew in a chat), and each uploaded one whose file this phone already has. An uploaded file is
/// never downloaded for this alone; when one lands (`UploadedEmoji.landed`) it is drawn then. One
/// removed in the admin panel loses its still too.
///
/// Cost: drawn once per key, a missing file only, one at a time on a utility queue, some seconds
/// after launch. About 181 PNGs of 200 px, a few MB in all. Files are public art, not account data,
/// so sign-out leaves them.
enum NotifEmojiStills {
    private static let queue = DispatchQueue(label: "NotifEmojiStills", qos: .utility)
    private static let lock = NSLock()
    private static var queued = false
    private static var landedWatch: NSObjectProtocol?

    /// At launch: the first pass after a pause (launch work goes first), and a watch for uploaded
    /// files landing later. Main thread.
    static func start() {
        if landedWatch == nil {
            landedWatch = NotificationCenter.default.addObserver(
                forName: UploadedEmoji.landed, object: nil, queue: .main) { _ in refresh(after: 1) }
        }
        refresh(after: 10)
    }

    private static var activeWatch: NSObjectProtocol?

    /// `start` once, the first time the app comes to the foreground (a background launch waits for
    /// it). Main thread.
    static func startOnFirstActivation() {
        guard activeWatch == nil else { return }
        activeWatch = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            guard let w = activeWatch else { return }
            NotificationCenter.default.removeObserver(w)
            activeWatch = nil
            start()
        }
    }

    /// Draws every still that is missing (coalesced: calls while one waits are one pass). Any thread.
    static func refresh(after delay: TimeInterval = 2) {
        let go: Bool = lock.withLock {
            guard !queued else { return false }
            queued = true
            return true
        }
        guard go else { return }
        queue.asyncAfter(deadline: .now() + delay) {
            lock.withLock { queued = false }
            fill()
        }
    }

    private static func fill() {
        // Thread-safe reads only: the stored panel list, never `LiveFeatures` (main actor).
        let listed = UploadedEmoji.parse(UserDefaults.standard.array(forKey: UploadedEmoji.storeKey)).map(\.id)
        let fm = FileManager.default
        guard let folder = NotifEmoji.stillFile("ce_1")?.deletingLastPathComponent() else { return }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)

        // An uploaded one removed in the panel: its still goes too.
        let keep = Set(listed.map { "cu_" + $0 + ".png" })
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix("cu_") && !keep.contains(name) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }

        let builtIn = (1...NotifEmoji.builtInCount).map { n -> (String, URL?) in
            ("ce_\(n)", Bundle.main.url(forResource: "ce_\(n)", withExtension: "tgs", subdirectory: "CustomReactions"))
        }
        let uploaded = listed.map { ("cu_" + $0, UploadedEmoji.fileURL($0)) }
        for (key, source) in builtIn + uploaded {
            guard let source, let file = NotifEmoji.stillFile(key), !fm.fileExists(atPath: file.path) else { continue }
            autoreleasepool { draw(source, to: file) }
        }
    }

    private static func draw(_ source: URL, to file: URL) {
        guard let data = try? Data(contentsOf: source), let doc = TGSDoc(data),
              let cg = doc.fullestStill(NotifEmoji.stillSide),
              let png = UIImage(cgImage: cg).pngData(), !png.isEmpty else { return }
        // The extension runs on a locked phone (after the first unlock since boot).
        try? png.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
