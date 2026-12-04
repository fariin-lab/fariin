import Foundation
import UIKit

// ⛔ THE STICKER UPLOAD QUEUE — video stickers, owner 2026-12-01 (vsticker SPEC 7.1 StickerOutbox,
// 2.2, 2.4, R16, R36). Takes each made sticker from `.local` to `.done` in my server library:
//
//   1. SEAL ONCE: one random key (Keychain `stk.<id>`), the main file, the poster and the thumb each
//      with their own nonce, the private meta (mini, keywords, emojis) sealed too (R1). The sealed
//      parts are STAGED on disk with their nonces in the record, so a retry sends the very same
//      bytes (a create-only PUT that already landed then matches).
//   2. SIGN: `stkLibSign` checks the quota and hands back create-only PUT links (reused 12 min).
//   3. PUT each part to its link.
//   4. COMMIT: `stkLibCommit` with the nonces, the sealed meta and the key sealed to my own keypair.
//      If the server named the sticker differently from this phone, the sticker is renamed here.
//
// One sticker at a time, in the order they were made. A failure waits 2 / 8 / 30 / 120 / 600 s;
// after 5 tries (or at once on a full quota) the sticker is `.failed`: it still works on this phone
// and in chats (the send then uses the old per-message upload, R42) and shows "!" with Retry.
// Survives an app kill (the records are on disk; an "uploading" one goes back in line at launch).
// Nothing runs while no sticker host is named (StickerConfig) or nobody is signed in.
@MainActor
final class StickerOutbox {
    static let shared = StickerOutbox()
    private init() {}

    private static let backoff: [Double] = [2, 8, 30, 120, 600]
    private static let maxTries = 5
    private static let signReuse: Double = 12 * 60

    private var running = false
    private var wake: Task<Void, Never>?
    private var generation = 0

    /// Starts the queue if it is not running. Cheap; call it whenever something may have changed.
    func kick() {
        guard !running else { return }
        running = true
        let gen = generation
        Task { @MainActor in
            await self.drain(gen)
            if gen == self.generation { self.running = false }
        }
    }

    /// Sign-out: whatever runs stops at its next step (its writes check the generation).
    func reset() {
        generation += 1
        running = false
        wake?.cancel(); wake = nil
    }

    /// A sticker deleted while queued: its staged files go.
    func forget(_ id: String) {
        Self.removeStaged(id)
    }

    // MARK: The loop

    private func drain(_ gen: Int) async {
        while gen == generation {
            guard StickerFeatures.library, !ChatService.uid.isEmpty else { return }
            let now = Date().timeIntervalSince1970
            let lib = StickerLibrary.shared
            // Oldest made first (Favorites is newest first), then made stickers that only a set
            // holds (removed from Saved, kept in a set): they upload too, or each send of one would
            // wait for an upload that never starts.
            var order = StickerStore.shared.favorites.reversed().filter { $0.source == .mine }.map(\.stickerId)
            let inSaved = Set(order)
            order += StickerSets.shared.mineIds().filter { !inSaved.contains($0) }
            let waiting = order.compactMap { id -> StickerLibRecord? in
                guard let r = lib.record(for: id), r.upload == .local || r.upload == .uploading,
                      r.hold != true else { return nil }
                return r
            }
            guard !waiting.isEmpty else { return }
            guard let next = waiting.first(where: { ($0.nextTry ?? 0) <= now }) else {
                let soonest = waiting.compactMap(\.nextTry).min() ?? now + 2
                scheduleWake(after: max(1, soonest - now))
                return
            }
            await process(next.sid, gen: gen)
        }
    }

    private func scheduleWake(after seconds: Double) {
        wake?.cancel()
        wake = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.kick()
        }
    }

    private func process(_ id: String, gen: Int) async {
        let lib = StickerLibrary.shared
        guard let sticker = StickerStore.shared.mineSticker(id) else {
            // Gone from my stickers: nothing to upload.
            lib.update(id) { $0.upload = .failed; $0.lastReason = "gone" }
            return
        }
        lib.update(id) { $0.upload = .uploading }
        do {
            try await upload(sticker, gen: gen)
        } catch {
            guard gen == generation else { return }
            let reason = StickerService.reason(of: error)
            let final = reason.hasPrefix("quota-") || reason == "bad-file" || reason == "not-own"
            lib.update(id) { r in
                r.tries += 1
                r.lastReason = reason
                // A sign link that may have been spent goes; the staged bytes stay.
                if reason.hasPrefix("put-") { r.signedSid = nil; r.signedAt = nil; r.puts = nil; r.putHeaders = nil; r.keys = nil }
                if final || r.tries >= Self.maxTries {
                    r.upload = .failed
                    r.nextTry = nil
                } else {
                    r.upload = .local
                    r.nextTry = Date().timeIntervalSince1970 + Self.backoff[min(r.tries - 1, Self.backoff.count - 1)]
                }
            }
            DiagLog.add("STKLIB# fail tries=\(lib.record(for: id)?.tries ?? 0) reason=\(reason)")
        }
    }

    // MARK: One sticker

    private func upload(_ s: Sticker, gen: Int) async throws {
        let id = s.stickerId
        let lib = StickerLibrary.shared
        guard var r = lib.record(for: id) else { return }
        let kind: StickerKind = s.isVideo ? .video : .image

        // 1. Seal once (staged).
        if !r.staged || !Self.stagedComplete(id, kind: kind) || StickerSeal.key(sid: id) == nil {
            let key = StickerSeal.key(sid: id) ?? {
                let k = StickerSeal.newKey()
                StickerSeal.storeKey(k, sid: id)
                return k
            }()
            guard StickerSeal.key(sid: id) != nil else { throw StickerService.StickerServiceError(reason: "keychain") }
            let staged = try await Self.seal(s, kind: kind, key: key)
            guard gen == generation else { return }
            lib.update(id) { x in
                x.staged = true
                x.n = staged.n; x.npos = staged.npos; x.nthumb = staged.nthumb
                x.meta = staged.meta; x.nmeta = staged.nmeta; x.sha = staged.sha
                x.signedSid = nil; x.signedAt = nil; x.puts = nil; x.putHeaders = nil; x.keys = nil
            }
            r = lib.record(for: id) ?? r
        }
        guard let n = r.n, let nmeta = r.nmeta, let meta = r.meta, let sha = r.sha else {
            throw StickerService.StickerServiceError(reason: "bad-file")
        }
        let mainCipher = try Data(contentsOf: Self.stagedFile(id, "m"))
        var posterCipher: Data?
        var thumbCipher: Data?
        if kind == .video {
            posterCipher = try Data(contentsOf: Self.stagedFile(id, "p"))
            thumbCipher = try? Data(contentsOf: Self.stagedFile(id, "t"))
        }

        // 2. Sign (reused while fresh).
        let now = Date().timeIntervalSince1970
        var sid = r.signedSid, puts = r.puts, putHeaders = r.putHeaders ?? [:], keys = r.keys
        if sid == nil || puts == nil || r.putHeaders == nil || keys == nil || now - (r.signedAt ?? 0) > Self.signReuse {
            let signed = try await StickerService.libSign(kind: kind, mainBytes: mainCipher.count,
                                                          posterBytes: posterCipher?.count,
                                                          thumbBytes: thumbCipher?.count,
                                                          origin: s.originValue ?? .legacy,
                                                          sourceSid: s.sourceSid, clientSid: id)
            guard gen == generation else { return }
            sid = signed.sid
            puts = signed.puts.mapValues(\.absoluteString)
            putHeaders = signed.headers
            keys = signed.keys
            let fixedPuts = puts, fixedHeaders = putHeaders, fixedKeys = keys
            lib.update(id) { x in
                x.signedSid = signed.sid; x.signedAt = now; x.puts = fixedPuts; x.putHeaders = fixedHeaders; x.keys = fixedKeys
            }
        }
        guard let sid, let puts, let keys, let mainPut = puts["m"].flatMap(URL.init(string:)),
              let mainKey = keys["m"] else { throw StickerService.StickerServiceError(reason: "bad-reply") }

        // 3. PUT the parts.
        try await StickerService.put(mainCipher, to: mainPut, headers: putHeaders["m"] ?? [:])
        if let posterCipher {
            guard let u = puts["p"].flatMap(URL.init(string:)) else { throw StickerService.StickerServiceError(reason: "bad-reply") }
            try await StickerService.put(posterCipher, to: u, headers: putHeaders["p"] ?? [:])
        }
        if let thumbCipher, let u = puts["t"].flatMap(URL.init(string:)) {
            try await StickerService.put(thumbCipher, to: u, headers: putHeaders["t"] ?? [:])
        }
        guard gen == generation else { return }

        // 4. Commit, with the key sealed to my own keypair (a new phone opens it with the identity key).
        guard let key = StickerSeal.key(sid: id), let wrapped = await Crypto.shared.sealKeyToSelf(key) else {
            throw StickerService.StickerServiceError(reason: "keys")
        }
        try await StickerService.libCommit(.init(
            sid: sid, kind: kind, sha: sha, durMs: kind == .video ? s.durMs : nil, emoji0: s.emoji,
            meta: meta, n: n, npos: kind == .video ? r.npos : nil, nthumb: thumbCipher != nil ? r.nthumb : nil,
            nmeta: nmeta, wrappedKey: wrapped, origin: s.originValue ?? .legacy, sourceSid: s.sourceSid))
        guard gen == generation else { return }
        let files = StickerLibFiles(main: mainKey, poster: kind == .video ? keys["p"] : nil,
                                    thumb: thumbCipher != nil ? keys["t"] : nil, n: n,
                                    npos: kind == .video ? r.npos : nil,
                                    nthumb: thumbCipher != nil ? r.nthumb : nil, nmeta: nmeta)
        lib.update(id) { x in
            x.lib = files; x.wrappedKey = wrapped; x.upload = .done
            x.tries = 0; x.nextTry = nil; x.lastReason = nil
            x.signedSid = nil; x.signedAt = nil; x.puts = nil; x.putHeaders = nil; x.keys = nil; x.staged = false
        }
        Self.removeStaged(id)
        if var updated = StickerStore.shared.favorites.first(where: { $0.id == s.id }), updated.sha != sha {
            updated.sha = sha
            StickerStore.shared.update(updated)
        }
        if sid != id { lib.rename(id, to: sid) }
        DiagLog.add("STKLIB# done kind=\(kind.rawValue) bytes=\(mainCipher.count)")
    }

    // MARK: Sealing + staging

    private struct Staged: Sendable { let n: String; let npos: String?; let nthumb: String?; let meta: String; let nmeta: String; let sha: String }

    /// Reads the plain files, seals each under `key`, writes the ciphertexts to the staging folder.
    /// Off the main thread (an MP4 is up to 400 KB; reading and sealing it is quick but not free).
    nonisolated private static func seal(_ s: Sticker, kind: StickerKind, key: [UInt8]) async throws -> Staged {
        let id = s.stickerId
        let meta = StickerSeal.Meta(mini: s.mini, keywords: s.keywords, emojis: s.emojis)
        return try await Task.detached(priority: .utility) { () throws -> Staged in
            let mainURL = kind == .video ? StickerStore.mp4File(id) : StickerStore.pngFile(id)
            let main = try Data(contentsOf: mainURL)
            let cap = kind == .video ? VideoStickerSpec.maxBytes : VideoStickerSpec.maxImageBytes
            guard !main.isEmpty, main.count <= cap else { throw StickerService.StickerServiceError(reason: "too-big") }
            guard let m = StickerSeal.seal(main, key: key),
                  let sm = StickerSeal.sealMeta(meta, key: key) else { throw StickerService.StickerServiceError(reason: "seal") }
            try FileManager.default.createDirectory(at: Self.stagingDir, withIntermediateDirectories: true)
            try m.cipher.write(to: Self.stagedFile(id, "m"), options: .atomic)
            var npos: String?, nthumb: String?
            if kind == .video {
                let poster = try Data(contentsOf: StickerStore.posterFile(id))
                guard poster.count <= VideoStickerSpec.maxPosterBytes, let p = StickerSeal.seal(poster, key: key) else {
                    throw StickerService.StickerServiceError(reason: "too-big")
                }
                try p.cipher.write(to: Self.stagedFile(id, "p"), options: .atomic)
                npos = p.nonce
                if let thumb = try? Data(contentsOf: StickerStore.thumbFile(id)),
                   thumb.count <= VideoStickerSpec.maxThumbBytes, let t = StickerSeal.seal(thumb, key: key) {
                    try t.cipher.write(to: Self.stagedFile(id, "t"), options: .atomic)
                    nthumb = t.nonce
                }
            }
            return Staged(n: m.nonce, npos: npos, nthumb: nthumb, meta: sm.b64, nmeta: sm.nonce,
                          sha: StickerService.sha256Hex(main))
        }.value
    }

    nonisolated static var stagingDir: URL { StickerStore.rootDir.appendingPathComponent("outbox", isDirectory: true) }
    nonisolated static func stagedFile(_ id: String, _ part: String) -> URL {
        stagingDir.appendingPathComponent("\(id).\(part)")
    }
    nonisolated static func stagedComplete(_ id: String, kind: StickerKind) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedFile(id, "m").path) else { return false }
        return kind == .image || fm.fileExists(atPath: stagedFile(id, "p").path)
    }
    nonisolated static func removeStaged(_ id: String) {
        for part in ["m", "p", "t"] { try? FileManager.default.removeItem(at: stagedFile(id, part)) }
    }
}
