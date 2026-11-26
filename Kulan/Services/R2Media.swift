import Foundation
import FirebaseFunctions
import CryptoKit   // checks a file already at the upload path is ours (H-25)

/// Chat media on Cloudflare R2 (agreed iOS + Android 2026-11-12; server `mediaSign`).
///
/// A media url field that starts with "r2:" names an object in the private bucket:
/// "r2:chat/{cid}/{file}". It is never fetched as it is: `downloadURL` asks the server for a short
/// presigned link first. New uploads go to R2 only while config/features.r2Media is on; until then
/// everything stays on Firebase Storage, and r2: links (from the other app) are still read.
///
/// Link previews and wallpapers stay on Storage (their rules want https links).
/// Deleting: the author's own delete-for-everyone removes R2 files through `delete` (server checks
/// the author). TODO: the server's cursor delete and sweeps do not remove R2 objects yet.
enum R2Media {
    static var uploadsOn: Bool { RemoteFeatures.value("r2Media", default: false) }

    static func isRef(_ s: String?) -> Bool { s?.hasPrefix("r2:") == true }

    /// Storage path → whether a new upload to it goes to R2 now. GROUPS AND CHANNELS ONLY (owner
    /// 2026-11-12): a 1:1 chat's media is end-to-end encrypted and only held until it is delivered
    /// (30 days at most), so it stays on Storage. A 1:1 cid is "<uidA>_<uidB>"; a group or channel
    /// id has no "_".
    static func takes(path: String) -> Bool {
        guard uploadsOn, path.hasPrefix("chat/"), !path.hasSuffix("-lp.enc") else { return false }
        let cid = path.split(separator: "/").dropFirst().first.map(String.init) ?? ""
        return !cid.isEmpty && !cid.contains("_")
    }

    enum Failure: LocalizedError {
        case badReply
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .badReply: return "The media server gave no link."
            case .http(let code): return "Media upload failed (\(code))."
            }
        }
    }

    /// A presigned link, `expires` when the server says its signature dies.
    struct Signed { let url: URL; let expires: Date }

    /// Presigned GET links last 15 minutes on the server (`expiresIn`); reused here until 5 minutes
    /// before that (2026-11-26 audit A47: kept for 12 of 15, a link could be handed out with 3
    /// minutes left and die in a parked request).
    private actor Links {
        var map: [String: Signed] = [:]
        func get(_ key: String) -> Signed? {
            guard let s = map[key], s.expires.timeIntervalSinceNow > 5 * 60 else { map[key] = nil; return nil }
            return s
        }
        func put(_ key: String, _ signed: Signed) {
            if map.count > 500 { map.removeAll() }
            map[key] = signed
        }
        func remove(_ key: String) { map[key] = nil }
    }
    private static let links = Links()

    /// Drops the cached link for an "r2:" reference (2026-11-26 audit A44/A47): a 403 on it almost
    /// always means its signature ran out, so the next fetch signs a fresh one.
    static func forget(_ ref: String) async {
        guard isRef(ref) else { return }
        await links.remove(String(ref.dropFirst(3)))
    }

    private static var callable: HTTPSCallable {
        Functions.functions(region: "me-central1").httpsCallable("mediaSign")
    }

    /// A fetchable https link for an "r2:" reference. `via` = the chat and message that show it,
    /// for a file kept under another chat (a forward): the server then checks that message.
    static func downloadURL(_ ref: String, via: (cid: String, mid: String)? = nil) async throws -> URL {
        try await signedLink(ref, via: via).url
    }

    /// `downloadURL` with the link's real end (2026-11-26 audit A46): a download keeps it so a
    /// resume knows whether the link inside its resume data still works.
    static func signedLink(_ ref: String, via: (cid: String, mid: String)? = nil) async throws -> Signed {
        let key = String(ref.dropFirst(3))
        if let s = await links.get(key) { return s }
        let asked = Date()
        var args: [String: Any] = ["op": "get", "key": key]
        if let via, !via.cid.isEmpty, !via.mid.isEmpty, !key.hasPrefix("chat/\(via.cid)/") {
            args["via"] = ["cid": via.cid, "mid": via.mid]
        }
        let res = try await callable.call(args)
        guard let d = res.data as? [String: Any], let s = d["url"] as? String, let u = URL(string: s) else {
            throw Failure.badReply
        }
        MediaHosts.trust(u)   // H-61: a host our server signed for
        // Counted from when it was asked, so the end is never later than the server's.
        let life = (d["expiresIn"] as? NSNumber)?.doubleValue ?? 15 * 60
        let signed = Signed(url: u, expires: asked.addingTimeInterval(life))
        await links.put(key, signed)
        return signed
    }

    /// Any media url field → a fetchable URL (https as it is; r2: through the server).
    static func fetchable(_ s: String, via: (cid: String, mid: String)? = nil) async throws -> URL {
        if isRef(s) { return try await downloadURL(s, via: via) }
        guard let u = URL(string: s) else { throw Failure.badReply }
        return u
    }

    /// Removes one "r2:" file; the server allows only the message's author.
    static func delete(_ ref: String) async throws {
        _ = try await callable.call(["op": "delete", "key": String(ref.dropFirst(3))])
    }

    /// Uploads the (already encrypted) bytes to `path` and returns the "r2:" reference to store.
    static func upload(_ bytes: Data, path: String, contentType: String,
                       progressId: String? = nil) async throws -> String {
        let res: HTTPSCallableResult
        do {
            res = try await callable.call(["op": "put", "key": path, "size": bytes.count,
                                           "contentType": contentType])
        } catch let e as NSError where e.domain == FunctionsErrorDomain
                    && e.code == FunctionsErrorCode.alreadyExists.rawValue {
            // A retry whose first try landed (create-only, like Storage's same-bytes retry). Only
            // when the file there is these very bytes (bug hunt H-25): another member could have put
            // their own file at this path first, and it would then play under my name.
            guard try await storedBytesMatch(bytes, path: path) else { throw Failure.http(409) }
            return "r2:" + path
        }
        guard let d = res.data as? [String: Any], let s = d["url"] as? String, let u = URL(string: s) else {
            throw Failure.badReply
        }
        try Task.checkCancellation()   // cancelled while the link was signed: no bytes go
        var req = URLRequest(url: u)
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.upload(for: req, from: bytes,
                                                               delegate: progressId.map(ProgressRelay.init))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw Failure.http(code) }
        return "r2:" + path
    }
}

extension MediaSession {
    /// L-6, L-7: the bytes behind a stored media field through the media session: an https link as
    /// it is, an "r2:" one through a short signed link first (a raw "r2:" fetch always failed).
    ///
    /// ⛔ THE STATUS IS CHECKED (2026-11-26 audit A44). URLSession calls any HTTP answer a success,
    /// so an R2 403/404/5xx error page (or MediaHostGuard's empty 403) came back as the file: in a
    /// group, stored in the clear, it was forwarded as "the document" and a voice note's share cached
    /// it for every later play. Anything but a 2xx with bytes throws now, and callers fall into their
    /// existing unavailable branches. An r2 403 is first taken as an expired link: signed again, once.
    static func fieldData(_ s: String, via: (cid: String, mid: String)? = nil) async throws -> Data {
        do {
            return try await fieldDataOnce(s, via: via)
        } catch R2Media.Failure.http(let code) where code == 403 && R2Media.isRef(s) {
            await R2Media.forget(s)
            return try await fieldDataOnce(s, via: via)
        }
    }

    private static func fieldDataOnce(_ s: String, via: (cid: String, mid: String)?) async throws -> Data {
        let url = try await R2Media.fetchable(s, via: via)
        let (data, response) = try await shared.data(from: url)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code), !data.isEmpty else { throw R2Media.Failure.http(code) }
        return data
    }
}

extension R2Media {
    /// The file already at `path` is exactly `bytes` (same length and SHA-256).
    fileprivate static func storedBytesMatch(_ bytes: Data, path: String) async throws -> Bool {
        let link = try await downloadURL("r2:" + path)
        // 2026-11-26 (audit A48): the size first, from one byte. This downloaded the whole file
        // there (up to 102 MB) to compare it, on every try, even when it was a stranger's file of
        // another length. A store that ignores the range sends the whole file: compare that one.
        var probe = URLRequest(url: link)
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (head, headResponse) = try await URLSession.shared.data(for: probe)
        let http = headResponse as? HTTPURLResponse
        let headCode = http?.statusCode ?? 0
        if headCode == 200 {
            return head.count == bytes.count && SHA256.hash(data: head) == SHA256.hash(data: bytes)
        }
        guard headCode == 206 else { throw Failure.http(headCode) }
        if let total = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }),
           total != bytes.count {
            return false
        }
        let (data, response) = try await URLSession.shared.data(from: link)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw Failure.http(code) }
        return data.count == bytes.count && SHA256.hash(data: data) == SHA256.hash(data: bytes)
    }
}

/// Sends an R2 upload's bytes-sent to the bubble's ring (`UploadProgress`), like the Storage path.
private final class ProgressRelay: NSObject, URLSessionTaskDelegate {
    let id: String
    init(_ id: String) { self.id = id }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let f = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        let id = id
        Task { @MainActor in UploadProgress.shared.report(id, f) }
    }
}
