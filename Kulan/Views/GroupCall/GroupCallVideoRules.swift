import Foundation
import LiveKit

// Group calls on weaker phones (2026-11-15, the same rules as Android's GroupVideoRules). These
// rules only cut how much video moves; the tiles look the same. 1:1 calls are not touched and
// nothing on the server changes.
//
// iPhone cut (ours to choose, written down here): the app needs iOS 26, which runs on iPhone 11 /
// SE 2 and newer, so the shared spec's LOW class (iPhone 8 / X / XR) cannot run it at all. That
// leaves the LOW-only rules (at most 4 live remote cameras, the 320 px small layer, my camera at
// 480p15) with no iPhone to run on; they are not built here. AVERAGE = the iPhone 11 family and
// SE 2 (model iPhone12,x) or any device with under 3.5 GB; HIGH = everything newer.

enum CallDeviceClass {
    case low, average, high

    static let current: CallDeviceClass = {
        var sys = utsname()
        uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let ram = ProcessInfo.processInfo.physicalMemory
        if ram < 2_500_000_000 { return .low }
        if model.hasPrefix("iPhone"),
           let major = Int(model.dropFirst("iPhone".count).prefix { $0.isNumber }) {
            if major <= 11 { return .low }       // XS / XR and older (cannot run iOS 26)
            if major == 12 { return .average }   // iPhone 11, 11 Pro, 11 Pro Max, SE 2
            return .high
        }
        // iPad, or the simulator ("arm64"): by memory alone.
        return ram < 3_500_000_000 ? .average : .high
    }()

    /// My camera for this class. nil = the room's defaults (540p, preset encoding, three layers).
    var camera: (capture: CameraCaptureOptions, publish: VideoPublishOptions)? {
        switch self {
        case .high, .low:
            return nil
        case .average:
            // 960 x 540 at 24 fps, 900 kbps, the SDK's own simulcast layers.
            return (CameraCaptureOptions(dimensions: .h540_169, fps: 24),
                    VideoPublishOptions(encoding: VideoEncoding(maxBitrate: 900_000, maxFps: 24),
                                        screenShareEncoding: VideoEncoding(maxBitrate: 2_500_000, maxFps: 15),
                                        simulcast: true))
        }
    }
}

/// When to stop receiving the others' cameras (shared screens always stay): my own connection POOR
/// or LOST for 10 s in a row, or the phone hot (thermal state serious or worse). Fed once a second.
/// "Turn video back on" brings them back at once, and no new auto pause comes until the cause has
/// cleared once. Untouched, the pause lifts by itself after the cause has been gone 30 s in a row.
struct ReceiveVideoGate {
    static let poorSeconds: TimeInterval = 10
    static let clearSeconds: TimeInterval = 30

    private(set) var paused = false
    private var poorSince: Date?
    private var clearSince: Date?
    /// The person turned video back on: no auto pause until the cause has cleared once.
    private var heldOff = false

    /// Returns true when `paused` changed.
    mutating func tick(now: Date, poorNetwork: Bool, hot: Bool) -> Bool {
        if poorNetwork { poorSince = poorSince ?? now } else { poorSince = nil }
        let bad = poorNetwork || hot
        let cause = hot || (poorSince.map { now.timeIntervalSince($0) >= Self.poorSeconds } ?? false)
        if heldOff {
            if !bad { heldOff = false }
            return false
        }
        if !paused {
            guard cause else { return false }
            paused = true
            clearSince = nil
            return true
        }
        if bad { clearSince = nil; return false }
        let since = clearSince ?? now
        clearSince = since
        guard now.timeIntervalSince(since) >= Self.clearSeconds else { return false }
        paused = false
        clearSince = nil
        return true
    }

    /// "Turn video back on".
    mutating func resume() {
        paused = false
        heldOff = true
        clearSince = nil
        poorSince = nil
    }
}
