//
// Download the stories you are about to reach, while you are watching the one in front of you.
//

import Foundation
import UIKit
import Network   // NWPathMonitor, for "is this connection the expensive one"

/// WHY STORIES FEEL SLOW, AND WHAT THE REFERENCE APP DOES ABOUT IT.
///
/// Nothing was downloaded until you arrived at it, so every single story began with a wait. The owner
/// put it exactly right: the good apps download the next one in the background while you are still
/// watching this one, so you never meet a loading state at all.
///
/// The reference app's rule, read from its source:
///
///   :737  private static let subsequentItemsToLoad = 3
///   :738  ensureSubsequentItemsDownloaded()
///   :747  while subsequentItems.count < subsequentItemsToLoad { ...contextAfter... }
///   :762  subsequentItems.forEach { $0.startAttachmentDownloadIfNecessary() }
///   :498  called whenever the current message changes
///
/// Three things worth copying and we copy all three. It runs on EVERY item change, not just when a
/// person's stories end. It keeps THREE ahead, not one, so a fast tapper stays in front of the
/// network. And when the person you are watching has fewer than three left, it carries on into the
/// NEXT PERSON's stories, which is the moment a story viewer is most likely to stall, because
/// crossing to somebody new is where there is nothing warm at all.
///
/// It also runs off the main thread, which matters more here than it looks: this fires while a story
/// is playing and a video is decoding.
public enum StoryPrefetcher {

    /// The reference app's number.
    public static let lookahead = 3

    /// HOW MANY VIDEOS AHEAD ON MOBILE DATA. Owner's decision, 2026-08-09: pre-download on cellular
    /// too, so tapping onto a video is smooth the way another mainstream messenger is, but keep it tight. Two is the
    /// smallest number that survives a normal tap-tap — the one you are about to reach and the one
    /// after it — while a third is a clip most people never get to.
    ///
    /// Wi-Fi keeps the full `lookahead`. Low Data Mode gets none: that switch is the person telling
    /// the system to spend nothing it does not have to, and guessing is exactly what it means.
    private static let cellularVideoLookahead = 2

    private static let lock = NSLock()
    private static var inFlight = Set<String>()
    /// Speculative downloads currently running, so one for a story that has been passed can be
    /// stopped rather than paid for. `lookahead` marks the ones the viewer's window owns — the row's
    /// first-card warms are not the window's to cancel.
    private static var running: [String: (task: URLSessionTask, lookahead: Bool)] = [:]
    /// Bumped by `cancelAll`. A whole download started before it carries the old number, so its
    /// late completion (answered by `VideoDownloads.cancelAll` on main, after this table was
    /// already cleared) cannot remove the `running` row or release the claim of a NEWER download
    /// of the same clip started in that gap.
    private static var epoch = 0
    private static let queue = DispatchQueue(label: "fariin.story.prefetch", qos: .utility)

    /// Posted on the main queue when the connection gets better: Wi-Fi after mobile data, or any
    /// connection after none. The app warms its story tray again on it (2026-11-29).
    public static let networkImproved = Notification.Name("StoryPrefetcher.networkImproved")

    // MARK: What the arrival download did (for the STORYIMG# line)

    /// ⛔ WHAT HAPPENED TO EACH ARRIVAL DOWNLOAD — owner 2026-11-29: hours in the app without opening
    /// Stories, then every story opened on a spinner. The STORYIMG# line says, for the story that was
    /// slow, whether the tray download ever ran for it and how it ended ("ok", "http403", "err-1009"
    /// for a refused or missing connection, ...), and how long ago the last arrival pass ran. Media
    /// only, never posters; cleared once it holds 300 urls.
    private static let noteLock = NSLock()
    private static var warmNotes: [String: (outcome: String, at: Date)] = [:]
    private static var lastPassAt: Date?

    static func noteWarm(_ urlString: String, _ outcome: String) {
        noteLock.lock(); defer { noteLock.unlock() }
        if warmNotes.count >= 300 { warmNotes.removeAll() }
        warmNotes[urlString] = (outcome, Date())
    }

    /// "ok@120s" (outcome, seconds ago), or "none" when no arrival download ever ran for this url.
    static func warmNote(_ urlString: String) -> String {
        noteLock.lock(); defer { noteLock.unlock() }
        guard let n = warmNotes[urlString] else { return "none" }
        return "\(n.outcome)@\(Int(-n.at.timeIntervalSinceNow))s"
    }

    /// Seconds since the last arrival pass (`prefetchFirsts`), or "never".
    static var passAge: String {
        noteLock.lock(); defer { noteLock.unlock() }
        return lastPassAt.map { "\(Int(-$0.timeIntervalSinceNow))s" } ?? "never"
    }

    /// WHAT KIND OF CONNECTION THIS IS. `NWPathMonitor` is the only thing that answers it, and it
    /// answers asynchronously — so until the first update lands the conservative answer stands:
    /// assume the expensive one. Being briefly shallow on Wi-Fi costs a moment of loading; being
    /// briefly deep on cellular costs somebody's data, and only one of those is worth risking.
    private enum Net {
        private static let monitor = NWPathMonitor()
        /// Its own gate, deliberately not the prefetcher's `lock`: this one is taken from the
        /// monitor's queue on every network change, and sharing it would make a path update wait
        /// behind a download bookkeeping call for no reason.
        private static let gate = NSLock()
        private static let watch = DispatchQueue(label: "fariin.story.net")
        private static var expensive = true
        private static var constrained = false
        private static var started = false
        private static var satisfied = true
        private static var heard = false

        private static func start() {
            gate.lock(); defer { gate.unlock() }
            guard !started else { return }
            started = true
            monitor.pathUpdateHandler = { path in
                gate.lock()
                let nowSatisfied = path.status == .satisfied
                // Wi-Fi after mobile data, or any connection after none. The first answer is the
                // starting state, not a change.
                let better = heard && nowSatisfied && (!satisfied || (expensive && !path.isExpensive))
                heard = true
                satisfied = nowSatisfied
                expensive = path.isExpensive
                constrained = path.isConstrained
                gate.unlock()
                if better {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: StoryPrefetcher.networkImproved, object: nil)
                    }
                }
            }
            monitor.start(queue: watch)
        }

        static var isExpensive: Bool { start(); gate.lock(); defer { gate.unlock() }; return expensive }
        static var isConstrained: Bool { start(); gate.lock(); defer { gate.unlock() }; return constrained }
    }

    /// Warm everything from `index` onwards, up to `lookahead` items, out of the flattened list of
    /// every story in the viewer in the order they will be watched. Flattened ACROSS people on
    /// purpose, so the last story of one person warms the first of the next.
    public static func prefetch(from index: Int, in stories: [Story]) {
        guard index >= 0, !stories.isEmpty else { return }
        let end = min(stories.count, index + 1 + lookahead)
        guard index + 1 < end else { return }
        let upcoming = Array(stories[(index + 1)..<end])
        queue.async {
            // HOW DEEP THE VIDEO GUESS GOES, decided per call because the connection can change
            // mid-viewing. Posters are unaffected: they are a few KB and worth any connection.
            let videoDepth = Net.isConstrained ? 0
                           : (Net.isExpensive ? cellularVideoLookahead : lookahead)
            // AND STOP PAYING FOR THE ONES BEHIND. This runs on every item change, so a clip warmed
            // for a story that has since been passed — or skipped over by a fast tapper — is no
            // longer wanted, and on mobile data an unwanted download is the whole cost this feature
            // has to justify. Only the window's own downloads are cancelled; the row's first-card
            // warms are somebody else's bet.
            //
            // ⚠️ THE ITEM BEING WATCHED IS KEPT, and it is not in `upcoming`. Its warm was started
            // one call ago, when it was still the next one along, and it can easily be most of the
            // way through at the moment you arrive on it. Cancelling that would throw those bytes
            // away and leave the player to fetch the same clip again from zero — the exact wait
            // this whole feature exists to remove.
            let wanted = Set([stories[index].mediaURL] + upcoming.prefix(videoDepth).map(\.mediaURL))
            cancelStaleWindow(keeping: wanted.union(wanted.map { wholeKey($0) }))
            // ⛔ THE STORY ON SCREEN GOES FIRST — 2026-11-26, owner: "superfast stories". If its
            // opening is still coming down on a background warm (the chat list's arrival download),
            // that warm moves to the front of the line now instead of queueing behind the others.
            if stories[index].config.mediaType == .video, let current = URL(string: stories[index].mediaURL) {
                StoryVideoStream.expedite(current)
                // And its WHOLE download, started as a guess when it was the next one along, is now
                // the clip being waited on (owner 2026-12-04, the second video frozen): first in line.
                lock.lock(); let whole = running[wholeKey(stories[index].mediaURL)]?.task; lock.unlock()
                whole?.priority = URLSessionTask.highPriority
            }
            // ⛔ THE VERY NEXT CLIP, WHOLE — see `warmWhole`. The prefix warm below still runs for it,
            // so a tap that beats the whole download still finds its opening.
            if let next = upcoming.first, next.config.mediaType == .video, videoDepth > 0 {
                startWhole(next.mediaURL, window: true, frame0: true)
            }
            for (offset, story) in upcoming.enumerated() {
                // The poster first and always. It is a few KB, it is what the blurred loading state
                // draws, and having it means the story can never open on nothing.
                warmImage(story.previewURL, poster: true)
                // Then the media itself, which is the part that removes the wait. EACH KIND INTO THE
                // CACHE ITS OWN READER ACTUALLY LOOKS IN, which is the thing to get right here. A
                // photo is read from `StoryDiskCache` by ImageLoader. A video is NOT: VideoLoader
                // hands the url to `CacheManager`, which downloads it to a file and plays the file,
                // and AVPlayer never consults URLCache at all. Warming the wrong one would look like
                // it worked and download everything twice.
                switch story.config.mediaType {
                case .video:
                    // The clip you are about to reach is worth mobile data; the third one along is
                    // not. See `cellularVideoLookahead`.
                    guard offset < videoDepth else { continue }
                    // The clip's OWN prefix when the uploader recorded one, this file's default when
                    // it did not. Only read when range streaming is on — see `warmVideo`.
                    // 2026-11-26: a recorded prefix is now MEASURED (one second, 256KB..1.5MB) and is
                    // used as it is; only an unrecorded one takes the default (`StoryVideoStream.prefix`).
                    // The very next item is about to be watched: normal priority (see `warmPrefix`).
                    warmVideo(story.mediaURL, allowsCellular: true, window: true,
                              prefixBytes: offset == 0 ? StoryVideoStream.leadPrefix(recorded: story.preloadPrefix)
                                                       : StoryVideoStream.prefix(recorded: story.preloadPrefix),
                              urgent: offset == 0, frame0: offset < frameLookahead)
                // The next two photos may use mobile data, as the next two clips already do
                // (2026-11-29): on cellular no photo ahead was ever warmed. Low Data Mode refuses.
                default:     warmImage(story.mediaURL, poster: false, allowsCellular: offset < cellularVideoLookahead)
                }
            }
        }
    }

    /// EVERYTHING STOPS. Called when the viewer goes away — see `StoryView.onDisappear`. Until this
    /// existed the only cancellation in the app was `cancelStaleWindow`, which runs on an item change
    /// INSIDE the viewer, so closing one could leave the whole lookahead running to completion.
    ///
    /// The in-flight set is cleared too, or a url warmed by the session that just ended would be
    /// refused by `claim` for the rest of the process.
    ///
    /// `stopTransfers` (sign-out only): also cancel the prefix downloads this table holds. Clearing the
    /// table alone left them running after the wipe, writing the leaving account's clips back into
    /// the cache and keeping a half-finished entry the next account's first open would wait on.
    public static func cancelAll(stopTransfers: Bool = false) {
        lock.lock()
        let tasks = stopTransfers ? running.values.map { $0.task } : []
        running.removeAll()
        inFlight.removeAll()
        epoch += 1
        lock.unlock()
        for t in tasks { t.cancel() }
        CacheManager.cancelAllDownloads()
    }

    /// Cancel the window's running video downloads that are no longer in it.
    /// ⛔ WHOLE CLIPS, ON THE PHONE BEFORE THEY ARE REACHED — owner 2026-10-13: "swipe from Abdi's
    /// story to Ali's, Ali's video stays paused for seconds after the turn".
    ///
    /// MEASURED (KulanTests/StoryPlaybackStartTests, CI simulator, a full-bitrate 3MB clip): a clip
    /// that is a whole local file starts 8-300ms after landing; the same clip read through
    /// `StoryVideoStream` from a 1.5MB prefix takes ~1.5s on a good connection and ~10s on a slow
    /// one, because AVPlayer fed through a resource loader holds playback far longer than the bytes
    /// need. The reference apps do not stream into AVPlayer either: one downloads the next three
    /// stories in full and plays local files, another fetches each media item as one encrypted blob
    /// and then opens it, and the one that streams prefixes runs its own player, not AVPlayer. So the clips a turn can land on are fetched WHOLE into `VideoCache`, where
    /// `StoryItemVideoView.ensureContent` finds them and plays the file: the next item, and the item
    /// each neighbouring person would open on. Low Data Mode still gets nothing (`Net.isConstrained`).
    public static func warmWhole(_ stories: [Story]) {
        queue.async {
            guard !Net.isConstrained else { return }
            for s in stories where s.config.mediaType == .video { startWhole(s.mediaURL, window: false) }
        }
    }

    private static func wholeKey(_ url: String) -> String { "whole|" + url }

    private static func startWhole(_ urlString: String, window: Bool, frame0: Bool = false) {
        guard !urlString.isEmpty, let url = URL(string: urlString) else { return }
        if CacheManager.cachedFileIfUsable(for: url) != nil {
            if frame0 { warmFirstFrame(urlString) }
            return
        }
        let key = wholeKey(urlString)
        // Claim and epoch in ONE lock, so a `cancelAll` cannot land between them.
        lock.lock()
        guard !inFlight.contains(key) else { lock.unlock(); return }
        inFlight.insert(key)
        let started = epoch
        lock.unlock()
        CacheManager().loadVideo(from: url, speculative: true, allowsCellular: true,
                                 onTask: { task in
                                     lock.lock()
                                     if epoch == started { running[key] = (task, window) }
                                     lock.unlock()
                                 },
                                 completion: { result in
                                     // Only this download's own rows: after a `cancelAll` they may
                                     // belong to a newer download of the same clip.
                                     lock.lock()
                                     if epoch == started {
                                         running.removeValue(forKey: key)
                                         inFlight.remove(key)
                                     }
                                     lock.unlock()
                                     if case .success = result { noteWarm(urlString, "whole-ok") }
                                     else { noteWarm(urlString, "whole-fail") }
                                     // ⚠️ ONLY A FILE THAT ARRIVED. Since build 1274 a viewer close
                                     // (`cancelAll`) answers every cancelled whole download with a
                                     // failure; a failure here used to start a frame decode and a
                                     // "file ready" notice for a file that is not there, right as the
                                     // next story was opening.
                                     guard case .success = result else { return }
                                     if frame0 { warmFirstFrame(urlString) }
                                     // Owner 2026-10-14: say so, so a prepared neighbour can move
                                     // onto the file BEFORE the turn lands (see `storyWholeFileReady`).
                                     DispatchQueue.main.async {
                                         NotificationCenter.default.post(name: .storyWholeFileReady, object: urlString)
                                     }
                                 })
    }

    private static func cancelStaleWindow(keeping wanted: Set<String>) {
        lock.lock()
        let doomed = running.filter { $0.value.lookahead && !wanted.contains($0.key) }
        for key in doomed.keys { running.removeValue(forKey: key) }
        lock.unlock()
        // Outside the lock: cancelling fires the completion handler, which takes it again.
        for entry in doomed.values { entry.task.cancel() }
    }

    /// THE ONE STORY THE LOOKAHEAD CANNOT REACH: the first one.
    ///
    /// `prefetch(from:in:)` runs inside the viewer, so it can only ever warm what comes AFTER
    /// something you already opened. That leaves the very first tap cold every single time, which is
    /// the tap people judge the app on. The standard messengers both warm the front of each ring
    /// while you are still looking at the list.
    ///
    /// Two depths on purpose, because this is speculation and speculation costs somebody's data:
    ///
    /// - The POSTER for every ring passed in. A few KB each, and it is what the card and the opening
    ///   frame draw, so it is the difference between opening onto a picture and opening onto grey.
    /// - The MEDIA for `mediaDepth` rings only. The first ones in the row are the ones actually
    ///   opened; pulling a video for somebody eight cards along that nobody scrolls to is waste.
    ///
    /// Both go through the same warmers as the lookahead, so they land in the same caches, they
    /// dedupe against the same in-flight set, and they stand down on a constrained connection.
    /// Deliberately NOT a `Story`. The caller here is the chat-list story row, which has our own
    /// model and no reason to build StoryUI's — three fields is the whole job.
    public struct Item {
        public let media: String
        public let poster: String?
        public let isVideo: Bool
        /// The first unseen story of its person: the one a tap on their card opens.
        public let leading: Bool
        /// The story's recorded `preloadPrefix`, 0 when it has none (see `StoryVideoStream.prefix`).
        public let prefix: Int64
        public init(media: String, poster: String?, isVideo: Bool, leading: Bool = false, prefix: Int64 = 0) {
            self.media = media; self.poster = poster; self.isVideo = isVideo; self.leading = leading
            self.prefix = prefix
        }
    }

    /// ⛔ MOBILE DATA GETS THE OPENING OF THE FIRST STORY OF THE FIRST TEN PEOPLE — owner 2026-10-12.
    /// The reference app's arrival preload: one item per person (first unseen), ten people, and its
    /// default auto-download settings keep stories ON for cellular. Ours sent no video at all on
    /// cellular, so every tap on mobile data started from nothing. Only the prefix goes (see
    /// `StoryVideoStream.defaultPrefix`), so the worst case is ten prefixes, not ten clips.
    /// ⛔ 20 SLOTS NOW, 2026-11-26 (plan A): a measured one-second prefix (512KB or less) takes one
    /// slot, an unmeasured or larger one takes two, so twenty small ones or ten 1.5MB ones as before.
    private static let cellularLeadingVideos = 20
    /// People whose first PHOTO story may come down on mobile data on arrival (2026-11-29).
    private static let cellularLeadingPhotos = 10
    private static let smallPrefix: Int64 = 512 * 1024
    /// A person's second and third stories, warmed on arrival: the opening only, as before.
    private static let trailingPrefix: Int64 = 512 * 1024
    /// People whose first story comes down WHOLE on arrival (owner 2026-10-14, see `prefetchFirsts`).
    private static let wifiWholeLeading = 8
    private static let cellularWholeLeading = 3

    /// - Parameter decode: false = bytes to disk only, no decoded pixels. For the app's arrival
    ///   download (owner 2026-10-11, cube lag): decoding dozens of full-size pictures for stories
    ///   nobody has opened yet ate the frames of the turn. The viewer's own lookahead decodes the
    ///   next ones when they are actually near.
    public static func prefetchFirsts(_ firsts: [Item], mediaDepth: Int = 2, decode: Bool = true) {
        guard !firsts.isEmpty else { return }
        queue.async {
            noteLock.lock(); lastPassAt = Date(); noteLock.unlock()
            let cellular = Net.isExpensive
            var cellularVideos = 0
            var wholeLeading = 0
            var cellularPhotos = 0
            for (i, item) in firsts.enumerated() {
                warmImage(item.poster, poster: true, decode: decode)
                guard i < mediaDepth else { continue }
                guard item.isVideo else {
                    // ⛔ THE PHOTO A TAP OPENS ON MAY USE MOBILE DATA — owner 2026-11-29, hours
                    // later every story opened on a spinner. Photos were Wi-Fi only here while a
                    // person's first VIDEO already came down on mobile data, so on cellular no
                    // photo story was ever ready. A person's first story, ten people at most
                    // (a few hundred KB each); Low Data Mode still refuses.
                    let mobile = item.leading && cellularPhotos < Self.cellularLeadingPhotos
                    if mobile { cellularPhotos += 1 }
                    warmImage(item.media, poster: false, decode: decode, allowsCellular: mobile)
                    continue
                }
                if Net.isConstrained { continue }
                // ⛔ THE FIRST PEOPLE'S OPENING CLIP COMES DOWN WHOLE — owner 2026-10-14, third day of
                // "the next person's video starts late", with the reference app beside it starting
                // within a frame of the landing. Only a prefix ever came down ahead, and the whole
                // file only once the person before was already playing (`warmWhole`), so a swipe
                // after a second or two always landed on the stream (~1.5s to start, measured
                // 2026-10-13) instead of a local file (8-300ms). The reference app downloads statuses
                // in full before they are opened. Capped: 8 people on Wi-Fi, 3 on mobile data.
                // 2026-11-26: the first rings also get their sharp opening frame saved (see
                // `warmFirstFrame`); only the first few, it is a decode per clip.
                let frame0 = i < frameLookahead
                if item.leading, wholeLeading < (cellular ? Self.cellularWholeLeading : Self.wifiWholeLeading) {
                    wholeLeading += 1
                    startWhole(item.media, window: false, frame0: frame0)
                    continue
                }
                // Wi-Fi: every one, but only a person's first story gets the full opening; the ones
                // behind it keep the old 512KB, or twenty people x three is ~90MB per arrival.
                // A measured prefix (2026-11-26) is used for both; unmeasured keeps those two numbers.
                if !cellular {
                    // A person's first story keeps the full opening (1d1e655f7; review 2026-11-26).
                    let bytes = item.leading ? StoryVideoStream.leadPrefix(recorded: item.prefix)
                                             : StoryVideoStream.prefix(recorded: item.prefix, fallback: Self.trailingPrefix)
                    warmVideo(item.media, prefixBytes: bytes, frame0: frame0)
                    continue
                }
                let bytes = item.leading ? StoryVideoStream.leadPrefix(recorded: item.prefix)
                                         : StoryVideoStream.prefix(recorded: item.prefix)
                let slots = bytes <= Self.smallPrefix ? 1 : 2
                guard item.leading, cellularVideos + slots <= cellularLeadingVideos else { continue }
                cellularVideos += slots
                warmVideo(item.media, allowsCellular: true, prefixBytes: bytes, frame0: frame0)
            }
        }
    }

    // MARK: Hold on the ring

    /// ⛔ HOLD THE OPEN ON THE RING — 2026-11-26, owner: "superfast stories" (plan C). The reference
    /// app does not open a story onto a spinner: the ring shows progress until the opening picture
    /// and the first second of the clip are on the phone. True when this story is NOT ready yet and
    /// a short hold is worth it: a video, a usable connection, and either its picture (the saved
    /// sharp frame or the poster) or its opening bytes (whole file or measured prefix) missing.
    /// Photos, Low Data Mode and anything already local open at once, as before. File checks only.
    /// OFF for now (review 2026-11-26): a dead network held every tap 4 s, a local clip without its
    /// picture still held, old stories waited for 1.5MB, and a sheet opened over the ring could get
    /// the viewer presented under it. Turn on once those are fixed and reviewed.
    public static let ringHoldEnabled = false

    public static func needsOpenHold(media: String, poster: String?, isVideo: Bool, prefix: Int64) -> Bool {
        guard ringHoldEnabled else { return false }
        guard isVideo, !media.isEmpty, let url = URL(string: media) else { return false }
        if Net.isConstrained { return false }
        let picture = StoryVideoFrames.hasSavedOpening(url) || isWarm(poster)
        let bytes = CacheManager.cachedFileIfUsable(for: url) != nil
            || StoryVideoStream.holdsOpening(url, bytes: StoryVideoStream.prefix(recorded: prefix))
        return !(picture && bytes)
    }

    /// Start (or move to the front) what the held open waits for: the poster and the opening bytes,
    /// at normal priority and on any connection, since the person has asked for this story.
    public static func warmForOpen(media: String, poster: String?, prefix: Int64) {
        guard !media.isEmpty, let url = URL(string: media) else { return }
        queue.async {
            warmImage(poster, poster: true)
            warmVideo(media, allowsCellular: true, prefixBytes: StoryVideoStream.leadPrefix(recorded: prefix),
                      urgent: true, frame0: true)
            StoryVideoStream.expedite(url, onlyIfFlowing: false)
        }
    }

    /// True once this photo's bytes are where `ImageLoader` looks for them.
    public static func isWarm(_ urlString: String?) -> Bool {
        guard let urlString, let url = URL(string: urlString) else { return false }
        return FileManager.default.fileExists(atPath: StoryDiskCache.path(url).path)
    }

    /// Videos go through the same `CacheManager` the player uses, so a prefetched clip and a clip you
    /// waited for are the same file in the same place. It already skips a download when the file is
    /// there and already throws away a truncated one, so there is nothing to re-implement.
    /// ONE instance, held for the life of the app, because this one hands out its task for
    /// `cancelStaleWindow` to cancel later.
    ///
    /// ⚠️ THIS IS NO LONGER A PROHIBITION ON `CacheManager()` MADE ON THE SPOT, and the comment that
    /// said it was outlived the reason. The download used to belong to the instance, so one going
    /// out of scope took the transfer with it. It belongs to `VideoDownloads` now — a process-wide
    /// registry with no `self` anywhere in the completion — so a throwaway instance is perfectly
    /// safe, which is what `StoryItemVideoView.ensureContent` relies on.
    private static let videoCache = CacheManager()

    /// ⚠️ THE ROW'S FIRST CARDS STAY ON WI-FI FOR VIDEO, and that is the line between the two bets.
    /// The window above guesses about a story you are two taps from inside a viewer you have already
    /// opened. This one guesses about people whose ring you have not touched at all, several of whom
    /// you will scroll straight past — so its posters keep cellular (a few KB, and they are what the
    /// card draws) and its clips do not.
    ///
    /// ⚠️ CONSTRAINED IS NOT THE SAME AS EXPENSIVE, and only one of them was ever set.
    ///
    /// `allowsConstrainedNetworkAccess = false` refuses LOW DATA MODE. That is a switch almost
    /// nobody has turned on. `allowsExpensiveNetworkAccess = false` is the one that refuses CELLULAR,
    /// which is the connection this file's own comment is worried about ("the expensive mobile data a
    /// lot of this app's users are on"). So the guard read as if it stood down on mobile data and in
    /// practice stood down on nothing: sixteen megabytes of speculative video went out over the data
    /// plan of anybody who was not in Low Data Mode.
    ///
    /// The split below is deliberate rather than a blanket refusal. Standing everything down on
    /// cellular would put the whole app back to opening every story on grey for the majority of its
    /// users, which is the problem the prefetcher exists to solve. A POSTER is a few KB and it is
    /// what the card and the opening frame draw, so it is worth cellular. The MEDIA is megabytes for
    /// something nobody has asked to watch, so it is not.
    /// `allowsCellular`: only the viewer's own next-clip window sets this. `window`: whether this
    /// download belongs to that window, and may therefore be cancelled when the window moves past it.
    private static func warmVideo(_ urlString: String?, allowsCellular: Bool = false,
                                  window: Bool = false, prefixBytes: Int64? = nil, urgent: Bool = false,
                                  frame0: Bool = false) {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else { return }
        // Claim and epoch in ONE lock, as `startWhole` does: a prefix that outlives a `cancelAll`
        // (a viewer close does not stop it) must not touch a newer warm's rows for the same clip.
        guard let started = claimWithEpoch(urlString) else {
            // Already being fetched — usually by the chat list's arrival download, at background
            // priority behind everybody else's. The very next story's gets moved to the front.
            if urgent { StoryVideoStream.expedite(url) }
            // Its opening may already be here from that warm: save the sharp frame now (review of
            // ba21a13fb), since that warm may not have asked for one.
            if frame0, StoryVideoStream.holdsOpening(url, bytes: StoryVideoStream.minPrefix) { warmFirstFrame(urlString) }
            return
        }
        // ⚠️ A PREFIX, NOT THE WHOLE CLIP — and this is the largest single saving available in the
        // app. A story video is capped at 23MB and this warms up to three of them ahead, for stories
        // nobody has asked to watch; the reference app fetches a few hundred KB per neighbour and
        // streams the rest when you arrive. Half a file was no use to us until there was a reader
        // that could play from one, which is what `StoryVideoStream` is.
        //
        // Off by default with the reader, so the full-file path below is what runs until it is on.
        if StoryVideoStream.enabled {
            StoryVideoStream.warmPrefix(
                url,
                bytes: prefixBytes ?? StoryVideoStream.defaultPrefix,
                allowsCellular: allowsCellular,
                urgent: urgent,
                onTask: { task in
                    lock.lock(); if epoch == started { running[urlString] = (task, window) }; lock.unlock()
                },
                // ⚠️ AND IT IS TAKEN OUT AGAIN. The full-download path below removes its entry in its
                // completion; the prefix path had no completion, so every warmed neighbour left a
                // row in `running` for the life of the process — and a later window-cancel would
                // call `cancel()` on a task that finished minutes ago.
                onFinish: {
                    lock.lock()
                    if epoch == started {
                        running.removeValue(forKey: urlString)
                        inFlight.remove(urlString)
                    }
                    lock.unlock()
                    noteWarm(urlString, StoryVideoStream.holdsOpening(url, bytes: StoryVideoStream.minPrefix)
                                        ? "prefix-ok" : "prefix-short")
                    if frame0 { warmFirstFrame(urlString) }
                })
            return
        }
    }

    /// ⛔ HOW MANY CLIPS AHEAD GET THEIR OPENING FRAME SAVED — 2026-11-26, owner: "superfast
    /// stories". The reference app's lookahead is three items, and so is this.
    private static let frameLookahead = 3

    /// SAVE THIS CLIP'S SHARP OPENING FRAME TO DISK, so the viewer opens on it instead of the blur
    /// (`StoryItemVideoView.resolveCover` reads it first). Runs once the clip's opening bytes are on
    /// the phone, so the decode reads the disk and never the network. Skipped in Low Power Mode and
    /// when the frame is already saved; at most two decodes at a time (`StoryVideoFrames`).
    private static func warmFirstFrame(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        // Already saved (an earlier session): decode it into memory off the main thread, so the
        // item view finds it there (review of ba21a13fb).
        if StoryVideoFrames.hasSavedOpening(url) {
            Task { @MainActor in StoryVideoFrames.loadSavedOpening(url) }
            return
        }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled,
              CacheManager.cachedFileIfUsable(for: url) != nil
                || StoryVideoStream.holdsOpening(url, bytes: StoryVideoStream.minPrefix) else { return }
        Task { @MainActor in StoryVideoFrames.warmOpening(url) }
    }

    /// `poster` is the few-KB cover, and it keeps cellular. Everything else is the story itself and
    /// stands down. See the note on `warmVideo` for why the two are not treated the same.
    /// `allowsCellular`: a story photo (not a poster) that may still use mobile data, see
    /// `prefetchFirsts`.
    private static func warmImage(_ urlString: String?, poster: Bool, decode: Bool = true,
                                  allowsCellular: Bool = false) {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else { return }
        // ⚠️ BYTES ON DISK WERE TREATED AS "DONE" AND THEY ARE NOT DONE — this early return is what
        // made the flash survive every previous fix, and it is worst in the exact case he reported.
        //
        // `isWarm` asks the FILE SYSTEM. Relaunch the app and every byte is still there, so this
        // returned immediately and nothing was warmed at all; meanwhile the decoded-pixel cache,
        // which is the only store the arrival path can read without hopping, was empty because it
        // does not survive a launch. Bytes warm, pixels cold, and the lookahead reporting success.
        //
        // So a warm disk now means "skip the download", never "skip the decode". The decode is
        // cheap, off the main thread, and it is the half that actually removes the wait.
        if isWarm(urlString) {
            if decode { Task.detached(priority: .utility) { await StoryMemoryCache.warm(url) } }
            return
        }
        guard claim(urlString) else { return }

        var request = URLRequest(url: url)
        // This is speculative work for something the person has not asked to see yet, so it stands
        // down on a metered or Low Data Mode connection. The story still plays; it just loads when
        // you reach it, which is where we were before.
        request.allowsConstrainedNetworkAccess = false
        request.allowsExpensiveNetworkAccess = poster || allowsCellular
        request.networkServiceType = .background

        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { release(urlString) }
            // ⛔ ONLY A 2xx BODY IS A PICTURE (2026-11-29). Any answer used to be written to the disk
            // cache, so an error page (403, 404, 5xx) sat there as "this story's photo": `isWarm`
            // said done for good, nothing ever fetched it again, and the open found bytes that
            // would not decode and went to the network after all.
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data, !data.isEmpty, (200..<300).contains(code) else {
                if !poster {
                    let why: String
                    if let e = error as? URLError { why = "err\(e.code.rawValue)" }
                    else if error != nil { why = "err" }
                    else { why = "http\(code)" }
                    noteWarm(urlString, why)
                }
                return
            }
            if !poster { noteWarm(urlString, "ok") }
            // `.atomic`, so a download cut off half way leaves no file rather than a truncated one
            // that a player would choke on.
            StoryDiskCache.store(data, for: url)
            // Photos are also read straight out of URLCache on the instant path, so seed that too.
            // A video is played from the file and never asks URLCache, so it does not need this.
            if let response, data.count < 12 * 1024 * 1024 {
                URLCache.shared.storeCachedResponse(.init(response: response, data: data),
                                                    for: .init(url: url))
            }
            // ⚠️ AND THEN THE DECODE, WHICH IS THE HALF THAT WAS MISSING. Everything above this line
            // stores BYTES. The arrival path can only avoid a hop by finding PIXELS, so a lookahead
            // that stops at bytes leaves the decode to be paid at the one moment that cannot afford
            // it — and that decode of a full-screen JPEG is the forty to ninety milliseconds he
            // reported as a black screen.
            //
            // The reference app's preloader does not stop at bytes either: for a video it goes as
            // far as generating and caching the clip's first frame as a picture before the story is
            // reached (`CachedVideoFirstFrameRepresentation`, fetched for every item in its
            // lookahead window). This is the same intent for a photo.
            //
            // Off the main thread, and the cache is cost-limited, so three full-size photos held
            // ahead evict themselves rather than grow.
            if decode {
                Task.detached(priority: .utility) {
                    _ = await StoryMemoryCache.prepare(data, for: url)
                }
            }
        }.resume()
    }

    /// One download per url at a time. Without this a fast tapper re-requests the same story three or
    /// four times over as the window slides forward, which is worse than not prefetching at all on
    /// exactly the weak connection where it matters most. Returns false if somebody already has it.
    private static func claim(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if inFlight.contains(key) { return false }
        inFlight.insert(key)
        return true
    }

    /// `claim`, plus the epoch it was made in, read under the same lock.
    private static func claimWithEpoch(_ key: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if inFlight.contains(key) { return nil }
        inFlight.insert(key)
        return epoch
    }

    private static func release(_ key: String) {
        lock.lock(); inFlight.remove(key); lock.unlock()
    }
}
