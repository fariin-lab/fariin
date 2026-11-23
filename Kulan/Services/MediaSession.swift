import Foundation

// The URLSession chat MEDIA is fetched through.
//
// `URLSession.shared` cannot be configured, and its default is to fail a request the instant the
// radio has nothing: in a lift, on a train, or on the 2G edge of a cell, a photo download returns
// "not connected" immediately and the bubble goes to its failed state while the signal is two
// seconds from coming back. `waitsForConnectivity` inverts that. The task parks until the system
// says a path exists, then runs, so the user sees a photo that is still loading rather than one
// that gave up.
//
// NOT used for API calls (auth, Giphy search, link previews). Those SHOULD fail fast: a request
// that silently parks for an hour is worse than an error the caller can retry or ignore.
enum MediaSession {
    static let shared: URLSession = {
        let c = URLSessionConfiguration.default
        // Park instead of failing when there is no path to the network.
        c.waitsForConnectivity = true
        // Per-request stall limit. Generous, because 2G is slow, not broken.
        c.timeoutIntervalForRequest = 60
        // Total lifetime of one download INCLUDING the connectivity wait. The system default is
        // seven days, which for a foreground photo is indistinguishable from a hang; an hour is
        // long enough to survive a tunnel or a flight and short enough to eventually surface.
        c.timeoutIntervalForResource = 3600
        // Our own DiskImageCache/VideoCache/AudioCache own media caching, and these payloads are
        // ENCRYPTED blobs. Letting URLCache keep a second copy wastes disk on bytes that are
        // useless without the key.
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Private profile photos (`fariin-photo://`) are fetched with the signed-in Storage SDK so the
        // storage rules decide who sees them. See `ProfilePhotoURLProtocol`.
        c.protocolClasses = [MediaHostGuard.self, ProfilePhotoURLProtocol.self] + (c.protocolClasses ?? [])
        return URLSession(configuration: c)
    }()
}

/// H-61: a message, link card or sticker could name any https address as its media, so opening a
/// chat made every reader's phone call that server, which logs their IP and when they read. Media
/// comes only from our own storage, our own site, the GIF provider, and hosts our server signed a
/// link for (`R2Media`). Anything else is answered here as refused, the way a hidden photo is, but
/// only once the remote flag `mediaHostGuard` is on; until then every host loads and the ones it
/// would refuse are logged (`MediaHostGuard`).
enum MediaHosts {
    /// Host suffixes that serve only our files. `googleusercontent.com` is Google's own photo host.
    private static let ours = ["fariin.com", "giphy.com", "r2.cloudflarestorage.com", "googleusercontent.com"]
    /// Google's storage hosts serve every project, so only our bucket's paths count.
    private static let bucket = "kulan-2ef85."
    nonisolated(unsafe) private static var signed: Set<String> = []
    private static let lock = NSLock()

    /// A host our server handed a signed link for.
    static func trust(_ url: URL) {
        guard let h = url.host?.lowercased() else { return }
        lock.lock(); signed.insert(h); lock.unlock()
    }

    static func allowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let h = url.host?.lowercased() else { return false }
        if ours.contains(where: { h == $0 || h.hasSuffix("." + $0) }) { return true }
        if h == "firebasestorage.googleapis.com" { return url.path.hasPrefix("/v0/b/" + bucket) }
        if h == "storage.googleapis.com" { return url.path.hasPrefix("/" + bucket) }
        // Virtual-host style: <bucket>.storage.googleapis.com, our bucket only.
        if h.hasSuffix(".storage.googleapis.com"), h.hasPrefix(bucket) { return true }
        lock.lock(); defer { lock.unlock() }
        return signed.contains(h)
    }
}

/// Answers any http(s) media request to a host `MediaHosts` does not allow with a 403 and no body,
/// before a byte leaves the phone. Registered on the media sessions; other schemes pass by.
/// LOG-ONLY until the remote flag `mediaHostGuard` is on: every host loads, and each host it would
/// have refused is written to the diagnostic log once per run.
final class MediaHostGuard: URLProtocol {
    nonisolated(unsafe) private static var logged: Set<String> = []
    private static let logLock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool {
        guard let u = request.url, let s = u.scheme?.lowercased(), s == "http" || s == "https" else { return false }
        guard !MediaHosts.allowed(u) else { return false }
        if ConfigClient.bool(ConfigClient.K.mediaHostGuard) { return true }
        let host = u.host?.lowercased() ?? "?"
        logLock.lock()
        let first = logged.count < 50 && logged.insert(host).inserted
        logLock.unlock()
        if first { DiagLog.add("MEDIAHOST# would block host=\(host)") }
        return false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let res = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: res, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
