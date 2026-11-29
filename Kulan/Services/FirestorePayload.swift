import Foundation
import FirebaseFirestore

/// ⛔ A WRITE THAT WOULD RAISE IS CUT DOWN, NOT SENT (crash 2026-11-29, TestFlight 1277).
///
/// Firestore checks a write's dictionary on the calling thread and raises an Objective-C exception
/// on anything it refuses. Swift cannot catch that (`try?` does nothing), so the whole app dies. The
/// 1277 report died inside `updateData` while it walked the dictionary's top-level keys, in the
/// field-path parser: a key like "unreadCount." (an empty id after the dot) or one holding
/// "~ * / [ ]". Callables do not raise (their encoder throws a Swift error), but a value they cannot
/// encode still fails the whole call, so the scheduled-message payloads get the same pass.
///
/// What is dropped would never have been written, so dropping it loses nothing that would have
/// landed. Each drop leaves one `PAYLOAD#` line naming the call site and the key path (no values).
enum FirestorePayload {
    private enum Mode { case firestore, callable }

    /// For `updateData` (document, batch, transaction): top-level keys are dotted field paths.
    static func update(_ data: [String: Any], _ site: String) -> [String: Any] {
        var out: [String: Any] = [:]
        out.reserveCapacity(data.count)
        for (key, value) in data {
            guard isFieldPath(key) else { drop(site, key, "bad field path"); continue }
            if let v = clean(value, path: key, mode: .firestore, inArray: false, site: site) { out[key] = v }
        }
        return out
    }

    /// For `setData`: top-level keys are plain field names.
    static func set(_ data: [String: Any], _ site: String) -> [String: Any] {
        cleanMap(data, path: "", mode: .firestore, site: site)
    }

    /// For `httpsCallable(...).call(data)`: JSON-shaped values only.
    static func callable(_ data: [String: Any], _ site: String) -> [String: Any] {
        cleanMap(data, path: "", mode: .callable, site: site)
    }

    /// What Firestore's dotted-path parser takes: no "~*/[]", no empty segment (so no leading,
    /// trailing or double dot), and no segment that both starts and ends with "__".
    static func isFieldPath(_ key: String) -> Bool {
        guard !key.isEmpty, key.rangeOfCharacter(from: forbidden) == nil else { return false }
        return key.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { isFieldName($0) }
    }

    private static let forbidden = CharacterSet(charactersIn: "~*/[]")

    private static func isFieldName<S: StringProtocol>(_ s: S) -> Bool {
        !s.isEmpty && !(s.hasPrefix("__") && s.hasSuffix("__"))
    }

    private static func cleanMap(_ d: [String: Any], path: String, mode: Mode, site: String) -> [String: Any] {
        var out: [String: Any] = [:]
        out.reserveCapacity(d.count)
        for (key, value) in d {
            let p = path.isEmpty ? key : path + "." + key
            if mode == .firestore, !isFieldName(key) { drop(site, p, "bad field name"); continue }
            if let v = clean(value, path: p, mode: mode, inArray: false, site: site) { out[key] = v }
        }
        return out
    }

    private static func clean(_ value: Any, path: String, mode: Mode, inArray: Bool, site: String) -> Any? {
        switch value {
        case is NSNull:
            return value
        case let s as String:
            return s
        case let s as Substring:
            return String(s)
        case let n as NSNumber:
            // A callable's JSON has no NaN or infinity.
            if mode == .callable, CFGetTypeID(n) != CFBooleanGetTypeID(), !n.doubleValue.isFinite {
                drop(site, path, "not a finite number"); return nil
            }
            return n
        case is FieldValue:
            if mode == .callable { drop(site, path, "FieldValue in a callable"); return nil }
            if inArray { drop(site, path, "FieldValue inside an array"); return nil }
            return value
        case is Timestamp, is Date, is Data, is GeoPoint, is DocumentReference:
            if mode == .callable { drop(site, path, "\(type(of: value)) in a callable"); return nil }
            return value
        case let a as [Any]:
            if mode == .firestore, inArray { drop(site, path, "nested array"); return nil }
            var out: [Any] = []
            out.reserveCapacity(a.count)
            for (i, item) in a.enumerated() {
                if let v = clean(item, path: "\(path)[\(i)]", mode: mode, inArray: true, site: site) { out.append(v) }
            }
            return out
        case let d as [String: Any]:
            return cleanMap(d, path: path, mode: mode, site: site)
        default:
            // An Optional inside `Any`: nil goes as null (what the bridge sends), a value as itself.
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                guard let inner = mirror.children.first?.value else { return NSNull() }
                return clean(inner, path: path, mode: mode, inArray: inArray, site: site)
            }
            drop(site, path, "unsupported \(type(of: value))")
            return nil
        }
    }

    private static func drop(_ site: String, _ path: String, _ why: String) {
        DiagLog.add("PAYLOAD# \(site) dropped \(path) (\(why))")
    }
}
