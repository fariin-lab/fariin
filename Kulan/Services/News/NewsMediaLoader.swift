import Foundation
import UIKit

/// Thumbnails and gallery images for News rows (newsfeed SPEC 6.1, 6.9): the signed URL while it is
/// fresh, else a batched newsSign, else the app's own loader for `ref`; disk cache keyed by ref;
/// honours noSaving and the download policy. STEP 0.5 STUB: interface only (lane L1).
@MainActor final class NewsMediaLoader {
    static let shared = NewsMediaLoader()
    private init() {}

    func image(for media: NewsMedia, size: CGSize, cid: String, mid: String) async -> UIImage? { nil }
}
