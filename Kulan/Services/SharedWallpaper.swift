import Foundation
import UIKit
import FirebaseStorage
import FirebaseFunctions

/// FARIIN PLUS `sharedWallpaper`: ONE WALLPAPER BOTH PEOPLE IN A ONE-TO-ONE CHAT SEE (owner 2026-11-19).
///
/// The chat's conversation carries `sharedWallpaper` = { w, by, at, n?, k?, kn? }. Only the server
/// writes it (functions-admin `plusSharedWallpaper`; firestore.rules lists it server-only), and only
/// for an account allowed to see Plus with the feature on. Both members read it with the chat.
///
/// `w` is `ChatWallpaper.stored` for a theme, colour, built-in or animated wallpaper (the same id
/// means the same picture on both phones), or "e:wp<13-digit ms>" for a photo.
///
/// ⛔ A PHOTO STAYS END-TO-END ENCRYPTED. A one-to-one chat's photos are sealed on the phone and the
/// server only ever holds sealed bytes, so the wallpaper photo goes the same way: sealed with a fresh
/// file key by `Crypto.encryptBytes(cid, ...)` exactly as a chat photo, the key wrapped for the chat
/// (n/k/kn, the photo's `EncMeta`), and only the sealed bytes uploaded to chat/<cid>/wp<ms>.enc,
/// the chat's own media folder that only its two members may read. Each phone fetches it once and
/// opens it with the chat's keys (`WallpaperStore`). The server checks the shape and that the file
/// is there; it never sees the picture or the key.
///
/// The receiving side may be anyone, Plus or not, and never sees anything of Plus: only the small
/// note "<Name> set a wallpaper for both of you" with "Use My Own Wallpaper".
struct PairWallpaper: Hashable {
    let w: String
    let by: String
    let at: Int64
    let n: String
    let k: String
    let kn: String

    init?(_ raw: Any?) {
        guard let d = raw as? [String: Any], let w = d["w"] as? String, !w.isEmpty, w.count <= 64,
              let by = d["by"] as? String, !by.isEmpty else { return nil }
        self.w = w
        self.by = by
        self.at = (d["at"] as? NSNumber)?.int64Value ?? 0
        self.n = d["n"] as? String ?? ""
        self.k = d["k"] as? String ?? ""
        self.kn = d["kn"] as? String ?? ""
        if w.hasPrefix("e:") {
            // Only the shape the server writes: "e:wp" + 13 digits, and the three seal fields.
            let file = w.dropFirst(2)
            guard file.count == 15, file.hasPrefix("wp"), file.dropFirst(2).allSatisfy({ $0.isASCII && $0.isNumber }),
                  !n.isEmpty, !k.isEmpty, !kn.isEmpty else { return nil }
        }
    }

    var isPhoto: Bool { w.hasPrefix("e:") }

    /// The sealed photo's envelope, the same as a chat photo's.
    var encMeta: EncMeta? { isPhoto ? EncMeta(v: 1, n: n, k: k, kn: kn) : nil }

    /// Where the sealed photo lives in Storage.
    func storagePath(_ cid: String) -> String? {
        isPhoto ? "chat/\(cid)/\(w.dropFirst(2)).enc" : nil
    }

    /// For keeping it on the phone between launches.
    var asDict: [String: Any] {
        var d: [String: Any] = ["w": w, "by": by, "at": NSNumber(value: at)]
        if isPhoto { d["n"] = n; d["k"] = k; d["kn"] = kn }
        return d
    }
}

enum SharedWallpaperService {
    /// A one-to-one chat with someone else ("<uidA>_<uidB>"): the only kind that can share one.
    static func isPairChat(_ cid: String) -> Bool {
        let parts = cid.split(separator: "_", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty && parts[0] != parts[1]
            && !OfficialChannel.isOfficial(cid)
    }

    private static var functions: Functions { Functions.functions(region: "me-central1") }

    /// Set it for both. A photo (`jpeg` given) is sealed for the chat and uploaded first.
    /// Returns what the chat now carries, as the server stored it.
    static func set(stored: String, jpeg: Data?, cid: String, me: String) async throws -> PairWallpaper {
        var payload: [String: Any] = ["cid": cid]
        var w = stored
        var seal: [String: String] = [:]
        if let jpeg {
            let (cipher, meta) = try await Crypto.shared.encryptBytes(cid, jpeg)
            let ms = Int64(Date().timeIntervalSince1970 * 1000)
            let name = "wp\(ms)"
            let ref = Storage.storage().reference().child("chat/\(cid)/\(name).enc")
            let md = StorageMetadata(); md.contentType = "application/octet-stream"
            _ = try await ref.putDataAsync(cipher, metadata: md)
            w = "e:" + name
            seal = ["n": meta.n, "k": meta.k, "kn": meta.kn]
            payload["enc"] = seal
        }
        payload["wallpaper"] = w
        let r = try await functions.httpsCallable("plusSharedWallpaper").call(payload)
        let at = ((r.data as? [String: Any])?["at"] as? NSNumber)?.int64Value
            ?? Int64(Date().timeIntervalSince1970 * 1000)
        var raw: [String: Any] = ["w": w, "by": me, "at": NSNumber(value: at)]
        for (key, value) in seal { raw[key] = value }
        guard let s = PairWallpaper(raw) else { throw CocoaError(.coderInvalidValue) }
        return s
    }

    /// Take it off for both. Only the person who set it; the server answers `removed: false` to
    /// anyone else and changes nothing.
    @discardableResult
    static func remove(cid: String) async throws -> Bool {
        let r = try await functions.httpsCallable("plusSharedWallpaper").call(["cid": cid, "remove": true])
        return ((r.data as? [String: Any])?["removed"] as? Bool) ?? false
    }

    /// Fetch the sealed photo through the Storage rules (members only) and open it with the
    /// chat's keys. nil when it cannot be read or opened.
    static func fetchPhoto(path: String, cid: String, meta: EncMeta) async -> Data? {
        guard let cipher = try? await Storage.storage().reference().child(path).data(maxSize: 16 * 1024 * 1024)
        else { return nil }
        return await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta)
    }
}
