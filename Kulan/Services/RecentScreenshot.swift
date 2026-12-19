import UIKit
import Photos

/// A screenshot taken OUTSIDE the app in the last 10 seconds, offered in the chat that opens next
/// (owner 2026-12-19): a small card above the composer with its picture and an X, gone after 10 s.
///
/// ⛔ NEVER ONE TAKEN INSIDE THE APP. iOS tells the app in front when a screenshot is taken; we note
/// the time, and a screenshot whose creation time is near it is ours and is never offered.
/// ⛔ NEVER ASKS FOR PHOTOS ACCESS. Only a phone that already gave full or limited access is looked
/// at; the card is a convenience, not a reason for a permission prompt.
@MainActor
final class RecentScreenshot {
    static let shared = RecentScreenshot()

    /// How long after it was taken a screenshot is still offered, and how long the card stays.
    static let window: TimeInterval = 10

    struct Offer: Equatable {
        let id: String
        let created: Date
        let thumb: UIImage
    }

    private var inAppShots: [Date] = []
    private var offered: Set<String> = []
    private var observer: NSObjectProtocol?

    private init() {}

    /// Called once at launch: notes every screenshot taken while the app is in front.
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                RecentScreenshot.shared.inAppShots = RecentScreenshot.shared.inAppShots
                    .filter { now.timeIntervalSince($0) < 60 } + [now]
            }
        }
    }

    /// The newest screenshot, if it is under 10 s old, not ours and not offered before. Each one is
    /// offered once: a second chat opened in the same 10 s does not show it again.
    func takeOffer() async -> Offer? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0",
                                     PHAssetMediaSubtype.photoScreenshot.rawValue)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: .image, options: opts).firstObject,
              let created = asset.creationDate else { return nil }
        let id = asset.localIdentifier
        guard Date().timeIntervalSince(created) < Self.window, !offered.contains(id),
              !inAppShots.contains(where: { abs($0.timeIntervalSince(created)) < 3 }) else { return nil }
        guard let thumb = await Self.image(asset, side: 200) else { return nil }
        // Checked again: the picture took a moment, and the window may have closed meanwhile.
        guard Date().timeIntervalSince(created) < Self.window, !offered.contains(id) else { return nil }
        offered.insert(id)
        return Offer(id: id, created: created, thumb: thumb)
    }

    /// The full picture, for the editor once the card is tapped.
    func fullImage(_ offer: Offer) async -> UIImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [offer.id], options: nil).firstObject else { return nil }
        return await Self.image(asset, side: nil)
    }

    private static func image(_ asset: PHAsset, side: CGFloat?) async -> UIImage? {
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.deliveryMode = .highQualityFormat
        o.resizeMode = side == nil ? .none : .fast
        o.isSynchronous = false
        let target = side.map { CGSize(width: $0 * 3, height: $0 * 3) } ?? PHImageManagerMaximumSize
        return await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
            PHImageManager.default().requestImage(for: asset, targetSize: target,
                                                  contentMode: .aspectFit, options: o) { img, _ in
                // highQualityFormat answers once.
                cont.resume(returning: img)
            }
        }
    }
}
