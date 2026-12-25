import SwiftUI
import LocalAuthentication
import UIKit
import PhotosUI
import FirebaseFirestore   // the username pre-check reads `usernames/{name}` directly

struct RootView: View {
    // Equatable must be DECLARED now: Swift synthesises it automatically only for enums with no
    // associated values, and `.restore` added two. onChange(of: phase) depends on it.
    /// `proveEmail` is the backstop under sign-up. Creating an account signs you in to Firebase
    /// immediately, so somebody who force-quits on the code screen is left holding a real session
    /// for an address nobody has proved. Without this case the next launch would walk them straight
    /// into the app and the proof would be skipped for good.
    /// 2026-09-24 decision D1: `twoStep` is the additional-password page every new sign-in on a
    /// two-step account meets before the app (see TwoStepGate).
    /// `notifications` (first-run rebuild, 2026-09-24) is the explainer between the profile step and
    /// the Chats screen, shown only while iOS has never asked this phone (see Push.needsExplainer).
    enum Phase: Equatable { case loading, welcome, onboarding, main, proveEmail(String), restore(handle: String, due: Date), twoStep, notifications }
    @State private var phase: Phase = .loading
    /// Which route() call owns the screen (see route()). A newer call makes an older one stale.
    @State private var routeSeq = 0
    /// The account's Backup PIN holds another key than this phone's (owner 2026-11-12): offered once.
    @State private var keyOffer = KeyBackupOffer.shared
    @State private var chatOffer = ChatRestoreOffer.shared
    @State private var transferOffer = ChatTransferOffer.shared
    /// "Set Up" on the Keep your messages alert: the Backup PIN page in a sheet.
    @State private var showBackupPin = false

    /// Any sheet, cover, alert or system prompt up on the app's window right now.
    static var somethingPresented: Bool {
        // ⛔ A CALL IS UP (owner 2026-11-12: "Keep your messages" covered his call screen). The call
        // screen is drawn by CallContainer over the app, not presented, so it is asked for here.
        CallService.shared.state != .idle
            || GroupCallService.shared.isActive || GroupCallService.shared.connecting
            || UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).contains { $0.isKeyWindow && $0.rootViewController?.presentedViewController != nil }
            || !UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive }
    }
    /// When "Agree and continue" was tapped on this install (seconds since 1970), 0 = not yet.
    @AppStorage(FirstRun.termsAgreedAtKey) private var termsAgreedAt: Double = 0
    /// A new account's age question waits until the notifications screen is answered, so two
    /// system sheets never arrive together.
    @State private var askAgeAfterNotifications = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appLockEnabled") private var lockEnabled = false
    @AppStorage("appLockDelay") private var lockDelay = 0   // grace period (seconds) before re-locking
    @AppStorage("screenSecurity") private var screenSecurity = false
    @State private var locked = false
    @State private var authenticating = false   // a Face ID / passcode prompt is up — see authenticate()
    @State private var backgroundedAt: Date?
    // Someone signed this phone out from Settings › Devices on another phone.
    @ObservedObject private var devices = DeviceRegistry.shared
    @State private var showRevokedNotice = false
    /// Unsent messages and drafts the remote sign-out wiped, read before the wipe (nil: none).
    @State private var lostOnSignOut: String?
    /// owner 2026-11-07: "Deletion scheduled for <date>", shown once on the log in screen right
    /// after Delete Account (`AccountDeletionNotice`), instead of a page of its own before it.
    @State private var deletionBanner: String?
    // The session ended because the account was disabled (a suspension from the admin panel), not
    // because another device signed this one out. 2026-10-13.
    @State private var endedBySuspension = false
    /// The server refused this phone: the account is already on `DeviceRegistry.maxDevices` devices.
    @State private var endedByDeviceLimit = false
    /// A newer sign-in on another phone took this account over (one phone per account, 2026-10-30).
    @State private var endedByNewPhone = false
    @State private var userLinkAlert: String?   // 2026-09-24 fix-all #167
    /// audit M-098, 2026-10-07: true while the lock or the switcher blank is drawn in its own window
    /// above the call screens (see `PrivacyShield`); the in-tree copies below are then skipped.
    @State private var shieldInWindow = false

    /// What must cover the app right now: the App Lock screen, the app-switcher blank, or nothing.
    /// The same conditions the two overlays always used.
    private var shieldMode: PrivacyShield.Mode {
        if locked { return .lock }
        if (screenSecurity || lockEnabled) && scenePhase != .active { return .blank }
        return .none
    }

    var body: some View {
        ZStack {
            Theme.bg(scheme == .dark).ignoresSafeArea()
            switch phase {
            case .loading:
                // Static branded launch screen (no spinner) — matches the native iOS launch
                // screen so boot feels instant, like other chat apps. No "loading" UI.
                // ⛔ HIS LOGO, NOT THE WORD — owner, 2026-09-28, who sent the two files: the black
                // mark in light mode, the white one in dark (one asset, `LaunchLogo`, two appearances).
                Image("LaunchLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 120, height: 120)
                    .accessibilityLabel("Fariin")
            case .welcome:
                // Signed out → the front door (Apple / Google / email). After any door
                // succeeds, route() decides onboarding (new account) vs main (returning).
                // First-run rebuild, 2026-09-24: the agreement is its own screen, in front of the
                // doors, once per install.
                if termsAgreedAt > 0 {
                    WelcomeView(onAuthed: { Task { await route() } },
                                onDemo: { phase = .main })
                } else {
                    AgreementView { termsAgreedAt = Date().timeIntervalSince1970 }
                }
            case .onboarding:
                // ⚠️ THE ONLY PLACE THE AGE IS EVER ASKED. Owner's instruction, 2026-08-08: "age
                // need one at time only when user sing up fist time creating account never ask
                // them again."
                //
                // It briefly fired from the two launch paths as well, which meant every existing
                // account met an Apple system sheet out of nowhere on the launch after updating.
                // Those are people already inside the app who did not ask a question and are not
                // doing anything; a modal arriving unbidden reads as the app malfunctioning, and an
                // interrupted person taps whatever dismisses it fastest. Here it is part of joining,
                // which is the one moment somebody expects to be asked things.
                //
                // Onboarding IS account creation: route() sends you here only when the account has
                // no handle yet, so nobody who already finished signing up passes through.
                //
                // ⚠️ THE COST, and it is real. Every account that existed before this ships is never
                // asked, so `isKnown` stays false for all of them forever and any protection built
                // on it will not cover a single current user. That was the owner's call knowing the
                // trade; changing it means a one-time ask for existing accounts, which is a
                // deliberate decision and not a bug to quietly fix.
                OnboardingView(onLogOut: logOutFromOnboarding) {
                    // A NEW ACCOUNT GOT NO PUSH TOKEN (audit, 2026-09-24). route() registers push,
                    // records the device and starts the official channel / limits / audience
                    // listeners only on its two "ready" branches; finishing onboarding jumped
                    // straight to .main past all of them, so a brand-new account received no
                    // notifications (and had no Add Story allowance data) until its next cold
                    // launch. Same calls route() makes, skipped for the Firebase-free demo.
                    if !DemoMode.active {
                        Push.register(); Push.saveVoipToken()
                        DeviceRegistry.shared.start()
                        startOfficialChannel()
                    }
                    // The 5-page feature tour that sat here (2026-09-25) is REMOVED on the owner's
                    // word, 2026-10-17: people want their chats right after sign-up, and its two
                    // points live where they matter (the encryption notice in every new chat, the
                    // username line on the profile page). Straight on to notifications.
                    Task {
                        if await Push.needsExplainer() {
                            askAgeAfterNotifications = true
                            phase = .notifications
                        } else {
                            phase = .main
                            await askAgeOnce()
                        }
                    }
                }
            case .notifications:
                NotificationsExplainerView {
                    phase = .main
                    if askAgeAfterNotifications {
                        askAgeAfterNotifications = false
                        Task { await askAgeOnce() }
                    }
                }
            case .proveEmail(let address):
                // Wrapped in its own NavigationStack because it is standing in for the whole auth
                // flow here rather than being pushed onto one, and LoginCodeView expects a bar to
                // hang its title on.
                NavigationStack {
                    LoginCodeView(email: address, purpose: .unproven,
                                  onAuthed: { Task { await route() } })
                        // THE WAY OUT, and there was none. This screen replaces the entire app, has
                        // no back and no tab bar, and its own purpose deliberately hides "use a
                        // different email". So somebody who reached it holding an address they
                        // cannot read had no move left at all — not even the ordinary one of
                        // signing out and starting again. A screen that can be entered and not left
                        // is a lockout however good its reason for existing.
                        //
                        // Deliberately Sign Out rather than Skip. Skipping would make the gate
                        // optional and the gate is the point; signing out costs the session, not
                        // the account, and puts them back at the front door where every other way
                        // in is available.
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Log Out") {
                                    Task {
                                        // The light teardown on purpose, not Settings' full one.
                                        // Nobody reaching this screen ever got past it, so push was
                                        // never registered and no account data was ever cached;
                                        // unregistering and wiping would be tidying rooms that were
                                        // never entered, over a network call that can hang.
                                        await AuthService.shared.abandonSession()
                                        await route()
                                    }
                                }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            }
                        }
                }
            case .restore(let handle, let due):
                // A scheduled-for-deletion account cannot enter the app: it is hidden from everyone
                // else, so being half-inside it would be worse than either choice. Restore or finish.
                // 2026-09-24 audit: THE SAME WAY OUT `.proveEmail` has. Sign in to the wrong account
                // (the phone offered a cached Apple ID) and this screen had two doors, restore it or
                // delete it, and no way back to the front door. Full teardown, not the light one:
                // the background check can land here AFTER the app registered push and this device.
                NavigationStack {
                    RestoreAccountView(handle: handle, scheduledFor: due,
                                       onRestored: { Task { await route() } },
                                       onDeletedNow: { Task { await route() } })
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Log Out") {
                                    Task {
                                        // A sign-out, not the deletion: keeps the media. Single-flight (K-8).
                                        guard await SessionWipe.gateSignOut({ await AuthService.shared.abandonSession() }) else { return }
                                        await route()
                                    }
                                }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            }
                        }
                }
            case .twoStep:
                // 2026-09-24 decision D1. Same shape and the same light Sign Out as `.proveEmail`:
                // nothing past this door was ever opened, so there is nothing to tear down.
                NavigationStack {
                    TwoStepSignInView(onPassed: { Task { await route() } })
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Log Out") {
                                    Task {
                                        // A full sign-out: this page can open with the app already
                                        // running, so pushes and on-phone data must go as well.
                                        // Single-flight (K-8).
                                        guard await SessionWipe.gateSignOut({ await AuthService.shared.abandonSession() }) else { return }
                                        await route()
                                    }
                                }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            }
                        }
                }
            case .main:
                // Root-level call container so an active call (full screen or top mini
                // bar) lives above every screen and survives all navigation.
                CallContainer {
                    MainShell(onSignOut: { Task { await route() } })
                }
                // Our own message banner, mounted once here so it rides above every screen. It sits
                // UNDER the call screen on purpose: a call already owns the whole display.
                .inAppBanner()
                // ⛔ BACKUP PIN AFTER SIGN-IN (owner 2026-11-12): asked in the background once the
                // chats are up (launch never waits on the network), and only while this phone's key
                // has not been checked; the full screen comes only when the backup is another key.
                .task {
                    guard KeyBackup.enabled else { return }   // switched off (owner 2026-11-12)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if let o = await KeyBackup.backupToOffer() { keyOffer.offer(o.status, asBar: o.asBar); return }
                    // "Keep your messages" (owner 2026-11-12, as Android): 20 s after start, once per
                    // account, never over another question or screen that is up.
                    try? await Task.sleep(nanoseconds: 18_500_000_000)
                    guard keyOffer.screen == nil, keyOffer.bar == nil, await KeyBackup.shouldNudge() else { return }
                    // A call or another screen is up: wait until it is gone, then ask (as Android).
                    while Self.somethingPresented {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        if Task.isCancelled { return }
                    }
                    guard keyOffer.screen == nil, keyOffer.bar == nil else { return }
                    KeyBackup.markNudged()
                    GlassConfirmDoor.show(
                        title: "Keep your messages",
                        message: "Set a Backup PIN so your older messages come back if you delete Fariin or change phones.",
                        confirm: "Set Up", cancel: "Not Now", confirmColor: .primary) { showBackupPin = true }
                }
                .fullScreenCover(isPresented: Binding(get: { keyOffer.screen != nil },
                                                      set: { if !$0 { keyOffer.screen = nil } })) {
                    if let offer = keyOffer.screen {
                        RestoreMessagesView(status: offer) { keyOffer.finished($0, offer) }
                    }
                }
                // ⛔ CHAT BACKUP AFTER SIGN-IN (2026-11-12, flow agreed with Android): restore when
                // this phone has no history and iCloud holds a backup, then the setup card.
                .task { await ChatBackupFlow.atSignIn() }
                .fullScreenCover(isPresented: Binding(get: { chatOffer.screen != nil },
                                                      set: { if !$0 { chatOffer.screen = nil } })) {
                    if let info = chatOffer.screen {
                        ChatRestoreView(info: info) { chatOffer.screen = nil }
                    }
                }
                // Phone-to-phone transfer (phase 4): asked first by ChatBackupFlow.atSignIn.
                .fullScreenCover(isPresented: Binding(get: { transferOffer.asking },
                                                      set: { if !$0 { transferOffer.asking = false } })) {
                    ChatReceiveView { transferOffer.asking = false }
                }
                .sheet(isPresented: $showBackupPin) {
                    NavigationStack {
                        BackupPinPage()
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button { showBackupPin = false } label: { Image(systemName: "xmark") }
                                        .accessibilityLabel("Close")
                                }
                            }
                    }
                }
            }

            // Screen security: blank the app preview in the app switcher.
            //
            // APP LOCK IMPLIES THIS. It used to be gated on `screenSecurity` alone, which meant
            // somebody could turn on App Lock, believe the app was shut behind Face ID, and still
            // have their last open chat sitting in the multitasking switcher for anyone who picked
            // up the phone. The lock asks for a face; the switcher shows the conversation without
            // asking for anything. A protection that a swipe walks around is not a protection, and
            // the person who turned App Lock on is exactly the person who would never guess they
            // needed a second switch as well.
            //
            // The separate toggle still stands on its own, for hiding the preview WITHOUT wanting
            // Face ID every time you come back.
            //
            // audit M-098, 2026-10-07: these two were siblings in this view tree, and the 1:1 and
            // group call screens are full-screen covers UIKit presents ABOVE the tree. With a call
            // screen up, the switcher showed the call (names, video) and the call screen stayed
            // usable on top of the App Lock screen. They are now drawn in a window above every
            // presentation (`PrivacyShield`, driven by `shieldMode`); the copies here are only the
            // fallback for a moment with no window scene to put that window in.
            if !shieldInWindow {
                if shieldMode == .blank { PrivacyShield.blankView(dark: scheme == .dark) }
                // App Lock overlay.
                if locked { LockScreen { authenticate() } }
            }
        }
        .onChange(of: shieldMode) { _, mode in applyShield(mode) }
        .onChange(of: scheme) { _, _ in if shieldInWindow { applyShield(shieldMode) } }
        .task { await route() }
        // PREVIEW ONLY (Debug builds — Appetize): a fresh preview account is empty, so seed a demo
        // story once we reach the main app, so the Story feature (and the viewers swipe) is testable
        // in the browser. Stripped from TestFlight/App Store (Release), so real users never see it.
        .onChange(of: phase) { _, new in
            // The keyboard leaves with the page that raised it (owner 2026-10-19: after logging in
            // it stayed up over the chat list, then left an empty band there).
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
            #if DEBUG
            if new == .main && !DemoMode.active { Task { await seedPreviewStoryIfNeeded() } }
            #endif
            // 2026-09-24 decision D4: a profile link opened before sign-in finished.
            if new == .main { openPendingUserLink() }
            if new == .welcome, let text = AccountDeletionNotice.pending {
                AccountDeletionNotice.pending = nil
                withAnimation(.snappy) { deletionBanner = text }
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    withAnimation(.easeOut) { if deletionBanner == text { deletionBanner = nil } }
                }
            }
        }
        .overlay(alignment: .top) {
            if let deletionBanner {
                Label(deletionBanner, systemImage: "calendar.badge.clock")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
                    .padding(.top, 8)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { withAnimation(.easeOut) { self.deletionBanner = nil } }
            }
        }
        // …and one opened while already inside the app.
        .onChange(of: AppRouter.shared.pendingUserHandle) { _, handle in
            if handle != nil, phase == .main { openPendingUserLink() }
        }
        // Bug hunt J-41 and J-19, in their own modifier: one more chained call made this body too
        // big for the compiler to type-check in time.
        .modifier(RoundThreeHooks(locked: locked, phase: $phase))
        .onAppear {
            if lockEnabled { locked = true; authenticate() }
            applyShield(shieldMode)   // audit M-098: a launch straight into the background (a call push)
        }
        // Remote sign-out: our own device record was deleted from another phone. Same teardown
        // as tapping Sign Out here, then back to the front door with a word about why.
        .onChange(of: devices.revoked) { _, revoked in
            guard revoked else { return }
            // Read before the teardown, which resets it.
            let overLimit = DeviceRegistry.shared.refusedForLimit
            let newPhone = DeviceRegistry.shared.replacedByNewPhone
            lostOnSignOut = SessionWipe.unsentSummary()
            Task {
                await DeviceRegistry.shared.performRevokedSignOut(wipeHistory: !overLimit && !newPhone)
                await route()
                endedBySuspension = false
                endedByDeviceLimit = overLimit
                endedByNewPhone = newPhone
                showRevokedNotice = true
            }
        }
        // 2026-09-28 (see `SessionRecovery`): the server refused this phone and a fresh token says
        // this sign-in has not entered the two-step password. The same door a new sign-in stops at,
        // instead of an app whose every read is refused.
        .onReceive(NotificationCenter.default.publisher(for: SessionRecovery.needsTwoStep)) { _ in
            // Owner, 2026-10-08: a phone that re-confirmed who it is and whose server renew failed
            // has a pending renew; finishing it lets this phone back in without the password page.
            // Only when that is not possible does the password page come up.
            Task { @MainActor in
                if await TwoStepGate.retryPendingRenew() {
                    // The token was refreshed inside the renew; every listener owner re-attaches.
                    NotificationCenter.default.post(name: SessionRecovery.recovered, object: nil)
                    return
                }
                if phase == .main || phase == .notifications { phase = .twoStep }
            }
        }
        .task { TwoStepGate.startPendingRenewWatch() }   // once; the watch guards itself
        // …and when there is no session left at all (Firebase signs out by itself when it was
        // revoked or the account disabled): the teardown of a sign-out from another device, then
        // the front door, instead of a signed-in-looking app that can do nothing.
        .onReceive(NotificationCenter.default.publisher(for: SessionRecovery.sessionEnded)) { note in
            let suspended = SessionRecovery.endedBySuspension(note)
            let forGood = SessionRecovery.endedForGood(note)
            lostOnSignOut = SessionWipe.unsentSummary()
            Task {
                await DeviceRegistry.shared.performRevokedSignOut(wipeHistory: forGood, forGood: forGood)
                await route()
                endedBySuspension = suspended
                endedByDeviceLimit = false
                endedByNewPhone = false
                showRevokedNotice = true
            }
        }
        .alert(endedBySuspension ? "Account suspended"
               : endedByNewPhone ? "Logged in on another phone"
               : endedByDeviceLimit ? "Too many devices" : "Logged out", isPresented: $showRevokedNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            let reason: String = endedBySuspension
                 ? "This account can't be used right now. If you think this is a mistake, contact us at fariin.com/help."
                 : endedByNewPhone
                 ? "Your account was logged in on another phone, so it was logged out here. Fariin works on one phone at a time. To use it here again, log in."
                 : endedByDeviceLimit
                 ? "Your account is already logged in on \(DeviceRegistry.maxDevices) devices. On one of them, open Settings > Devices and log out a device you no longer use, then log in here again."
                 : "This device was logged out from another device."
            // Queued messages and drafts were wiped with the session: say so, never silently.
            if let lost = lostOnSignOut {
                Text(reason + " " + lost + " on this phone could not be kept.")
            } else {
                Text(reason)
            }
        }
        // 2026-09-24 fix-all #167: see `openPendingUserLink`.
        .alert(userLinkAlert ?? "", isPresented: Binding(get: { userLinkAlert != nil },
                                                         set: { if !$0 { userLinkAlert = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .onChange(of: scenePhase) { _, new in
            if new == .background {
                backgroundedAt = Date()
                if lockEnabled, lockDelay == 0 { locked = true }   // immediate lock
            }
            if new == .active {
                ChatBackupScheduler.runIfDue()   // daily chat backup on Wi-Fi (switched off until ready)
                // Re-lock only if Fariin was in the background longer than the grace period.
                if lockEnabled, !locked, let t = backgroundedAt,
                   lockDelay > 0, Date().timeIntervalSince(t) >= Double(lockDelay) {
                    locked = true
                }
                // Only a return from the BACKGROUND asks again (audit, 2026-09-24). The Face ID
                // sheet makes the app inactive and then active without ever backgrounding it, so
                // cancelling the prompt used to raise a fresh one at once, forever. After a
                // cancel the Unlock button is the way back in.
                let cameFromBackground = backgroundedAt != nil
                backgroundedAt = nil
                if locked, cameFromBackground { authenticate() }
                SiriCalls.appLocked = locked   // a held Siri or Recents call starts now if unlocked (J-41)
            }
        }
    }

    /// audit M-098, 2026-10-07: puts the lock or the blank in the shield window, or takes it down.
    private func applyShield(_ mode: PrivacyShield.Mode) {
        let dark = scheme == .dark
        switch mode {
        case .none:
            PrivacyShield.shared.hide()
            shieldInWindow = false
        case .blank:
            shieldInWindow = PrivacyShield.shared.show(PrivacyShield.blankView(dark: dark), dark: dark)
        case .lock:
            shieldInWindow = PrivacyShield.shared.show(LockScreen { authenticate() }, dark: dark)
        }
    }

    private func authenticate() {
        // ONE PROMPT AT A TIME (audit, 2026-09-24). The Face ID sheet itself takes the app to
        // inactive and back to active, and `.onChange(of: scenePhase)` calls this on every return
        // to active while `locked` is still true (the success hops to main a beat later). The cold
        // launch also fired it twice (onAppear + the first active). A second evaluatePolicy over a
        // live one cancels it or stacks a second prompt, so unlocking could loop.
        guard !authenticating else { return }
        authenticating = true
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            authenticating = false
            locked = false; return   // no passcode/biometrics set up — don't lock the user out
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Fariin") { ok, _ in
            DispatchQueue.main.async { authenticating = false; if ok { locked = false } }
        }
    }

    /// L-29: the way out of Create your profile (a wrong Google or Apple pick), as Restore has.
    private func logOutFromOnboarding() {
        Task {
            guard await SessionWipe.gateSignOut({ await AuthService.shared.abandonSession() }) else { return }
            await route()
        }
    }

    /// Ask Apple for an age band. ONE CALLER ONLY: the end of onboarding, i.e. the moment an account
    /// is created. See the ⚠️ at that call site for why it is not asked anywhere else.
    ///
    /// `hasAnswer` still guards it, and that is not belt-and-braces: onboarding can be completed
    /// more than once on a device that has held more than one account, and a decline must survive
    /// that. `.declined` counts as answered on purpose — Apple's "never share" is set by a parent,
    /// so re-asking would nag exactly the families most careful about their children.
    ///
    /// Not awaited by anything and its result is not read yet, which is honest rather than
    /// incomplete: knowing somebody is 12 changes nothing until the protections exist. Those are the
    /// same switches as the search-privacy work and land with it.
    private func askAgeOnce() async {
        guard !AgeCheck.hasAnswer else { return }
        // A beat after onboarding hands over, so Apple's sheet does not collide with the transition
        // into the app. Manners, not a race fix: two modals arriving on the same frame is how a
        // finished sign-up ends up feeling broken.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await AgeCheck.ask()
    }

    private func route() async {
        // Owner 2026-11-07 (build 1121): logging out and into another account sometimes stayed on the
        // logo for good. The awaits below include Firestore reads with no limit (the cache read in
        // `loadCachedMine`, the server read in `loadMine`), and the log out / log in pair closes and
        // reopens every Firestore stream, which is the moment the client's worker can stop for good
        // (see FirestoreHub). Each call gets a number so a newer route() supersedes a stuck one, and a
        // watchdog leaves the logo after `bootWatchdogSeconds` whatever the stuck read is doing.
        routeSeq &+= 1
        let seq = routeSeq
        // SIGNIN# (owner 2026-11-29): the route() right after a sign-in logs each step with the ms
        // since the sign-in screen handed over; an ordinary launch logs nothing here.
        let signInMark = SignInTrace.takeRouteMark()
        func signInStep(_ name: String) {
            if let signInMark { SignInTrace.log("route \(name) ms=\(SignInTrace.ms(signInMark))") }
        }
        phase = .loading
        startBootWatchdog(seq)
        await AuthService.shared.bootstrap()   // adopts an existing session, creates nothing
        signInStep("bootstrap signedIn=\(AuthService.shared.isSignedIn)")
        // Signed out (fresh install, or after sign-out) → the account doors. Existing
        // anonymous testers still have their session, so they never see this screen.
        guard AuthService.shared.isSignedIn else {
            phase = .welcome
            return
        }
        // THE ABANDONED SIGN-UP. Force-quitting on the code screen leaves a live session attached to
        // an address nobody has proved, because createUser signs you in before the proof happens.
        // Catch it here and finish the errand instead of letting the app open.
        //
        // DELIBERATELY THE CACHED FLAG, with no `reload()`. Everything above this line is on the
        // launch path, which must never wait on the network: offline, one awaited server call stalls
        // the whole boot for around ten seconds. The cached copy is refreshed the moment a code is
        // spent (see LoginCodeView.verify), so the only way it is wrong is stale-false, which costs
        // one extra code screen rather than a silent skip. Wrong in the safe direction.
        if let unproven = AuthService.shared.unprovenEmailCached {
            phase = .proveEmail(unproven)
            return
        }
        // 2026-09-24 decision D1: a sign-in on a two-step account that has not entered the additional
        // password stops here. Local token read with a short timeout (boot path); `nil` means the
        // token did not arrive in time, and the cached path below asks again in the background.
        let twoStepAnswer = await TwoStepGate.needsPassword()
        signInStep("twoStep answer=\(twoStepAnswer.map { String($0) } ?? "none")")
        guard seq == routeSeq else { return }   // a newer route() owns the screen now
        if twoStepAnswer == true {
            phase = .twoStep
            return
        }
        // Returning user: boot INSTANTLY from the on-disk cache (the the reference app model).
        // Launch must never wait on the network — offline, each awaited server call
        // below stalls ~10s on its timeout (a measured 11s cold start). ensureReady
        // is Keychain-only now, so the whole fast path is local.
        // 2026-09-24 audit: a cached profile with a handle but NO NAME takes the slow path below, whose
        // `ready` check sends it back to onboarding (see there).
        // The photo cache lists its folder in the background when first touched; start that now, so
        // the list is usually in before the first avatar asks (owner 2026-11-30, `DiskImageCache.seeded`).
        _ = DiskImageCache.shared
        let hasCachedProfile = await ProfileStore.shared.loadCachedMine()
        signInStep("cachedProfile found=\(hasCachedProfile)")
        guard seq == routeSeq else { return }
        if hasCachedProfile,
           ProfileStore.shared.me?.name.trimmingCharacters(in: .whitespaces).isEmpty == false {
            // ⚠️ THE SERVER CHECK CAME OFF THE BOOT PATH, AND THE TWO LINES ABOVE ARE WHY.
            //
            // This asked the server whether the account is pending deletion, and awaited it, three
            // lines under a comment that says launch must never wait on the network. It is an
            // ordinary `getDocument()`, so it is server-FIRST: on a bad connection it sits on its own
            // timeout — the same ~10s stall that comment was written about — and every launch paid
            // it, for a state almost nobody is in.
            //
            // The reason it was server-first is real and is kept: the deletion may have been
            // scheduled on ANOTHER device, and this phone's cache would happily let them in. So the
            // question is still asked, just not in front of the door. The cached answer routes
            // instantly, and the server's answer arrives a moment later and routes then — the
            // difference is a second or two inside an account that is being deleted anyway, against
            // a ten-second white screen for everybody else.
            // 2026-09-24 audit: no `due > Date()`. That compared the server's date with the PHONE's
            // clock, so a phone set ahead walked a still-scheduled account straight into the app,
            // with no sign of the countdown and no way to cancel it before the purge. The profile
            // still existing IS the server's answer that the purge has not run; the date is only
            // for the screen to show.
            if let due = ProfileStore.shared.me?.deletionScheduledFor {
                phase = .restore(handle: ProfileStore.shared.me?.handle ?? "", due: due)
                return
            }
            try? await Crypto.shared.ensureReady()
            guard seq == routeSeq else { return }
            Push.register(); Push.saveVoipToken()
            DeviceRegistry.shared.start()   // record this phone in Settings › Devices, and watch for a remote sign-out
            startOfficialChannel()
            // App Store screenshot mode (debug only): demo chats alone, before the list is drawn.
            if DemoMode.storeShots {
                DemoMode.setChats(true)
                ConversationsRepository.shared.refreshForDemo()
            }
            // A local settings read, no network: the explainer only for a phone never asked.
            let explain = await Push.needsExplainer()
            guard seq == routeSeq else { return }
            phase = explain ? .notifications : .main
            signInStep("open cached explain=\(explain)")
            Task {   // background refresh + key self-heal, off the boot path
                // 2026-09-24 decision D1: the two-step answer the boot path timed out on. Before the
                // deletion check, because a locked token cannot read the profile that check reads.
                if twoStepAnswer == nil, await TwoStepGate.needsPassword(timeout: 20) == true {
                    phase = .twoStep
                    return
                }
                // The server's word on a deletion scheduled from another device (see above). First,
                // because it is the one answer that changes which screen you should be looking at.
                if let due = await ProfileStore.shared.scheduledDeletionDate() {
                    phase = .restore(handle: ProfileStore.shared.me?.handle ?? "", due: due)
                    return
                }
                await ProfileStore.shared.loadMine()
                await Crypto.shared.publishPublicKey()
                await AuthService.shared.retryEmailReconcileIfPending()   // bug hunt J-17
                // Send anything an app kill left queued, whatever chat it belongs to — the queue's
                // own contract. Until now it only re-drove when that exact chat was reopened.
                await SendQueue.drainAll()
            }
            return
        }
        // First run (nothing cached yet): the original network path decides
        // onboarding vs main, and publishes the key once the profile doc exists —
        // self-heals accounts that failed to publish on a first launch (otherwise
        // others can never message them: "hasn't set up encryption yet").
        try? await Crypto.shared.ensureReady()
        signInStep("keys ready")
        // 2026-11-07 (log out, then log in to another account): on a swapped Firestore client the
        // sign-in reaches the fresh app's Auth a moment later (FirestoreHub.mirrorAuth). Read before
        // that and the profile read is refused, `me` stays nil, and an existing account was sent to
        // onboarding. So wait for it, at most 3 s; no swap = no wait.
        let signedUid = AuthService.shared.uid
        var authMirrored = true
        if let signedUid { authMirrored = await FirestoreHub.waitForMirroredAuth(signedUid) }
        signInStep("authMirror ok=\(authMirrored)")
        guard seq == routeSeq else { return }
        if !authMirrored { DiagLog.add("BOOT: fresh client's sign-in not there after 3s, profile read may be refused") }
        await ProfileStore.shared.loadMine()
        signInStep("profile read found=\(ProfileStore.shared.me != nil) failed=\(ProfileStore.shared.myReadFailed())")
        // The watchdog may have opened the app while this read hung; a later route() (log out, or
        // another sign-in) owns the screen then and this answer is stale.
        guard seq == routeSeq else { return }
        // ⛔ PUBLISHING IS NOT ON THE BOOT PATH — owner, 2026-09-11: "when I create a new account,
        // then open the app, the chat app freezes for seconds, and if I touch anywhere nothing
        // works". Also why the Stories tab had no My Story card and the chat list was blank: on
        // this branch NOTHING has started listening yet, so there is no data and nothing to answer
        // a touch — the app is simply still on the boot path.
        //
        // ⚠️ THE RETURNING-USER BRANCH ALREADY LEARNED THIS AND THIS ONE NEVER DID. Look at the
        // cached path a few lines up: it starts the listeners, sets `phase = .main`, and only THEN
        // opens a `Task` for `loadMine` + `publishPublicKey` + `drainAll`, under a comment that
        // calls them "background refresh + key self-heal, off the boot path" and warns about "a
        // ten-second white screen for everybody else". The first-run path awaited both of those
        // network calls IN FRONT of the door, which is the white screen that comment is about,
        // arriving for the one person who has never seen the app before.
        //
        // ⚠️ `loadMine` HAS TO STAY, and that is the whole reason this is a move rather than a
        // deletion: `ready` below is "does this account have a handle", which is read straight out
        // of the profile it fetches. It decides onboarding against main, so the door genuinely
        // cannot open before it answers. Publishing the public key decides nothing here — it is
        // fire-and-forget by `initKeys`'s own description — so it costs a whole round trip in front
        // of a screen for nothing.
        Task { await Crypto.shared.publishPublicKey() }
        // 2026-09-24 audit: no device-clock comparison here either (see the cached path above).
        if let due = ProfileStore.shared.me?.deletionScheduledFor {
            phase = .restore(handle: ProfileStore.shared.me?.handle ?? "", due: due)
            return
        }
        // 2026-09-24 audit: the NAME too. Onboarding claims the handle (a server transaction) and
        // THEN writes the name, as two steps; an app killed between them left a handle with no name,
        // and a handle alone read as "finished", so that account lived with a blank name for ever.
        // Onboarding prefills the handle it already owns, so the way back costs one field.
        let ready = ProfileStore.shared.me?.handle.isEmpty == false
            && ProfileStore.shared.me?.name.trimmingCharacters(in: .whitespaces).isEmpty == false
        // No profile, but read before the sign-in reached the fresh client: that nil is a refused
        // read, not "no account yet". Unknown is not onboarding: open the app and read it again
        // once the sign-in is there (`refetchAfterMirror`).
        // L-10: so is a read that got no answer from the server (a new iPhone on a bad line): an
        // existing account must not land on Create your profile and be renamed by Continue.
        let unknown = (!authMirrored || ProfileStore.shared.myReadFailed()) && ProfileStore.shared.me == nil
        if ready || unknown {
            // "Demo chats" survives a restart like any other setting. Rebuilt HERE rather than
            // inside the repository because building the rows needs the main actor and a uid, and
            // this is the first point in the launch where both are true.
            if DemoMode.isAvailable, UserDefaults.standard.bool(forKey: "demoChats") || DemoMode.storeShots {
                await MainActor.run {
                    DemoMode.setChats(true)
                    ConversationsRepository.shared.refreshForDemo()
                }
            }
            Push.register(); Push.saveVoipToken()   // notifications + VoIP token now that we're signed in
            DeviceRegistry.shared.start()
            startOfficialChannel()
            Task { await SendQueue.drainAll() }   // queued sends from a previous run (see drainAll)
        }
        if !ready && !unknown {
            phase = .onboarding
            signInStep("open onboarding")
        } else {
            let explain = await Push.needsExplainer()
            guard seq == routeSeq else { return }
            phase = explain ? .notifications : .main
            signInStep("open fresh ready=\(ready) unknown=\(unknown) explain=\(explain)")
            if unknown, let signedUid { refetchAfterMirror(seq, uid: signedUid) }
        }
    }

    /// route() opened the app on an unknown profile (the read went out before the sign-in reached
    /// the fresh client). Read it again once the sign-in is there. Only an answer read WITH the
    /// sign-in may still send a new account to onboarding.
    private func refetchAfterMirror(_ seq: Int, uid: String) {
        Task { @MainActor in
            guard await FirestoreHub.waitForMirroredAuth(uid, timeout: 30) else {
                DiagLog.add("BOOT: fresh client's sign-in still not there after 30s, profile left unknown")
                return
            }
            guard seq == routeSeq, AuthService.shared.uid == uid else { return }
            await ProfileStore.shared.loadMine()
            guard seq == routeSeq, AuthService.shared.uid == uid else { return }
            // L-10: still no answer from the server: read again a little later, never onboarding.
            var tries = 0
            while ProfileStore.shared.me == nil, ProfileStore.shared.myReadFailed(), tries < 20 {
                tries += 1
                try? await Task.sleep(nanoseconds: UInt64(min(30, 3 * tries)) * 1_000_000_000)
                guard seq == routeSeq, AuthService.shared.uid == uid else { return }
                await ProfileStore.shared.loadMine()
                guard seq == routeSeq, AuthService.shared.uid == uid else { return }
            }
            guard !ProfileStore.shared.myReadFailed() || ProfileStore.shared.me != nil else { return }
            let ready = ProfileStore.shared.me?.handle.isEmpty == false
                && ProfileStore.shared.me?.name.trimmingCharacters(in: .whitespaces).isEmpty == false
            if !ready, phase == .main || phase == .notifications {
                phase = .onboarding
            }
        }
    }

    /// How long the logo may stay up once route() has started (auth is known by then: `bootstrap`
    /// only reads the current user). On a working client every step answers well inside that, so 8 s
    /// almost always means a read hung.
    private static let bootWatchdogSeconds: Double = 8

    /// Owner 2026-11-07: the safety net under route(). If the same route() call still holds the logo
    /// after `bootWatchdogSeconds`, it is waiting on a Firestore client that has stopped. Signed in:
    /// the client is reported stuck (SessionRecovery swaps in a fresh one, and every listener started
    /// here re-attaches to it on `FirestoreHub.swapped`), the same services route()'s ready branch
    /// starts are started, and the app opens. Nobody signed in: the log in screen. The stuck route()
    /// may still answer later; its answer (onboarding, restore, two-step) then replaces this one.
    private func startBootWatchdog(_ seq: Int) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.bootWatchdogSeconds * 1_000_000_000))
            guard seq == routeSeq, phase == .loading else { return }
            guard !DemoMode.active, let uid = AuthService.shared.uid else {
                DiagLog.add("BOOT: logo for \(Int(Self.bootWatchdogSeconds))s with nobody signed in, log in screen")
                phase = .welcome
                return
            }
            DiagLog.add("BOOT: logo for \(Int(Self.bootWatchdogSeconds))s after sign-in, opening the app anyway")
            // Probes with a cache read (disk only): silent for 3 s means the client is stuck, and the
            // probe hands it to SessionRecovery.noteWedged, which swaps in a fresh client. A slow but
            // working client (offline first launch) answers and is left alone.
            DiagLog.snapshot("boot stuck on the logo")
            Push.register(); Push.saveVoipToken()
            DeviceRegistry.shared.start()
            startOfficialChannel()
            phase = .main
            // The profile read that hung belongs to the stuck client: read it again on the fresh one.
            // Bounded: with no swap inside 30 s the client was slow, not stuck, and this gives up, so a
            // much later swap (another account, another route) never runs a stale reload.
            Task { @MainActor in
                let swapped = await withTaskGroup(of: Bool.self) { group -> Bool in
                    group.addTask {
                        for await _ in NotificationCenter.default.notifications(named: FirestoreHub.swapped) { return true }
                        return false
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        return false
                    }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
                guard swapped, seq == routeSeq, AuthService.shared.uid == uid else { return }
                await ProfileStore.shared.loadMine()
                await SendQueue.drainAll()
            }
        }
    }

    /// The official channel, the admin permissions that decide whether the compose screens exist, the
    /// one piece of config the "Update Now" button needs, and the limits the server sets. All four
    /// are cheap listeners on small documents, and all four must be running before the chat list
    /// draws its first frame — the channel is a row in that list.
    /// 2026-09-24 decision D4: opens a kept profile link (AppRouter.pendingUserHandle) once, now that
    /// there is a session. The same lookup KulanApp.handleDeepLink used to run straight away.
    private func openPendingUserLink() {
        openPendingStoryAndPost()
        guard let handle = AppRouter.shared.pendingUserHandle else { return }
        AppRouter.shared.pendingUserHandle = nil
        let maybeGroup = AppRouter.shared.pendingUserHandleIsName
        AppRouter.shared.pendingUserHandleIsName = false
        guard !DemoMode.active else { return }
        Task { @MainActor in
            // L-48: a bare fariin.com/<name> tapped before sign-in may be a public group or channel.
            if maybeGroup, Flags.groupsEnabled, case .group(let cid) = await GroupDirectory.resolve(handle) {
                GroupDirectory.open(cid: cid, name: handle)
                return
            }
            // 2026-09-24 fix-all #167: a dead link (renamed, deleted, mistyped) used to do nothing at
            // all. It now says so, in the QR scanner's words.
            // 2026-10-18 owner ("it takes a moment to open the chat"): through the card door, which
            // opens the chat right after the lookup and writes the conversation behind it.
            if !(await ProfileCardDoor.open(handle, push: false)) {
                userLinkAlert = "No Fariin user found"
            }
        }
    }

    /// L-48: a story or channel post link tapped before sign-in, opened now the app is on its main screen.
    private func openPendingStoryAndPost() {
        let router = AppRouter.shared
        guard !DemoMode.active else { return }
        if let id = router.pendingStoryId {
            let handle = router.pendingStoryHandle
            router.pendingStoryId = nil
            router.pendingStoryHandle = nil
            Task { @MainActor in _ = await StoryDoor.openLink(storyId: id, handle: handle) }
        }
        if let target = router.pendingPostLink {
            router.pendingPostLink = nil
            guard Flags.groupsEnabled else { return }
            Task { @MainActor in _ = await ChannelPostLink.open(target, push: false) }
        }
    }

    @State private var deferredStories: Task<Void, Never>?

    private func startOfficialChannel() {
        OfficialChannelStore.shared.start()
        AdminStore.shared.start()
        OfficialConfig.shared.start()
        // The official story and hidden-notification cleanup can wait for the
        // initial chat list. Live policy, account and audience checks stay immediate.
        let session = AuthService.shared.uid
        deferredStories?.cancel()
        deferredStories = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let session, AuthService.shared.uid == session else { return }
            OfficialStories.shared.refresh()
            await StoryNotifyStore.shared.sweepHidden()
        }
        // The server's copy of every limit the app enforces. Cheapest of the lot — one document,
        // usually a handful of numbers — and it has to be running before Add Story can be pressed,
        // because that button asks it whether there is any allowance left before it opens anything.
        AppLimits.shared.start()
        // owner 2026-10-18: the admin panel's Message Requests / Chat Key switches, LIVE (MsgPolicy).
        MsgPolicy.shared.start(uid: AuthService.shared.uid ?? "")
        // The owner's feature switches (config/features). Saved for the NEXT launch; see RemoteFeatures.
        RemoteFeatures.shared.start()
        // The sticker library host and the video sticker switches (config/stickers, 2026-12-01).
        StickerConfig.shared.start()
        // This account's flags and limits from getAppConfig, plus the config/epoch listener.
        ConfigClient.shared.start(uid: AuthService.shared.uid ?? "")
        // Fariin Plus (contract v1): this account's plusState; answers visible:false for everyone the
        // server does not let see it, and then nothing of Plus appears.
        PlusStore.shared.start(uid: AuthService.shared.uid ?? "")
        // The story audiences, for the same reason: the share sheet opens on a tap and must already
        // know what to draw. It starts from its own disk mirror, so this listener is a correction
        // rather than a load — see StoryAudienceStore.
        StoryAudienceStore.shared.start(uid: AuthService.shared.uid ?? "")
        // ⚠️ AND GLOW, BESIDE IT, FOR THE SAME REASON — the Glowers audience is one of the rows in
        // that sheet and its people ARE this listener's answer. Started here rather than lazily on
        // the Stories tab: an audience that resolves before its own data has landed posts to
        // nobody, and `resolveAudience` treats an empty set as an accepted post.
        GlowService.shared.start(uid: AuthService.shared.uid ?? "")
        // ⛔ AND THE STORIES THEMSELVES — owner, 2026-09-30: after signing out and back in, his own
        // story on My Profile did nothing when tapped until he had opened the Stories tab once.
        // The repository's listeners were attached by its first `load()`, and the only callers of
        // that were the Stories tab's own views, so on every other tab `mine` was nil (the tap's
        // guard) and nothing refreshed. Attached here, they are live from sign-in on every tab;
        // `load()` re-attaches by itself when the account changes and is a cheap regroup otherwise.
        Task { await StoriesRepository.shared.load() }
    }

    #if DEBUG
    // Seed one demo story on a fresh PREVIEW account (Appetize) so the app isn't empty and the Story
    // viewer / swipe-up can be tried. Debug-only: never compiled into the Release (TestFlight/App Store) build.
    private func seedPreviewStoryIfNeeded() async {
        await StoriesRepository.shared.load(force: true)
        guard StoriesRepository.shared.mine?.stories.isEmpty ?? true else { return }   // seed once
        guard let data = Self.makeDemoStoryImage() else { return }
        StoriesService.shared.postStoryBackground(image: data, caption: "Demo story — swipe up to see viewers")
    }

    private static func makeDemoStoryImage() -> Data? {
        let size = CGSize(width: 1080, height: 1920)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            let cg = ctx.cgContext
            let colors = [UIColor.systemPurple.cgColor, UIColor.systemBlue.cgColor] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let text = "Demo\nStory" as NSString
            let p = NSMutableParagraphStyle(); p.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 140, weight: .heavy),
                .paragraphStyle: p,
            ]
            text.draw(in: CGRect(x: 0, y: size.height/2 - 180, width: size.width, height: 400), withAttributes: attrs)
        }
        return img.jpegData(compressionQuality: 0.85)
    }
    #endif
}

// Full-screen lock shown when App Lock is on.
struct LockScreen: View {
    var onUnlock: () -> Void
    @Environment(\.colorScheme) private var scheme
    /// 2026-09-24 audit: this was a Face ID glyph on every phone. The Settings rows were already
    /// corrected to "Face ID, Touch ID or your passcode"; the lock itself shows what this phone has.
    private var unlockIcon: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)   // fills biometryType
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        default: return "lock.open.fill"   // passcode only (or a type this build does not name)
        }
    }
    var body: some View {
        ZStack {
            Theme.bg(scheme == .dark).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary)
                Text("Fariin is locked").font(.headline)
                Button { onUnlock() } label: {
                    // `Color.accentColor` is the app's `.primary` tint, so this capsule is WHITE at
                    // night. A hardcoded white label left the lock screen showing an empty pill,
                    // which is the worst screen in the app to lose a button on.
                    Label("Unlock", systemImage: unlockIcon).font(.body.weight(.semibold))
                        .padding(.horizontal, 24).frame(height: 48)
                        .background(Color.fariinAction, in: Capsule())
                        .foregroundStyle(Theme.onAccent(scheme == .dark))
                }
            }
        }
    }
}

/// audit M-098, 2026-10-07: the App Lock screen and the app-switcher blank, drawn in a window of
/// their own one level above everything the app has on screen. The call screens are full-screen
/// covers presented above the root view, so anything drawn INSIDE the root view (where these used
/// to be) sat under them. A window above the app's own window sits above every presentation in it.
/// Never made key, so the composer keeps its first responder; the lock is still tappable.
@MainActor
final class PrivacyShield {
    static let shared = PrivacyShield()
    private init() {}

    enum Mode: Equatable { case none, blank, lock }

    private var window: UIWindow?

    /// The switcher blank: the app background with a lock glyph (what RootView always drew).
    static func blankView(dark: Bool) -> some View {
        Theme.bg(dark).ignoresSafeArea()
            .overlay(Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary))
    }

    /// Shows `content` above every window. False when there is no window scene to put it in, and
    /// the caller then draws it in its own tree as before.
    @discardableResult
    func show<V: View>(_ content: V, dark: Bool) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.windows.contains { $0.isKeyWindow } })
                ?? scenes.first(where: { !$0.windows.isEmpty }) else { return false }
        let own = window ?? CMNonKeyWindow(windowScene: scene)   // can never become key
        if own.windowScene !== scene { own.windowScene = scene }
        // Measured, not a constant (the same way CMContextMenu places its window above the keys):
        // one above the highest window on screen, never below the alert level.
        var top = UIWindow.Level.alert.rawValue
        for w in scene.windows where w !== own && !w.isHidden { top = max(top, w.windowLevel.rawValue) }
        own.windowLevel = UIWindow.Level(rawValue: top + 1)
        own.frame = scene.coordinateSpace.bounds
        own.backgroundColor = .clear
        // The user's Appearance choice is applied to the app's own window, not to the system, so
        // a new window has to be told it.
        own.overrideUserInterfaceStyle = dark ? .dark : .light
        let host = UIHostingController(rootView: AnyView(content.environment(\.colorScheme, dark ? .dark : .light)))
        host.view.backgroundColor = .clear
        host.view.accessibilityViewIsModal = true   // VoiceOver stays on the lock, not the call under it
        own.rootViewController = host
        own.isHidden = false   // not makeKeyAndVisible: see the type's note
        own.layoutIfNeeded()   // drawn now, before the switcher takes its snapshot
        window = own
        return true
    }

    func hide() {
        guard let own = window else { return }
        window = nil
        own.isHidden = true
        own.rootViewController = nil
    }
}

/// 2026-09-24 fix-all (onboarding photo): a picked image waiting for the cropper.
private struct OnboardingCropItem: Identifiable { let id = UUID(); let image: UIImage }

/// The username box's answer as ONE ring (owner, 2026-10-17): a thin grey track with an arc running
/// round it while the server is asked, then the arc closes into a full green circle with a tick
/// drawing itself in, or a red one with a cross. The same ring the whole time, so the answer reads
/// as the end of the wait rather than a different icon popping in.
/// Shared with the group and channel link page (GroupTypeView, 2026-10-31).
struct HandleCheckRing: View {
    enum Phase { case checking, free, taken }
    let state: Phase

    @State private var mark: CGFloat = 0

    private var tint: Color {
        switch state {
        case .checking: return Color.fariinAction
        case .free: return .green
        case .taken: return .red
        }
    }

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.14), lineWidth: 2.2)
            // ⛔ THE SPIN RUNS ON CORE ANIMATION, NOT A SWIFTUI repeatForever — 2026-10-17, build 959
            // watchdog kill (0x8BADF00D, "stuck (deadlock)"). iOS 26 draws a repeating SwiftUI shape
            // animation on its own AsyncRenderer thread, which took SwiftUI's update lock and waited
            // for a CALayer lock; main held that layer lock (keyboard suggestions for the Name field
            // laying out) and waited for SwiftUI's lock. A CABasicAnimation never touches that thread.
            if state == .checking {
                SpinningArc(color: UIColor(tint), lineWidth: 2.2, fraction: 0.28, period: 0.8)
            } else {
                Circle()
                    .trim(from: 0, to: 1)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .transition(.opacity)
            }
            Group {
                if state == .free {
                    TickShape().trim(from: 0, to: mark)
                        .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                        .frame(width: 9, height: 7)
                } else if state == .taken {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(tint)
                        .opacity(mark)
                }
            }
        }
        // 20pt, owner 2026-10-20 ("the check-mark is too big"): the size of the field's other icons.
        .frame(width: 20, height: 20)
        .animation(.easeOut(duration: 0.25), value: state)
        .onAppear { settle() }
        .onChange(of: state) { _, s in
            if s == .checking { mark = 0 }
            settle()
        }
        .accessibilityLabel(state == .checking ? "Checking" : state == .free ? "Available" : "Taken")
    }

    /// The mark draws in just after the ring has closed.
    private func settle() {
        guard state != .checking else { return }
        mark = 0
        withAnimation(.easeOut(duration: 0.25).delay(0.18)) { mark = 1 }
    }
}

/// A round-capped arc turning forever, driven by a CABasicAnimation on the layer (see the note in
/// `HandleCheckRing`): the render server runs it, so SwiftUI's async renderer never does.
struct SpinningArc: UIViewRepresentable {
    let color: UIColor
    let lineWidth: CGFloat
    let fraction: CGFloat
    let period: CFTimeInterval

    final class ArcView: UIView {
        let arc = CAShapeLayer()
        override init(frame: CGRect) {
            super.init(frame: frame)
            arc.fillColor = nil
            arc.lineCap = .round
            layer.addSublayer(arc)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            arc.frame = bounds
            let inset = arc.lineWidth / 2
            arc.path = UIBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset)).cgPath
        }
        /// A window move or app return strips layer animations; put the turn back.
        override func didMoveToWindow() { super.didMoveToWindow(); spin() }
        var period: CFTimeInterval = 0.8
        func spin() {
            guard window != nil, layer.animation(forKey: "spin") == nil else { return }
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = -CGFloat.pi / 2
            a.toValue = CGFloat.pi * 1.5
            a.duration = period
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            layer.add(a, forKey: "spin")
        }
    }

    func makeUIView(context: Context) -> ArcView {
        let v = ArcView()
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ v: ArcView, context: Context) {
        v.arc.strokeColor = color.cgColor
        v.arc.lineWidth = lineWidth
        v.arc.strokeEnd = fraction
        v.period = period
        v.setNeedsLayout()
        v.spin()
    }
}

struct TickShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.midY))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.38, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        return p
    }
}

struct OnboardingView: View {
    /// L-29: Log Out, for a wrong account picked at the front door.
    var onLogOut: @MainActor () -> Void = {}
    var onDone: () -> Void
    @State private var name = ""
    @State private var handle = ""
    // 2026-09-24 fix-all (onboarding photo)
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var cropCandidate: OnboardingCropItem?
    @State private var pickedAvatar: UIImage?
    @State private var pickedPoster: UIImage?
    @State private var saving = false
    @State private var error: String?
    private enum Field { case name, handle }
    @FocusState private var focus: Field?

    /// WHAT THE TICK MEANS. It used to mean "the format is legal", and it was drawn green, so a
    /// username somebody else already owns showed a confident green tick — and only after tapping
    /// Continue did the screen say "That username is taken". The tick promised something it had
    /// never checked.
    ///
    /// ON THE PRIVACY OF ASKING. Checking live means asking the server "does @x exist" as somebody
    /// types, which is an enumeration oracle if handle existence is a secret. Here it is not, and
    /// that was verified rather than assumed: ChatService.findByHandle already lets any signed-in
    /// person resolve any handle, which is how @search, the QR scanner and invite links work, and
    /// the users document carries no email and no phone — name, handle, about, photo, public key,
    /// privacy settings. So resolving a handle reveals a profile and nothing behind it, exactly as
    /// on the reference app, X or the reference app where usernames are public by design. This adds no new door.
    /// It does make scraping the namespace easier, and that exposure already exists via @search;
    /// real rate limiting would mean routing every lookup through a Cloud Function and paying a
    /// round trip on all of them. Worth writing down, not worth doing before launch.
    /// `unknown` (2026-09-24 audit): the check itself failed (offline, a timeout). It used to read as
    /// `free`, because findByHandle answers nil both for "nobody has it" and "could not ask", so the
    /// screen said "@x is available" about a name it never checked.
    enum HandleState: Equatable { case empty, invalid, checking, free, taken, unknown }

    @State private var handleState: HandleState = .empty
    @State private var checkTask: Task<Void, Never>?

    // ⛔ USERNAME IDEAS (owner, 2026-10-17, after a large app's sign-up): the box fills itself with a
    // FREE name made from the name being typed, so most people just press Continue; and a taken
    // name gets up to three free ones to tap. Built from the NAME, never the email: a username is
    // public, and one made from "mo.abdi1990@" would hand out the address.
    /// True once the person types in the username box themselves; from then on we never overwrite it.
    @State private var handleEdited = false
    /// The last value WE put in the box, so its onChange is not mistaken for typing.
    @State private var autoHandle: String?
    @State private var ideas: [String] = []
    @State private var ideaTask: Task<Void, Never>?

    /// Candidate usernames from a name or a taken username, in order of preference, all of a legal
    /// shape. Short ones are padded with digits to the minimum length ("Mo" -> mo_abdi, mo4821).
    static func handleIdeas(from raw: String) -> [String] {
        let alnum = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let words = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { String($0.filter { alnum.contains($0) }) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty, words.joined().contains(where: \.isLetter) else { return [] }
        let joined = words.joined()
        let under = words.joined(separator: "_")
        func pad(_ s: String) -> String {
            var s = s
            while s.count < Limits.usernameMinChars { s += String(Int.random(in: 0...9)) }
            return s
        }
        let cands: [String] = [joined, under,
                               joined + String(Int.random(in: 10...99)),
                               under + String(Int.random(in: 10...99)),
                               joined + String(Int.random(in: 100...999)),
                               joined + "_" + String(Int.random(in: 10...99))]
            .map { pad(String($0.prefix(Limits.usernameMaxChars))) }
        var seen = Set<String>()
        return cands.filter {
            ChatService.isValidHandle($0) && ChatService.handleShapeProblem($0) == nil && seen.insert($0).inserted
        }
    }

    /// Asks the server about candidates one by one (at most six calls) and returns the first free ones.
    private static func freeHandles(_ candidates: [String], want: Int) async -> [String] {
        var out: [String] = []
        for c in candidates.prefix(6) {
            if Task.isCancelled { break }
            if let r = try? await ChatService.checkHandleAvailable(c), r.available {
                out.append(c)
                if out.count == want { break }
            }
        }
        return out
    }

    /// Name typed, username untouched: fill the box with the first free idea after a pause.
    private func schedulePrefill() {
        guard !handleEdited else { return }
        ideaTask?.cancel()
        let source = name
        ideaTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            let free = await Self.freeHandles(Self.handleIdeas(from: source), want: 1)
            guard !Task.isCancelled, let pick = free.first else { return }
            await MainActor.run {
                guard !handleEdited, name == source else { return }
                autoHandle = pick
                handle = pick
            }
        }
    }

    /// The typed username is taken: offer up to three free ones made from it.
    private func scheduleAlternatives() {
        ideaTask?.cancel()
        let h = ChatService.sanitizeHandle(handle)
        ideaTask = Task {
            let cands = Self.handleIdeas(from: h).filter { $0.lowercased() != h.lowercased() }
            let free = await Self.freeHandles(cands, want: 3)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard ChatService.sanitizeHandle(handle) == h, handleState == .taken else { return }
                ideas = free
            }
        }
    }

    /// `unknown` may continue too: Continue asks the server anyway (claimUsername decides), and a
    /// check that failed once must not strand somebody whose connection has since come back.
    private var canContinue: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && (handleState == .free || handleState == .unknown) && !saving
    }

    /// One read of `usernames/{name}`. `.taken` when somebody else owns or holds it, `.free` when no
    /// document exists, nil when it cannot say (offline, or the name is mine): the callable decides.
    private static func quickHandleLookup(_ h: String) async -> HandleState? {
        do {
            let snap = try await ChatService.db.collection("usernames").document(h.lowercased()).getDocument()
            guard let nd = snap.data() else { return snap.metadata.isFromCache ? nil : .free }
            let owner = nd["uid"] as? String ?? ""
            if owner == ChatService.uid { return nil }
            return .taken
        } catch {
            return nil
        }
    }

    /// Debounced so it is one read per PAUSE rather than one per keystroke. The previous task is
    /// cancelled on every change, so a fast typist produces exactly one query, not eight.
    private func scheduleHandleCheck() {
        checkTask?.cancel()
        let h = ChatService.sanitizeHandle(handle)
        guard !h.isEmpty else { handleState = .empty; return }
        guard ChatService.isValidHandle(h) else { handleState = .invalid; return }

        handleState = .checking
        checkTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            // owner 2026-10-20: "Checking…" took too long. The callable below pays a cold start and
            // a round trip, so ask the name's own document first (one `get`, allowed by the rules).
            // A taken name answers right here; a missing document shows free at once, and the
            // callable still confirms it (reserved words, the 30-day hold) and can overrule it.
            let quick = await Self.quickHandleLookup(h)
            if let quick {
                guard !Task.isCancelled, ChatService.sanitizeHandle(handle) == h else { return }
                await MainActor.run { handleState = quick }
                if quick == .taken { return }
            }
            // 2026-09-24 audit: the SERVER's check, the one Settings' username editor already uses.
            // It throws when it cannot answer, so a failure is no longer "available", and it knows
            // what findByHandle cannot: a name released less than 30 days ago is still held, and
            // claimUsername refuses it. "Mine" is answered by the server as available.
            let answer: HandleState
            do {
                let r = try await ChatService.checkHandleAvailable(h)
                answer = r.available ? .free : ((r.reason == nil || r.reason == "taken") ? .taken : .invalid)
            } catch {
                // The quick read already answered; a callable that cannot be reached must not
                // turn that into "couldn't check".
                if quick != nil { return }
                answer = .unknown
            }
            guard !Task.isCancelled else { return }
            // Still typing? A late answer about an older string must not overwrite a newer one.
            guard ChatService.sanitizeHandle(handle) == h else { return }
            await MainActor.run { handleState = answer }
        }
    }

    var body: some View {
        // Last step of the sign-up flow, so it wears the flow's skin: pinned light, same
        // palette and pills as Welcome/Apple/Google/Email (see AuthFlowViews).
        ZStack {
            AuthPalette.page.ignoresSafeArea()
                .dismissesKeyboardOnTap()
            ScrollView {
                VStack(spacing: 0) {
                    Spacer().frame(height: 24)

                    // Live avatar preview: their initials + hashed color, exactly how they'll appear
                    // to everyone else. Fills in as they type, so the profile feels theirs immediately.
                    // 2026-09-24 fix-all (onboarding photo): OPTIONAL, on this same screen, the way
                    // the reference app's registration asks for a name and a picture together.
                    // Decision: not a separate step, so the quickest sign-up is exactly as short as
                    // before; the avatar and the line under it open the Settings flow's own picker
                    // and cropper, and the picture is set only once Continue has saved the profile.
                    // 2026-10-17 (owner: "super basic page, cheap"): the other sign-up pages' look.
                    // Bigger avatar with a camera badge that says "tap me" without a second button
                    // line, a 30pt title, and the sign-up page's white hairline fields.
                    Button { showPhotoPicker = true } label: {
                        Group {
                            if let pickedAvatar {
                                Image(uiImage: pickedAvatar).resizable().scaledToFill()
                                    .frame(width: 96, height: 96).clipShape(Circle())
                            } else {
                                AvatarView(name: name.isEmpty ? "?" : name, size: 96)
                            }
                        }
                        .overlay(Circle().strokeBorder(AuthPalette.hairline, lineWidth: 1))
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: pickedAvatar == nil ? "camera.fill" : "pencil")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.onFariinAction)
                                .frame(width: 30, height: 30)
                                .background(Color.fariinAction, in: Circle())   // one action colour
                                .overlay(Circle().strokeBorder(AuthPalette.page, lineWidth: 2.5))
                                .offset(x: 2, y: 2)
                        }
                        .animation(.easeOut(duration: 0.2), value: name)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pickedAvatar == nil ? "Add a photo" : "Change photo")
                    Text(pickedAvatar == nil ? "Add a photo (optional)" : "Tap to change")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.top, 10)

                    Text("Create your profile")
                        .font(.system(size: 30, weight: .bold)).foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 18)
                    // Carries the removed tour's last page: found by username, no number, no address book.
                    Text("Friends find you by your name and username. No phone number needed.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 6).padding(.horizontal, 12)

                    VStack(spacing: 14) {
                        field(icon: "person", focused: focus == .name) {
                            TextField("", text: $name,
                                      prompt: Text("Your name").foregroundStyle(.secondary))
                                .textInputAutocapitalization(.words)
                                .focused($focus, equals: .name)
                                .submitLabel(.next)
                                .onSubmit { focus = .handle }
                                .onChange(of: name) { schedulePrefill() }
                        }

                        field(icon: "at", focused: focus == .handle, invalid: handleState == .taken, accessory: {
                            // The tick now means AVAILABLE, which is what everybody already thought
                            // it meant. Monochrome: this flow has no colour in it but the avatar,
                            // and the shapes carry the meaning without needing any.
                            switch handleState {
                            case .empty:
                                EmptyView()
                            case .invalid:
                                Image(systemName: "circle.dashed")
                                    .foregroundStyle(.secondary).font(.system(size: 17))
                            case .checking, .free, .taken:
                                // One ring that spins while asking and closes into the answer
                                // (owner, 2026-10-17), instead of a spinner swapped for an icon.
                                HandleCheckRing(state: handleState == .checking ? .checking
                                                : handleState == .free ? .free : .taken)
                            case .unknown:
                                Image(systemName: "wifi.slash")
                                    .foregroundStyle(.secondary).font(.system(size: 15))
                            }
                        }) {
                            HStack(spacing: 2) {
                                TextField("", text: $handle,
                                          prompt: Text("username").foregroundStyle(.secondary))
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .focused($focus, equals: .handle)
                                    .submitLabel(.done)
                                    .onChange(of: handle) { _, v in
                                        let clean = ChatService.sanitizeHandle(v)
                                        if clean != v { handle = clean }
                                        // Our own fill is not typing. Clearing the box hands it back
                                        // to the name-based fill.
                                        if v != autoHandle { handleEdited = !v.isEmpty }
                                        ideas = []
                                        scheduleHandleCheck()
                                    }
                            }
                        }

                        // ONE line that answers whatever the current question is, rather than a
                        // fixed rule plus a separate error appearing somewhere else after a tap.
                        Group {
                            switch handleState {
                            case .taken:
                                Text(ideas.isEmpty
                                     ? "@\(ChatService.sanitizeHandle(handle)) is taken. Try adding a number."
                                     : "@\(ChatService.sanitizeHandle(handle)) is taken. These are free:")
                                    .foregroundStyle(.red)
                            case .free:
                                Text("@\(ChatService.sanitizeHandle(handle)) is available.")
                                    .foregroundStyle(.primary)
                            case .checking:
                                Text("Checking…").foregroundStyle(.secondary)
                            case .unknown:
                                Text("Couldn't check @\(ChatService.sanitizeHandle(handle)). Check your connection.")
                                    .foregroundStyle(.secondary)
                            case .empty, .invalid:
                                Text("Letters, numbers and _ only, \(Limits.usernameMinChars)–\(Limits.usernameMaxChars) characters.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4).padding(.top, -4)
                        .animation(.easeInOut(duration: 0.15), value: handleState)

                        // Free alternatives to a taken name, one tap each.
                        if handleState == .taken && !ideas.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(Array(ideas.enumerated()), id: \.element) { i, idea in
                                    Button {
                                        handleEdited = true
                                        handle = idea
                                    } label: {
                                        HStack {
                                            Text("@" + idea).font(.system(size: 17)).foregroundStyle(.primary)
                                            Spacer(minLength: 0)
                                            Image(systemName: "checkmark.circle")
                                                .font(.system(size: 17)).foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 18).frame(height: 50)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if i < ideas.count - 1 { Divider().padding(.leading, 18) }
                                }
                            }
                            .background(AuthPalette.page, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
                            .transition(.opacity)
                        }
                    }
                    .padding(.top, 26)
                    .animation(.easeOut(duration: 0.15), value: ideas)
                    .onChange(of: handleState) { _, s in
                        if s == .taken { scheduleAlternatives() }
                    }

                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.top, 14)
                            .transition(.opacity)   // fades in and out, see `.animation(value: error)` below
                    }

                    Spacer(minLength: 28)

                    Button {
                        Task { await save() }
                    } label: {
                        Group {
                            if saving {
                                BusyArc.small(Color.onFariinAction)   // the pill's own text colour: a white arc vanished on the white pill (owner 2026-11-05)
                            } else {
                                Text("Continue")
                            }
                        }
                        // The sign-up page's button: a softened black pill until it can go.
                        .authActionPill(enabled: canContinue || saving)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canContinue && !saving)
                    .allowsHitTesting(!saving)   // busy is not disabled: disabled draws faded (owner 2026-10-26)
                    .animation(.easeOut(duration: 0.15), value: canContinue)

                    // App Store Guideline 1.2: users must agree to the terms (which
                    // include a zero-tolerance policy for objectionable content and
                    // abusive users) before they can post content. Links open in Safari.
                    Text("By tapping Continue you agree to Fariin's [Terms](https://fariin.com/terms) and [Privacy Policy](https://fariin.com/privacy). Fariin has zero tolerance for objectionable content or abusive behavior.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .tint(.primary)
                        .environment(\.openURL, OpenURLAction { url in WebLink.open(url); return .handled })
                        .padding(.top, 14)
                    // L-29: a wrong Google or Apple pick was stuck here; the light Log Out the other
                    // front-door pages have.
                    Button("Log Out") { onLogOut() }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .disabled(saving)
                        .padding(.top, 14)
                    #if DEBUG
                    Text("Preview: type **apple** in either field, then Continue, to load a demo account.")
                        .font(.caption2).foregroundStyle(.blue).multilineTextAlignment(.center)
                        .padding(.top, 8)
                    #endif
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                // A failed save's red line eases in instead of popping under the form.
                .animation(.easeOut(duration: 0.2), value: error)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            // Apple hands over the person's name exactly once, at first authorization —
            // prefill it so they just pick a username.
            if name.isEmpty, let n = AuthService.shared.pendingDisplayName { name = n }
            // 2026-09-24 audit: back here after a sign-up that claimed its handle and died before
            // the name was written. The handle is already this account's; offer it back.
            if handle.isEmpty, let h = ProfileStore.shared.me?.handle, !h.isEmpty {
                handle = h
                scheduleHandleCheck()
            }
        }
        // 2026-09-24 fix-all (onboarding photo): Settings' picker -> ProfilePhotoCropper hand-off,
        // held here until Continue (see `save`).
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let img = UIImage(data: data) else { photoItem = nil; return }
                await MainActor.run { cropCandidate = OnboardingCropItem(image: img); photoItem = nil }
            }
        }
        .fullScreenCover(item: $cropCandidate) { c in
            ProfilePhotoCropper(image: c.image,
                                onDone: { avatar, poster in
                                    cropCandidate = nil
                                    pickedAvatar = avatar
                                    pickedPoster = poster
                                },
                                onCancel: { cropCandidate = nil })
                .ignoresSafeArea()
        }
    }

    // The email sign-up page's field (`authField`): glyph inside, no caps label above, white with a
    // hairline, dark while focused, red when the username is taken.
    private func field<C: View, A: View>(icon: String, focused: Bool, invalid: Bool = false,
                                         @ViewBuilder accessory: () -> A = { EmptyView() },
                                         @ViewBuilder content: () -> C) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
            content()
            accessory()
        }
        .authField(focused: focused, invalid: invalid)
    }

    private func save() async {
        // Demo login: "apple" loads a fully-local demo account (stories + chats) with no Firebase,
        // so the app can be shown where Storage uploads don't work and so the website screenshots
        // can be taken off a real phone. Accept it in EITHER field (name or username), trimmed, so
        // a wrong-field tap still works.
        //
        // Was `#if DEBUG`, which put it in no build he can run. Now gated on `DemoMode.isAvailable`,
        // which is debug or TestFlight and never the App Store. Note this screen only appears AFTER
        // a real sign-in has succeeded, so it is the long way round; the switch in Settings is how
        // he actually gets there.
        let nameTrim = name.trimmingCharacters(in: .whitespaces).lowercased()
        if DemoMode.isAvailable, handle.lowercased() == "apple" || nameTrim == "apple" {
            // Firebase-free demo: DemoMode.activate() sets AuthService.shared.uid itself.
            await MainActor.run { DemoMode.activate(); onDone() }
            return
        }
        let n = name.trimmingCharacters(in: .whitespaces)
        let h = ChatService.sanitizeHandle(handle)
        guard !n.isEmpty else { error = "Enter your name"; return }
        // Unchanged = not judged again (see SettingsView `save`): an admin-given short name stands.
        let handleUnchanged = !h.isEmpty && h.lowercased() == (ProfileStore.shared.me?.handle ?? "").lowercased()
        guard handleUnchanged || ChatService.isValidHandle(h) else {
            error = "Username: letters, numbers and _ only, \(Limits.usernameMinChars)–\(Limits.usernameMaxChars) characters"; return
        }
        // 2026-09-24 audit: the same offline guard and words as every other screen in this flow.
        guard NetworkState.shared.isOnline else {
            error = "No internet connection. Check your connection and try again."
            return
        }
        saving = true; error = nil
        // L-10: no profile because the read failed is not a new account. Read again first: an
        // account that has a username goes straight in, one that still cannot be read stops here,
        // and nothing is renamed.
        if ProfileStore.shared.me == nil || ProfileStore.shared.myReadFailed() {
            await ProfileStore.shared.loadMine()
            if ProfileStore.shared.myReadFailed() {
                error = "Couldn\u{2019}t reach Fariin. Check your connection and try again."
                saving = false
                return
            }
            if let me = ProfileStore.shared.me, !me.handle.isEmpty,
               !me.name.trimmingCharacters(in: .whitespaces).isEmpty {
                saving = false
                onDone()
                return
            }
        }
        // L-27: a name the server refuses is said here, in words, before the username is claimed.
        if n != (ProfileStore.shared.me?.name ?? ""), let refusal = await ChatService.displayNameRefusal(n) {
            error = refusal
            saving = false
            return
        }
        do {
            // NO PRE-CHECK ANY MORE. There used to be a findByHandle query here to catch somebody
            // claiming the name in the seconds between the tick appearing and Continue being
            // pressed — a real race, but a query can never close it, because two clients can both
            // read "free" in the same millisecond. `claimUsername` settles it in ONE transaction on
            // the server, so the query was buying a nicer sentence at the cost of a round trip and
            // a false sense that it was the thing deciding.
            try await ProfileStore.shared.updateProfile(name: n, handle: h)
            await Crypto.shared.publishPublicKey()   // doc now exists — ensure key is live
            // 2026-09-24 fix-all (onboarding photo): the Settings path's own optimistic upload, now
            // that the profile it attaches to exists. It shows at once and reports its own failure.
            if let pickedAvatar {
                // ⛔ THE PHOTO MUST NOT BE DROPPED — owner, 2026-09-25: "I can't add an image when I
                // create my account". `setPhotoLocallyThenUpload` returns without a word when
                // `me` is nil, and `updateProfile` only refreshes `me` if its read comes back; a
                // brand-new account whose first read missed lost the picture silently. Load the
                // profile once more, and if it is still not there, upload directly (that path does
                // not need `me`).
                if ProfileStore.shared.me == nil { await ProfileStore.shared.loadMine() }
                if ProfileStore.shared.me != nil {
                    await MainActor.run {
                        ProfileStore.shared.setPhotoLocallyThenUpload(circle: pickedAvatar, poster: pickedPoster)
                    }
                } else {
                    try? await ProfileStore.shared.uploadProfileImages(circle: pickedAvatar, poster: pickedPoster)
                }
            }
            await MainActor.run { ConversationsRepository.shared.freshAccount = true }
            onDone()
        } catch {
            // The server's own words when it has any — "Sorry, this username is already taken." reads
            // as an answer; "Could not save: ..." reads as the app breaking.
            let msg = error.localizedDescription
            self.error = msg.contains("username") || msg.contains("Username") ? msg : "Could not save: \(msg)"
        }
        saving = false
    }
}

/// Two root hooks kept out of RootView.body so the compiler can type-check it in time.
/// J-41: a held Siri or Recents call waits for App Lock. J-19: a deletion scheduled on another
/// device takes this phone out of the app to Restore.
private struct RoundThreeHooks: ViewModifier {
    let locked: Bool
    @Binding var phase: RootView.Phase

    func body(content: Content) -> some View {
        content
            .onChange(of: locked) { _, now in SiriCalls.appLocked = now }
            .onReceive(NotificationCenter.default.publisher(for: ProfileStore.deletionScheduledElsewhere)) { note in
                guard phase == .main || phase == .notifications, let due = note.object as? Date else { return }
                phase = .restore(handle: ProfileStore.shared.me?.handle ?? "", due: due)
            }
    }
}
