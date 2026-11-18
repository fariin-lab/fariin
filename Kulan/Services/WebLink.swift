import UIKit

/// OPENS A LINK WITHOUT THROWING THE PERSON OUT OF THE APP.
///
/// Every link in Kulan used to go through `UIApplication.shared.open`, which hands the URL to Safari
/// and leaves. Tap a link preview in a chat and the app is behind you; coming back means finding it
/// in the switcher and hoping the chat is where you left it.
///
/// ⛔ OWNER, 2026-10-13: KULAN'S OWN BROWSER, NOT THE SAFARI SHEET. Until then this presented
/// `SFSafariViewController`, chosen for privacy. He was told the trade-off (the page runs inside
/// Kulan) and chose the own browser, built on the reference app's behaviour: `InAppBrowserViewController`.
/// The privacy line now lives there: WebKit still runs the page in its own process, and that browser
/// has no script bridge and no injected scripts, so a page cannot call into the app. Keep it so.
enum WebLink {

    /// Opens `url` in the way that suits what it actually is.
    /// `onClose`: called when the in-app browser closes, or at once when the link went to another
    /// app instead (a story caption link pauses its story and resumes it here).
    @MainActor
    static func open(_ url: URL, onClose: (() -> Void)? = nil) {
        // ⛔ A YOUTUBE LINK OPENS THE YOUTUBE APP WHEN IT IS INSTALLED — owner 2026-10-13 ("open the
        // YouTube app automatically, the browser if he does not have it", as the reference app does).
        // `.universalLinksOnly` asks iOS to hand the link to the app that claims it and reports whether
        // one did; only when none did does it open here in the in-app browser, as every other page does.
        // Owner 2026-11-18: the same for the social apps people put on their profile (X, Snapchat,
        // Instagram, TikTok, Facebook, Threads and the two messenger short links), from a profile pill
        // or a chat: their own app when it is installed, the in-app browser only when it is not.
        if isYouTube(url) || isSocialApp(url) {
            UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
                if !opened { Task { @MainActor in presentSheet(url, onClose: onClose) } }
                else { onClose?() }
            }
            return
        }
        presentSheet(url, onClose: onClose)
    }

    /// Sites whose app claims its links (universal links). Host match is exact or a subdomain.
    private static let socialHosts: [String] = [
        "x.com", "twitter.com", "snapchat.com", "instagram.com", "tiktok.com",
        "facebook.com", "fb.com", "threads.net", "threads.com", "t.me", "wa.me",
    ]

    private static func isSocialApp(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return socialHosts.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    private static func isYouTube(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return h == "youtu.be" || h == "youtube.com" || h.hasSuffix(".youtube.com")
    }

    @MainActor
    private static func presentSheet(_ url: URL, onClose: (() -> Void)? = nil) {
        guard useSheet(for: url) else {
            UIApplication.shared.open(url)   // let iOS route it to whichever app owns this
            onClose?()
            return
        }
        guard let host = topViewController() else {
            UIApplication.shared.open(url)   // nothing to present from; better out than nowhere
            onClose?()
            return
        }
        let browser = InAppBrowserViewController(url: url)
        browser.onClose = onClose
        host.present(browser, animated: true)
    }

    /// ⚠️ THE EXCLUSIONS ARE THE INTERESTING PART. A sheet is right for a WEB PAGE and wrong for
    /// everything else:
    ///
    /// - `tel:`, `sms:`, `mailto:`, `maps:` and our own `kulan://` are not pages at all; they belong
    ///   to another app and only the system can route them.
    /// - An App Store link IS https, but iOS hands those to the App Store app — where the person can
    ///   actually install the thing. In a Safari sheet they would get the web page instead, which
    ///   asks them to open the App Store as a second step for no reason.
    private static func useSheet(for url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        let host = (url.host ?? "").lowercased()
        if host == "apps.apple.com" || host == "itunes.apple.com" || host.hasSuffix(".apple.com") { return false }
        // Apple Maps is reached over https too (`maps.apple.com/?ll=`), and the system opens those in
        // the Maps app. A shared location must land in Maps with the pin, not on a web page.
        if host == "maps.apple.com" || host == "maps.google.com" { return false }
        return true
    }

    /// The controller anything presented has to sit on. Walks past whatever is already up — a sheet,
    /// a full-screen cover, the call screen — because presenting on a controller that is itself
    /// covered does nothing at all and looks like a dead tap.
    /// 2026-09-24 decision D25: no longer private; GroupCallService.presentOverTop reuses it.
    @MainActor
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
            ?? scenes.first?.keyWindow?.rootViewController
        var top = root
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
