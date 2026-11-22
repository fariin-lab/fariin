import Foundation
import FirebaseFirestore

// MARK: - Numbers, dates and ids from documents other people write (bug hunt 2026-11-22, H-5,
// H-6, H-41 to H-48). A message, group, call or marker comes from someone else's phone, so a
// number in it can be NaN, Infinity or huge, and an id can hold characters a field path or a
// document path refuses. Int(x), Int64(x), Int32(x) and UInt64(x) trap on those, `+` traps on
// overflow, and a bad path throws inside Firestore. Such reads go through here: drop what is not
// finite, clamp to a sane range for the field, and only then convert.

enum SafeNum {
    /// The largest count we keep (unread, votes, reactions, views). Far above anything real, far
    /// below where a sum of a few of them could overflow.
    static let countCap = 1_000_000_000

    /// `d` clamped into `range`; nil for NaN or Infinity.
    static func clamp(_ d: Double, _ range: ClosedRange<Double>) -> Double? {
        guard d.isFinite else { return nil }
        return Swift.min(Swift.max(d, range.lowerBound), range.upperBound)
    }

    /// A number read from a document (an NSNumber), clamped into `range`; nil when it is missing,
    /// not a number, NaN or Infinity.
    static func double(_ any: Any?, in range: ClosedRange<Double>) -> Double? {
        guard let d = (any as? NSNumber)?.doubleValue else { return nil }
        return clamp(d, range)
    }

    /// A count read from a document: 0...cap, nil when it is missing or not a real number.
    static func count(_ any: Any?, cap: Int = countCap) -> Int? {
        guard let d = double(any, in: 0...Double(cap)) else { return nil }
        return Int(d)
    }

    /// Nanoseconds for Task.sleep from a wait in seconds worked out from a document. NaN and
    /// negative waits are 0; a wait past 30 days stops there (whatever changes next re-arms it).
    static func nanos(_ seconds: Double) -> UInt64 {
        guard !seconds.isNaN, seconds > 0 else { return 0 }
        return UInt64(Swift.min(seconds, 2_592_000) * 1_000_000_000)
    }
}

extension Double {
    /// Int(self) that never traps: NaN is 0, a value past Int's range stops just inside it.
    var safeInt: Int { isNaN ? 0 : Int(Swift.min(Swift.max(self, -9.0e18), 9.0e18)) }
    /// Int64(self) that never traps, as `safeInt`.
    var safeInt64: Int64 { isNaN ? 0 : Int64(Swift.min(Swift.max(self, -9.0e18), 9.0e18)) }
}

enum SafeDate {
    /// 2000-01-01 and 2100-01-01 in ms since 1970. A date read from someone else's document is
    /// kept inside these two.
    static let minMs: Double = 946_684_800_000
    static let maxMs: Double = 4_102_444_800_000

    /// Milliseconds since 1970 kept inside 2000...2100; nil when not finite.
    static func ms(_ ms: Double) -> Double? { SafeNum.clamp(ms, minMs...maxMs) }

    /// A Timestamp from ms that never throws: below 0 reads as 0 (a negative remainder used to
    /// give negative nanoseconds, which Timestamp refuses), past 2100 stops at 2100.
    static func timestamp(ms: Int64) -> Timestamp {
        let clean = Swift.min(Swift.max(ms, 0), Int64(maxMs))
        return Timestamp(seconds: clean / 1000, nanoseconds: Int32((clean % 1000) * 1_000_000))
    }
}

enum SafeId {
    /// An account id we can put in a field path ("unreadCount.<uid>") or a document path: 1 to 128
    /// letters, digits, "_" or "-". Real uids always are; anything else came from a forged list.
    static func isUid(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 128 else { return false }
        return s.utf8.allSatisfy { c in
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 45
        }
    }

    /// A document id from someone else's data (a reply's or a pin's message id). `document(_:)`
    /// raises an exception it cannot catch on "a/b", "", "." or "__x__", so those are refused here.
    static func isDocId(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 1500, !s.contains("/"), s != ".", s != ".." else { return false }
        return !(s.hasPrefix("__") && s.hasSuffix("__"))
    }

    /// A member list from a document: uid-shaped entries only, each once, order kept. A repeated
    /// entry trapped `Dictionary(uniqueKeysWithValues:)`; a "~*[]" one crashed a field path.
    static func members(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { isUid($0) && seen.insert($0).inserted }
    }
}
