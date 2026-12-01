import XCTest
@testable import Kulan

// ⛔ owner 2026-12-01 sticker sets (vsticker SETS-SPEC 7, unit part): refs, the op replay that two
// phones rely on after a STALE answer, the tombstone rule, the caps and the name rule. Pure logic.
@MainActor
final class StickerSetsTests: XCTestCase {

    private let sha = String(repeating: "ab", count: 32)

    private func item(_ r: String) -> StickerSetItem { StickerSetItem(r: r, e: "🙂", a: false, k: nil) }

    private func set(_ id: String, _ refs: [String] = []) -> StickerSetModel {
        StickerSetModel(id: id, name: "Set \(id)", items: refs.map(item), cover: nil, createdAt: 1, updatedAt: 1)
    }

    // 1. Ref round trip; bad refs refused; unknown kinds kept.
    func testRefsRoundTrip() {
        let pack = Sticker(source: .bundled, packId: "cats", stickerId: "c_01", emoji: "🐱", animated: true)
        XCTAssertEqual(StickerRef.ref(for: pack), "b:cats/c_01")
        let mine = Sticker(source: .mine, packId: "mine", stickerId: "0f3a-9b", emoji: "🙂", animated: false)
        XCTAssertEqual(StickerRef.ref(for: mine), "m:0f3a-9b")
        let pub = Sticker(source: .bundled, packId: "pub", stickerId: sha, emoji: "🙂", animated: false)
        XCTAssertEqual(StickerRef.ref(for: pub), "p:" + sha, "a public sticker is never b:pub/<sha>")

        XCTAssertTrue(StickerRef.isValid("b:cats/c_01"))
        XCTAssertTrue(StickerRef.isValid("m:0f3a-9b"))
        XCTAssertTrue(StickerRef.isValid("p:" + sha))
        XCTAssertTrue(StickerRef.isValid("x:anything"), "unknown kinds are kept")
        XCTAssertFalse(StickerRef.isValid("b:Cats/c_01"), "pack ids are lower case")
        XCTAssertFalse(StickerRef.isValid("m:has space"))
        XCTAssertFalse(StickerRef.isValid("p:" + sha.uppercased()))
        XCTAssertFalse(StickerRef.isValid("p:abc"))
        XCTAssertFalse(StickerRef.isValid("nokind"))
        XCTAssertNil(StickerRef.ref(for: Sticker(source: .mine, packId: "mine", stickerId: "a/b", emoji: "", animated: false)))
        XCTAssertEqual(StickerRef.mineId("m:abc-1"), "abc-1")
        XCTAssertNil(StickerRef.mineId("b:cats/c_01"))
    }

    // 2. Two phones add different stickers to one set offline: both kept after the replay.
    func testReplayKeepsBothPhonesAdds() {
        let server = [set("s000000000001", ["m:a"])]
        // Phone B's add reached the server first; phone A replays its own add on top.
        let afterB = StickerSets.replay([.add(id: "s000000000001", item: item("m:b"))], on: server, tomb: [:], now: 5)
        let afterA = StickerSets.replay([.add(id: "s000000000001", item: item("m:c"))], on: afterB, tomb: [:], now: 6)
        XCTAssertEqual(afterA[0].items.map(\.r), ["m:c", "m:b", "m:a"])
    }

    // 3. A set deleted on one phone stays deleted when another phone's op names it.
    func testTombstonedSetStaysDeleted() {
        let out = StickerSets.replay([.add(id: "s000000000001", item: item("m:z")),
                                      .create(id: "s000000000001", name: "Back", item: nil)],
                                     on: [], tomb: ["s000000000001": 1], now: 2)
        XCTAssertTrue(out.isEmpty)
    }

    // 4. Rename twice: the last one wins, no second set.
    func testRenameLastWins() {
        let out = StickerSets.replay([.rename(id: "s000000000001", name: "One"),
                                      .rename(id: "s000000000001", name: "Two")],
                                     on: [set("s000000000001")], tomb: [:], now: 2)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].name, "Two")
    }

    // Ops are idempotent.
    func testOpsAreIdempotent() {
        let start = [set("s000000000001", ["m:a"])]
        let ops: [StickerSetOp] = [.add(id: "s000000000001", item: item("m:a")),
                                   .remove(id: "s000000000001", ref: "m:none"),
                                   .create(id: "s000000000001", name: "Dup", item: nil)]
        XCTAssertEqual(StickerSets.replay(ops, on: start, tomb: [:], now: 9).map(\.items), start.map(\.items))
    }

    // 5. Caps: 31st set and 121st sticker are not taken.
    func testCaps() {
        var many: [StickerSetModel] = []
        for i in 0..<StickerSetLimits.sets { many.append(set(String(format: "s%012x", i))) }
        let more = StickerSets.replay([.create(id: "s0000000000ff", name: "31st", item: nil)], on: many, tomb: [:], now: 1)
        XCTAssertEqual(more.count, StickerSetLimits.sets)

        let full = set("s000000000001", (0..<StickerSetLimits.items).map { "m:x\($0)" })
        XCTAssertTrue(full.isFull)
        let out = StickerSets.replay([.add(id: "s000000000001", item: item("m:new"))], on: [full], tomb: [:], now: 1)
        XCTAssertEqual(out[0].items.count, StickerSetLimits.items)
        XCTAssertFalse(out[0].contains("m:new"))
    }

    // Move, cover, reorder, rekey.
    func testMoveCoverReorderRekey() {
        let start = [set("s000000000001", ["m:a", "m:b"]), set("s000000000002", ["m:a"])]
        var out = StickerSets.replay([.move(id: "s000000000002", to: 0)], on: start, tomb: [:], now: 1)
        XCTAssertEqual(out.map(\.id), ["s000000000002", "s000000000001"])

        out = StickerSets.replay([.cover(id: "s000000000001", ref: "m:b")], on: start, tomb: [:], now: 1)
        XCTAssertEqual(out[0].coverRef, "m:b")
        out = StickerSets.replay([.cover(id: "s000000000001", ref: "m:missing")], on: start, tomb: [:], now: 1)
        XCTAssertNil(out[0].cover, "a cover must be one of the set's stickers")

        out = StickerSets.replay([.reorderItems(id: "s000000000001", refs: ["m:b", "m:a"])], on: start, tomb: [:], now: 1)
        XCTAssertEqual(out[0].items.map(\.r), ["m:b", "m:a"])

        out = StickerSets.replay([.rekey(old: "m:a", new: "m:A2")], on: start, tomb: [:], now: 1)
        XCTAssertEqual(out[0].items.map(\.r), ["m:A2", "m:b"])
        XCTAssertEqual(out[1].items.map(\.r), ["m:A2"])
    }

    // Removing the cover sticker falls back to the newest one.
    func testRemovingCoverFallsBack() {
        var st = set("s000000000001", ["m:a", "m:b"])
        st.cover = "m:b"
        let out = StickerSets.replay([.remove(id: "s000000000001", ref: "m:b")], on: [st], tomb: [:], now: 1)
        XCTAssertNil(out[0].cover)
        XCTAssertEqual(out[0].coverRef, "m:a")
    }

    // Names: trimmed, spaces folded, direction marks out, 32 characters, same-name check.
    func testNames() {
        XCTAssertEqual(StickerSets.cleanName("  My   cats  "), "My cats")
        XCTAssertEqual(StickerSets.cleanName("a\u{202E}b"), "ab")
        XCTAssertEqual(StickerSets.cleanName(String(repeating: "x", count: 40)).count, StickerSetLimits.nameGraphemes)
        XCTAssertEqual(StickerSets.cleanName(String(repeating: "😀", count: 32)).count, 32, "32 emoji fit")
        XCTAssertEqual(StickerSets.cleanName("   "), "")
        XCTAssertEqual(StickerSets.nameKey("My Cats"), StickerSets.nameKey("my  cats "))
    }

    func testSetIds() {
        let id = StickerSets.newSetId()
        XCTAssertTrue(StickerSets.isSetId(id))
        XCTAssertFalse(StickerSets.isSetId("s123"))
        XCTAssertFalse(StickerSets.isSetId("x00000000000a"))
    }

    // 7. The server's answer and a corrupt entry: good sets parse, bad ones are left out.
    func testParse() {
        let raw: [String: Any] = ["id": "s000000000001", "name": "Cats",
                                  "items": [["r": "m:a", "e": "🙂", "a": false], ["bad": 1]],
                                  "cover": NSNull(), "createdAt": 1, "updatedAt": 2]
        let st = StickerSetModel.parse(raw)
        XCTAssertEqual(st?.items.map(\.r), ["m:a"])
        XCTAssertNil(st?.cover)
        XCTAssertNil(StickerSetModel.parse(["id": "nope", "name": "x"]))
        XCTAssertEqual(st?.dict["shared"] as? Bool, false)
    }
}
