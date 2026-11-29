import Foundation
import CryptoKit
import Sodium

/// CHUNKED VIDEO SEAL, FORMAT "encV 2" (fariin-plans/CHUNKED-VIDEO-ENCRYPTION-SPEC.md, the shared
/// contract with Android; choices it left open are in CHUNKED-VIDEO-ADDENDUM-1129.md).
///
/// A v1 clip is one secretbox with one MAC over the whole file, so nothing of it can be trusted (or
/// played) before the last byte. v2 seals 128 KiB pieces one by one with XChaCha20-Poly1305, each
/// with its own nonce and tag, so the player can open whichever piece it needs the moment it lands.
///
///     [header 16][chunk 0 ct + tag][chunk 1 ct + tag]...[chunk N-1 ct + tag]
///     header  = "FRV2" | 0x02 | 0x11 | 00 00 | u64be(P)
///     nonce_i = prefix(16 random) | u64be(i)
///     AAD_i   = header | u64be(i) | (i == N-1 ? 0x01 : 0x00)
///
/// OPENING goes through libsodium (`crypto_aead_xchacha20poly1305_ietf_decrypt`, the same call the
/// Android side uses). SEALING: the Swift wrapper only seals with a nonce it picks itself, and v2
/// needs ours, so a chunk is sealed the way libsodium builds XChaCha20-Poly1305 inside: subkey =
/// HChaCha20(key, nonce[0..<16]), then the IETF ChaCha20-Poly1305 AEAD (CryptoKit `ChaChaPoly`, RFC
/// 8439) with nonce 00000000 | nonce[16..<24]. Checked byte for byte against libsodium on the four
/// spec test vectors; and every sealed file is re-opened here through libsodium (first and last
/// chunk) before it may be sent, so a fault in this route can only ever fall back to v1.
enum EncV2 {
    static let chunkSize: Int64 = 131072       // C
    static let tagSize: Int64 = 16             // T
    static let headerSize: Int64 = 16          // H
    static let log2Chunk: UInt8 = 17
    static let version = 2
    /// Largest clip a v2 meta may claim (8 GiB); anything bigger is a bad or hostile meta.
    static let maxPlainSize: Int64 = 8 << 30
    private static let magic: [UInt8] = [0x46, 0x52, 0x56, 0x32]   // "FRV2"

    private static let sodium = Sodium()

    // MARK: - Layout (spec section 6)

    struct Layout: Equatable {
        /// Plaintext length P.
        let plainSize: Int64
        /// Chunk count N.
        let count: Int64
        /// Ciphertext file size S.
        var cipherSize: Int64 { EncV2.headerSize + plainSize + count * EncV2.tagSize }

        init?(plainSize p: Int64) {
            // A bound before any sum: P comes from a peer's enc map or a stored header, and
            // `p + C - 1` or `H + P + N*T` past Int64.max would trap.
            guard p > 0, p <= Int64.max / 4 else { return nil }
            plainSize = p
            count = (p + EncV2.chunkSize - 1) / EncV2.chunkSize
        }

        /// From the stored object's size: N = ceil((S-H)/(C+T)), P = S-H-N*T.
        init?(cipherSize s: Int64) {
            let body = s - EncV2.headerSize
            guard body > EncV2.tagSize else { return nil }
            let n = (body + EncV2.chunkSize + EncV2.tagSize - 1) / (EncV2.chunkSize + EncV2.tagSize)
            self.init(plainSize: body - n * EncV2.tagSize)
            guard count == n, cipherSize == s else { return nil }
        }

        func plainLen(_ i: Int64) -> Int64 {
            i < count - 1 ? EncV2.chunkSize : plainSize - (count - 1) * EncV2.chunkSize
        }
        func cipherOffset(_ i: Int64) -> Int64 { EncV2.headerSize + i * (EncV2.chunkSize + EncV2.tagSize) }
        func cipherRange(_ i: Int64) -> Range<Int64> {
            let o = cipherOffset(i)
            return o ..< o + plainLen(i) + EncV2.tagSize
        }
        func chunk(ofPlain x: Int64) -> Int64 { min(count - 1, max(0, x / EncV2.chunkSize)) }
        /// The chunk whose ciphertext holds byte `x` of the stored file (the header counts as chunk 0).
        func chunk(ofCipher x: Int64) -> Int64 {
            x < EncV2.headerSize ? 0 : min(count - 1, (x - EncV2.headerSize) / (EncV2.chunkSize + EncV2.tagSize))
        }
        /// Ciphertext bytes that hold plaintext [a, b).
        func cipherRange(plain a: Int64, _ b: Int64) -> Range<Int64> {
            let i0 = a / EncV2.chunkSize, i1 = (b - 1) / EncV2.chunkSize
            return cipherOffset(i0) ..< min(cipherSize, cipherOffset(i1) + EncV2.chunkSize + EncV2.tagSize)
        }
        var header: Data { EncV2.header(plainSize: plainSize) }
    }

    /// The layout a v2 `enc` promises, or nil when it is not a v2 meta this build can read.
    static func layout(_ meta: EncMeta) -> Layout? {
        guard meta.encV == version, (meta.cs ?? Int(chunkSize)) == Int(chunkSize),
              let ps = meta.ps, ps > 0, Int64(ps) <= EncV2.maxPlainSize else { return nil }
        return Layout(plainSize: Int64(ps))
    }

    /// The 16 random nonce bytes, out of `enc.n` (prefix | 00*8).
    static func prefix(_ meta: EncMeta) -> Bytes? {
        guard let n = Data(base64Encoded: meta.n), n.count == 24, n.suffix(8).allSatisfy({ $0 == 0 }) else { return nil }
        return Bytes(n.prefix(16))
    }

    // MARK: - Header, nonce, AAD

    static func header(plainSize p: Int64) -> Data {
        var d = Data(magic)
        d.append(contentsOf: [UInt8(version), log2Chunk, 0, 0])
        d.append(contentsOf: be64(UInt64(p)))
        return d
    }

    /// P out of a stored header, or nil for one this build does not know.
    static func plainSize(header d: Data) -> Int64? {
        guard d.count >= 16 else { return nil }
        let b = [UInt8](d.prefix(16))
        guard Array(b[0..<4]) == magic, b[4] == UInt8(version), b[5] == log2Chunk, b[6] == 0, b[7] == 0 else { return nil }
        var p: UInt64 = 0
        for i in 8..<16 { p = (p << 8) | UInt64(b[i]) }
        guard p > 0, p < UInt64(Int64.max / 2) else { return nil }
        return Int64(p)
    }

    private static func be64(_ x: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: x >> (56 - 8 * UInt64($0))) }
    }

    static func nonce(_ prefix: Bytes, _ i: Int64) -> Bytes { prefix + be64(UInt64(i)) }

    static func aad(_ header: Data, _ i: Int64, final: Bool) -> Bytes {
        Bytes(header) + be64(UInt64(i)) + [final ? 1 : 0]
    }

    // MARK: - One chunk

    /// Opens chunk `i` (ciphertext + tag). nil = it failed to verify; never use its bytes.
    static func openChunk(_ ct: Data, i: Int64, key: Bytes, prefix: Bytes, layout: Layout) -> Data? {
        guard i >= 0, i < layout.count, Int64(ct.count) == layout.plainLen(i) + tagSize else { return nil }
        guard let pt = sodium.aead.xchacha20poly1305ietf.decrypt(
            authenticatedCipherText: Bytes(ct), secretKey: key, nonce: nonce(prefix, i),
            additionalData: aad(layout.header, i, final: i == layout.count - 1)) else { return nil }
        return Data(pt)
    }

    /// Seals chunk `i` (see the type comment for the route). Returns ciphertext + tag.
    static func sealChunk(_ pt: Data, i: Int64, key: Bytes, prefix: Bytes, layout: Layout) -> Data? {
        guard key.count == 32, prefix.count == 16 else { return nil }
        let n = nonce(prefix, i)
        let sub = hchacha20(key: key, nonce16: Array(n[0..<16]))
        let n12 = [UInt8](repeating: 0, count: 4) + Array(n[16..<24])
        guard let cn = try? ChaChaPoly.Nonce(data: n12),
              let box = try? ChaChaPoly.seal(pt, using: SymmetricKey(data: sub), nonce: cn,
                                             authenticating: Data(aad(layout.header, i, final: i == layout.count - 1)))
        else { return nil }
        return box.ciphertext + box.tag
    }

    /// HChaCha20 (draft-irtf-cfrg-xchacha section 2.2): the ChaCha20 core on (constants, key,
    /// 16-byte nonce), 20 rounds, no final addition, words 0..3 and 12..15 out, little-endian.
    static func hchacha20(key: Bytes, nonce16: Bytes) -> Bytes {
        func le32(_ b: Bytes, _ o: Int) -> UInt32 {
            UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
        }
        var s: [UInt32] = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
        for w in 0..<8 { s.append(le32(key, w * 4)) }
        for w in 0..<4 { s.append(le32(nonce16, w * 4)) }
        func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        func qr(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 16)
            s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 12)
            s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 8)
            s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 7)
        }
        for _ in 0..<10 {
            qr(0, 4, 8, 12); qr(1, 5, 9, 13); qr(2, 6, 10, 14); qr(3, 7, 11, 15)
            qr(0, 5, 10, 15); qr(1, 6, 11, 12); qr(2, 7, 8, 13); qr(3, 4, 9, 14)
        }
        var out = Bytes()
        out.reserveCapacity(32)
        for w in [0, 1, 2, 3, 12, 13, 14, 15] {
            let x = s[w]
            out += [UInt8(truncatingIfNeeded: x), UInt8(truncatingIfNeeded: x >> 8),
                    UInt8(truncatingIfNeeded: x >> 16), UInt8(truncatingIfNeeded: x >> 24)]
        }
        return out
    }

    // MARK: - Whole files

    /// Seals a whole clip. Self-checks the first and last chunk through libsodium; nil = do not
    /// send v2 (the caller seals v1 as before).
    static func seal(_ plain: Data, key: Bytes, prefix: Bytes) -> Data? {
        guard let layout = Layout(plainSize: Int64(plain.count)) else { return nil }
        var out = Data(capacity: Int(layout.cipherSize))
        out.append(layout.header)
        let base = plain.startIndex
        for i in 0 ..< layout.count {
            let lo = base + Int(i * chunkSize)
            let hi = lo + Int(layout.plainLen(i))
            guard let ct = sealChunk(plain.subdata(in: lo ..< hi), i: i, key: key, prefix: prefix, layout: layout)
            else { return nil }
            out.append(ct)
        }
        guard Int64(out.count) == layout.cipherSize else { return nil }
        for i in Set([Int64(0), layout.count - 1]) {
            let r = layout.cipherRange(i)
            let lo = base + Int(i * chunkSize)
            guard let back = openChunk(out.subdata(in: Int(r.lowerBound) ..< Int(r.upperBound)), i: i,
                                       key: key, prefix: prefix, layout: layout),
                  back == plain.subdata(in: lo ..< lo + Int(layout.plainLen(i))) else { return nil }
        }
        return out
    }

    /// Opens a whole stored clip in memory. nil on any failure: wrong header, a size that does not
    /// match `enc.ps`, or any chunk that does not verify.
    static func open(_ cipher: Data, key: Bytes, meta: EncMeta) -> Data? {
        guard let layout = Self.layout(meta), let prefix = Self.prefix(meta),
              Int64(cipher.count) == layout.cipherSize,
              plainSize(header: cipher.prefix(16)) == layout.plainSize else { return nil }
        var out = Data(capacity: Int(layout.plainSize))
        let base = cipher.startIndex
        for i in 0 ..< layout.count {
            let r = layout.cipherRange(i)
            guard let pt = openChunk(cipher.subdata(in: base + Int(r.lowerBound) ..< base + Int(r.upperBound)),
                                     i: i, key: key, prefix: prefix, layout: layout) else { return nil }
            out.append(pt)
        }
        return out
    }

    /// Opens a whole stored clip file to file (the streamed partial when its last byte lands).
    /// False on any failure; `dst` is then removed.
    static func openFile(_ src: URL, to dst: URL, key: Bytes, prefix: Bytes, layout: Layout) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: dst)
        guard fm.createFile(atPath: dst.path, contents: nil,
                            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]),
              let inH = try? FileHandle(forReadingFrom: src),
              let outH = try? FileHandle(forWritingTo: dst) else { try? fm.removeItem(at: dst); return false }
        defer { try? inH.close(); try? outH.close() }
        var ok = false
        defer { if !ok { try? fm.removeItem(at: dst) } }
        do {
            try inH.seek(toOffset: 0)
            guard let hd = try inH.read(upToCount: Int(headerSize)), plainSize(header: hd) == layout.plainSize else { return false }
            for i in 0 ..< layout.count {
                let r = layout.cipherRange(i)
                try inH.seek(toOffset: UInt64(r.lowerBound))
                guard let ct = try inH.read(upToCount: Int(r.upperBound - r.lowerBound)),
                      let pt = openChunk(ct, i: i, key: key, prefix: prefix, layout: layout) else { return false }
                try outH.write(contentsOf: pt)
            }
            // Nothing may trail the last chunk.
            if let extra = try inH.read(upToCount: 1), !extra.isEmpty { return false }
            try outH.synchronize()
        } catch { return false }
        ok = true
        return true
    }

    // MARK: - Faststart

    /// True when the mp4's index (`moov`) comes before its media (`mdat`) at the top level, so a
    /// player streaming from byte 0 finds the index first. A clip that is not laid out that way is
    /// sent as v1 (see the addendum), since streaming it would fetch the whole file anyway.
    static func isFaststart(_ mp4: Data) -> Bool {
        var at = 0
        let n = mp4.count, base = mp4.startIndex
        func u32(_ o: Int) -> UInt64 {
            UInt64(mp4[base + o]) << 24 | UInt64(mp4[base + o + 1]) << 16 | UInt64(mp4[base + o + 2]) << 8 | UInt64(mp4[base + o + 3])
        }
        while at + 8 <= n {
            var size = u32(at)
            let type = String(bytes: mp4[(base + at + 4) ..< (base + at + 8)], encoding: .ascii) ?? ""
            if type == "moov" { return true }
            if type == "mdat" { return false }
            if size == 1 {
                guard at + 16 <= n else { return false }
                size = u32(at + 8) << 32 | u32(at + 12)
            } else if size == 0 {
                return false   // runs to the end of the file
            }
            guard size >= 8, size <= UInt64(n - at) else { return false }
            at += Int(size)
        }
        return false
    }
}
