import SwiftUI
import UIKit
import FirebaseAuth

/// ⛔ "FARIIN IS NOT AVAILABLE IN YOUR REGION" (owner 2026-11-16, country access control).
///
/// The server decides, never this phone: `getAppConfig` (asked at every launch and on every flag
/// change, `ConfigClient`) answers `geoBlocked {message}` when this account is used from a blocked
/// country, and at the same moment puts the custom claim `geo:'x'` on it, which the Firestore and
/// Storage rules refuse. This screen is only the honest face of that: an opaque window above the
/// whole app (nothing of the chats shows through), the owner's message, Try Again and Sign Out.
/// `geoRefresh` (allowed again: a traveller who left, a country unblocked, the switch off) takes a
/// fresh token at once so the claim's removal applies now, and lifts the screen.
///
/// Remembered per account, so a blocked phone shows the screen from the first frame of the next
/// launch instead of a chat list whose reads all fail; any answer without `geoBlocked` clears it.
@MainActor
final class RegionLock {
    static let shared = RegionLock()
    private init() {}

    private var window: UIWindow?
    private var shownMessage: String?
    private static func key(_ uid: String) -> String { "regionLock.v1.\(uid)" }

    /// The launch: an account remembered as blocked shows the screen before the server answers.
    func restore(uid: String) {
        guard let m = UserDefaults.standard.string(forKey: Self.key(uid)) else { return }
        show(m)
    }

    /// A getAppConfig answer for `uid`, the account still signed in.
    func update(from reply: [String: Any], uid: String) {
        if let g = reply["geoBlocked"] as? [String: Any] {
            let m = (g["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? "Fariin is not available in your region."
            UserDefaults.standard.set(m, forKey: Self.key(uid))
            refreshToken()   // the claim applies to this phone's reads now, not at the next hourly refresh
            show(m)
            return
        }
        UserDefaults.standard.removeObject(forKey: Self.key(uid))
        if (reply["geoRefresh"] as? Bool) == true { refreshToken() }
        hide()
    }

    /// Sign-out or an account switch: the screen belongs to the account it was for.
    func reset() { hide() }

    private func refreshToken() {
        Auth.auth().currentUser?.getIDTokenForcingRefresh(true) { _, _ in }
    }

    private func show(_ message: String) {
        guard message != shownMessage || window == nil else { return }
        shownMessage = message
        window?.isHidden = true
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let w = UIWindow(windowScene: scene)
        // Above the app, below nothing else of ours that must stay usable: a mandatory update
        // (alert + 1) still sits over this, since updating is a way out too.
        w.windowLevel = .alert
        w.backgroundColor = .systemBackground
        let host = UIHostingController(rootView: RegionLockView(message: message,
            onTryAgain: { ConfigClient.shared.refreshNow() },
            onSignOut: { Task { @MainActor in await RegionLock.signOut() } }))
        host.view.backgroundColor = .systemBackground
        w.rootViewController = host
        w.isHidden = false
        window = w
    }

    private func hide() {
        shownMessage = nil
        window?.isHidden = true
        window = nil
    }

    /// The same steps as Settings' Log Out; this phone's messages stay for the account's return.
    private static func signOut() async {
        // One run at a time, uid read before the cleanup (bug hunt K-8).
        await SessionWipe.gateSignOut {
            if let leaving = Auth.auth().currentUser?.uid {
                UserDefaults.standard.removeObject(forKey: RegionLock.key(leaving))
            }
            try? Auth.auth().signOut()
        }
        shared.hide()
    }
}

private struct RegionLockView: View {
    let message: String
    let onTryAgain: () -> Void
    let onSignOut: () -> Void
    @State private var trying = false
    @State private var leaving = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "globe")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Color.fariinAction)
                .frame(width: 72, height: 72)
                .background(Color.fariinAction.opacity(0.14), in: Circle())
            Text("Not available in your region")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .padding(.top, 16)
            Text(message)
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            Spacer()
            Button {
                trying = true
                onTryAgain()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { trying = false }
            } label: {
                Text(trying ? "Checking…" : "Try Again")
                    .font(.body.weight(.semibold)).foregroundStyle(Color.onFariinAction)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Color.fariinAction, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(trying)
            Button {
                leaving = true
                onSignOut()
            } label: {
                Text("Sign Out").font(.body.weight(.semibold)).foregroundStyle(Color.fariinAction)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(leaving)   // bug hunt K-8: one tap is one sign-out
            .padding(.top, 6)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 12)
        .background(Color(.systemBackground).ignoresSafeArea())
    }
}
