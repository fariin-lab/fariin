import XCTest
import CryptoKit
@testable import Kulan

// encV 2 chunked video seal (CHUNKED-VIDEO-ENCRYPTION-SPEC.md section 11). The SHA-256 values were
// made by a reference sealer on libsodium's own crypto_aead_xchacha20poly1305_ietf_encrypt
// (CHUNKED-VIDEO-ADDENDUM-1129.md); Android must produce the same.
final class EncV2Tests: XCTestCase {
    private let key: [UInt8] = Array(0 ..< 32)
    private let prefix: [UInt8] = Array(0xa0 ... 0xaf)

    private func plain(_ p: Int) -> Data { Data((0 ..< p).map { UInt8($0 % 251) }) }
    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    private func meta(_ p: Int) -> EncMeta {
        EncMeta(v: 1, n: Data(prefix + [UInt8](repeating: 0, count: 8)).base64EncodedString(), k: "", kn: "",
                encV: 2, cs: 131072, ps: p)
    }

    func testHChaCha20DraftVector() {
        let n: [UInt8] = [0, 0, 0, 0x09, 0, 0, 0, 0x4a, 0, 0, 0, 0, 0x31, 0x41, 0x59, 0x27]
        let out = EncV2.hchacha20(key: key, nonce16: n).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(out, "82413b4227b27bfed30e42508a877d73a0f9e4d58a74a853c12ec41326d3ecdc")
    }

    func testVectors() throws {
        let cases: [(Int, Int, String)] = [
            (1, 33, "98debacdf0be87ec600f50292ba67a373cc1e44a3bf810b56087a61ecb340c8b"),
            (131072, 131104, "5776c021a599b3d8a6c7e51b379e26e7e40ea739fe4168dec9133e9c66cd66e6"),
            (131073, 131121, "8a593dfedf645fd0a5a68b5c3ceb2d9ce0dbb133737696434f9b66075848697d"),
            (394216, 394296, "fcaefd3e7216ac42f17ce6d2a8f8f0e35e963d7baeda8625e4e2225792efb05f"),
        ]
        for (p, s, h) in cases {
            let pt = plain(p)
            let ct = try XCTUnwrap(EncV2.seal(pt, key: key, prefix: prefix))
            XCTAssertEqual(ct.count, s)
            XCTAssertEqual(sha(ct), h)
            XCTAssertEqual(EncV2.open(ct, key: key, meta: meta(p)), pt)
            XCTAssertEqual(EncV2.Layout(cipherSize: Int64(s))?.plainSize, Int64(p))
        }
    }

    func testTV4RangeMap() throws {
        let l = try XCTUnwrap(EncV2.Layout(plainSize: 394216))
        XCTAssertEqual(l.count, 4)
        XCTAssertEqual(l.cipherRange(plain: 131000, 262200), 16 ..< 393280)
    }

    func testTV4MustFail() throws {
        let p = 394216
        let ct = try XCTUnwrap(EncV2.seal(plain(p), key: key, prefix: prefix))
        let l = try XCTUnwrap(EncV2.Layout(plainSize: Int64(p)))
        func part(_ i: Int64) -> Data { let r = l.cipherRange(i); return ct.subdata(in: Int(r.lowerBound) ..< Int(r.upperBound)) }
        // Chunks 1 and 2 swapped.
        XCTAssertNil(EncV2.open(ct.prefix(16) + part(0) + part(2) + part(1) + part(3), key: key, meta: meta(p)))
        // Last chunk dropped.
        XCTAssertNil(EncV2.open(ct.prefix(16) + part(0) + part(1) + part(2), key: key, meta: meta(p)))
        // One header byte of P changed.
        var badHeader = ct; badHeader[15] ^= 1
        XCTAssertNil(EncV2.open(badHeader, key: key, meta: meta(p)))
        // enc.ps = P - 1.
        XCTAssertNil(EncV2.open(ct, key: key, meta: meta(p - 1)))
        // One bit flipped in chunk 2: only chunk 2 fails.
        var flipped = ct; flipped[Int(l.cipherOffset(2)) + 5] ^= 1
        XCTAssertNil(EncV2.open(flipped, key: key, meta: meta(p)))
        for i: Int64 in [0, 1, 3] {
            let r = l.cipherRange(i)
            XCTAssertNotNil(EncV2.openChunk(flipped.subdata(in: Int(r.lowerBound) ..< Int(r.upperBound)),
                                            i: i, key: key, prefix: prefix, layout: l))
        }
        // Chunk 3 sealed with final = 0 (under the layout of a file with a fifth chunk).
        let longer = try XCTUnwrap(EncV2.Layout(plainSize: Int64(p) + 131072))
        let fake = try XCTUnwrap(EncV2.sealChunk(plain(p).suffix(1000), i: 3, key: key, prefix: prefix, layout: longer))
        XCTAssertNil(EncV2.openChunk(fake, i: 3, key: key, prefix: prefix, layout: l))
    }

    func testFaststart() {
        func box(_ t: String, _ n: Int) -> Data {
            var d = Data([0, 0, 0, UInt8(8 + n)]); d.append(t.data(using: .ascii)!); d.append(Data(count: n)); return d
        }
        XCTAssertTrue(EncV2.isFaststart(box("ftyp", 8) + box("moov", 4) + box("mdat", 4)))
        XCTAssertFalse(EncV2.isFaststart(box("ftyp", 8) + box("mdat", 4) + box("moov", 4)))
    }
}
