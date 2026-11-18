import SwiftUI
import FirebaseAuth

// ⛔ TWO-STEP VERIFICATION — item 8 of his 2026-09-16 list, and his order was "go read how the
// reference app does it, then make it like that". The server is `functions-account`; the mechanism,
// the three claim states and why a password screen alone would be a curtain rather than a lock are
// all written there rather than repeated here.
//
// ⚠️ THE BODY TEXT IS NOT THEIRS WORD FOR WORD, AND THAT IS DELIBERATE. Their intro says the
// password is required "in addition to the code you get via SMS". This app has no SMS step — it
// signs in with Apple, Google or a password — so repeating their sentence would describe a flow that
// does not exist here. The shape of the screen is theirs; the sentence is ours and is true.

/// The last status the server gave, per account (loading audit 2026-11-17), so the page draws it at
/// once and asks again quietly. Keyed by uid; swept by prefix in `SessionWipe.wipeAccountPrefs`.
enum TwoStepStatusCache {
    static let prefix = "twoStepStatus."
    struct Status { var enabled: Bool; var hint: String; var recovery: String }

    static func read() -> Status? {
        guard let uid = Auth.auth().currentUser?.uid,
              let d = UserDefaults.standard.dictionary(forKey: prefix + uid),
              let on = d["enabled"] as? Bool else { return nil }
        return Status(enabled: on, hint: d["hint"] as? String ?? "", recovery: d["recovery"] as? String ?? "")
    }

    static func write(_ s: Status) {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        UserDefaults.standard.set(["enabled": s.enabled, "hint": s.hint, "recovery": s.recovery],
                                  forKey: prefix + uid)
    }
}

/// The page behind the Account row: an explanation and one action until it is on, a list once it is.
struct TwoStepVerificationView: View {
    @State private var enabled = false
    @State private var hint = ""
    @State private var maskedRecovery = ""
    @State private var loading = true
    @State private var error: String?
    @State private var setting = false
    @State private var confirmingOff = false
    /// True once the server has answered at least once; until then `enabled` means nothing.
    @State private var loadedOnce = false

    /// The last known answer is shown at once; the spinner is only for the first answer ever.
    init() {
        if let c = TwoStepStatusCache.read() {
            _enabled = State(initialValue: c.enabled)
            _hint = State(initialValue: c.hint)
            _maskedRecovery = State(initialValue: c.recovery)
            _loading = State(initialValue: false)
            _loadedOnce = State(initialValue: true)
        }
    }

    var body: some View {
        Group {
            if loading {
                ProgressView().controlSize(.large)
            } else if !loadedOnce {
                // THE STATUS NEVER ARRIVED (audit 2026-09-24). A failed first load fell through to
                // the intro, so an account WITH two-step on was told it was off and offered "Set
                // Additional Password". Say it failed and let them ask again instead.
                ContentUnavailableView {
                    Label("Two-step verification", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error ?? "Something went wrong. Try again.")
                } actions: {
                    Button("Try Again") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                            .tint(Color.fariinAction).foregroundStyle(Color.onFariinAction)   // not white on white at night (audit M22 check)
                }
            } else if enabled {
                onState
            } else {
                introState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Two-step verification")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .task { await load() }
        .sheet(isPresented: $setting, onDismiss: { Task { await load() } }) {
            NavigationStack { SetAdditionalPasswordView(isChange: enabled) }
        }
        .sheet(isPresented: $confirmingOff, onDismiss: { Task { await load() } }) {
            NavigationStack { DisableAdditionalPasswordView() }
        }
    }

    /// His screenshot of their intro: artwork, title, one paragraph, and a full-width green action
    /// pinned at the bottom.
    private var introState: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            Text("🔐").font(.system(size: 96))
            Text("Additional Password")
                .font(.system(size: 30, weight: .bold))
                .padding(.top, 18)
            Text("You can set a password that will be required when you sign in to Fariin on a new device, in addition to your usual sign-in.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .padding(.horizontal, 32)
            if let error {
                Text(error)
                    .font(.footnote).foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12).padding(.horizontal, 32)
            }
            Spacer(minLength: 0)
        }
        // Edge-attached, the distinction he has now sent more than once: content sits inside the
        // safe area, an action rests on the edge.
        .safeAreaInset(edge: .bottom) {
            Button { setting = true } label: {
                Text("Set Additional Password")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity).frame(height: 54)
                    .background(Color.green, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
    }

    /// Once it is on there is state to report, so the poster becomes a list.
    private var onState: some View {
        List {
            Section {
                Label("Two-step verification is on", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(.green)
            } footer: {
                Text("An additional password is required when you sign in on a new device.")
            }

            Section {
                if !hint.isEmpty {
                    HStack { Text("Hint"); Spacer(); Text(hint).foregroundStyle(.secondary) }
                }
                if !maskedRecovery.isEmpty {
                    HStack { Text("Recovery email"); Spacer(); Text(maskedRecovery).foregroundStyle(.secondary) }
                }
            } footer: {
                // ⚠️ SAID WHILE IT CAN STILL BE ACTED ON. Without a recovery address a forgotten
                // additional password cannot be turned off by anyone — `startTwoStepRecovery`
                // refuses — so this warning belongs here, not on the screen you reach after
                // forgetting it.
                Text(maskedRecovery.isEmpty
                     ? "No recovery email is set. If you forget this password there is no way to turn it off."
                     : "If you forget this password, we can turn it off using your recovery email.")
            }

            Section {
                Button("Change Additional Password") { setting = true }
                Button("Turn Off Two-step Verification", role: .destructive) { confirmingOff = true }
            }

            if let error {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
        }
    }

    private func load() async {
        // Quiet once there is an answer on screen (cached or earlier): no spinner over it.
        if !loadedOnce { loading = true }
        defer { loading = false }
        do {
            let d = try await AccountCall.run("twoStepStatus")
            enabled = d["enabled"] as? Bool ?? false
            hint = d["hint"] as? String ?? ""
            maskedRecovery = d["recoveryEmail"] as? String ?? ""
            loadedOnce = true
            error = nil
            TwoStepStatusCache.write(.init(enabled: enabled, hint: hint, recovery: maskedRecovery))
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Setting it, or changing it.
///
/// ⚠️ THE OLD ONE IS DEMANDED ON A CHANGE BECAUSE THE SERVER DEMANDS IT. `setAdditionalPassword`
/// refuses without `current` once a record exists, so that somebody holding an unlocked phone cannot
/// quietly replace the password that is meant to stop them.
struct SetAdditionalPasswordView: View {
    let isChange: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var hint = ""
    @State private var recovery = ""
    @State private var busy = false
    @State private var error: String?

    private var canSave: Bool {
        !busy && password.count >= 6 && password == confirm && (!isChange || !current.isEmpty)
    }

    var body: some View {
        Form {
            if isChange {
                Section {
                    SecureField("Current additional password", text: $current)
                } header: { Text("Current").textCase(nil) }
            }
            Section {
                SecureField("New password", text: $password)
                SecureField("Confirm", text: $confirm)
            } header: {
                Text(isChange ? "New" : "Additional password").textCase(nil)
            } footer: {
                Text("At least 6 characters. You will be asked for this when you sign in on a new device.")
            }
            Section {
                TextField("Hint (optional)", text: $hint)
            } footer: {
                // The server refuses a hint equal to the password outright. Saying so here saves a
                // round trip and explains a refusal that would otherwise look arbitrary.
                Text("Anyone holding your signed-in phone can read the hint, so it must not be the password itself.")
            }
            Section {
                TextField("Recovery email (optional)", text: $recovery)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text("The only way back if you forget this password. Without one, it cannot be turned off.")
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle(isChange ? "Change Password" : "Additional Password")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") { Task { await save() } }.disabled(!canSave).fontWeight(.semibold)
            }
        }
    }

    private func save() async {
        busy = true; error = nil
        defer { busy = false }
        var payload: [String: Any] = ["password": password, "hint": hint, "recoveryEmail": recovery]
        if isChange { payload["current"] = current }
        do {
            try await AccountCall.run("setAdditionalPassword", payload)
            // Turning it on revokes every refresh token, this device included. Its new token has to
            // be picked up before anything reads the account's state back, or the app believes it is
            // still outside its own door.
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Turning it off, and the way back when the password is gone.
///
/// The password is required to turn it off, because a switch that disables a lock without asking for
/// the key is not a lock.
struct DisableAdditionalPasswordView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var recoveryCode = ""
    @State private var recoverySent = false
    /// ⛔ owner, 2026-09-29: "turn off: no loading, the button does nothing", then two-step was still
    /// on at his next sign-in. `disableAdditionalPassword` demands a fresh sign-in (`requireFresh`);
    /// on a session older than that it refused, and this page had no way to sign in again, so the
    /// tap ended in nothing. The same door every other account page already has (fix-all #203).
    @State private var needsReauth = false

    var body: some View {
        Form {
            Section {
                SecureField("Additional password", text: $password)
            } footer: {
                Text("Enter your additional password to turn two-step verification off.")
            }
            if needsReauth {
                SignInAgainSection {
                    needsReauth = false; error = nil
                    Task { await turnOff() }
                }
            }
            Section {
                Button("I forgot this password") { Task { await startRecovery() } }
                    .disabled(busy)
            }
            if recoverySent {
                Section {
                    TextField("6-digit code", text: $recoveryCode)
                        .keyboardType(.numberPad)
                        .onChange(of: recoveryCode) { _, new in
                            let digits = String(new.filter(\.isNumber).prefix(6))
                            if digits != new { recoveryCode = digits }
                        }
                    Button("Turn Off With Code") { Task { await finishRecovery() } }
                        .disabled(recoveryCode.count != 6 || busy)
                } footer: {
                    Text("We sent a code to your recovery email.")
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle("Turn Off")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .topBarTrailing) {
                // A spinner in the button's place while the server works, so a tap always shows.
                if busy {
                    ProgressView()
                } else {
                    Button("Turn Off") { Task { await turnOff() } }
                        .disabled(password.isEmpty)
                        .foregroundStyle(.red)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func turnOff() async {
        guard !busy else { return }
        busy = true; error = nil; needsReauth = false
        defer { busy = false }
        do {
            let reply = try await AccountCall.run("disableAdditionalPassword", ["password": password])
            // 2026-09-24 fix-all #54: turning it off now signs out every other device, this one's
            // refresh token included; the server hands back a session minted after that revoke, the
            // same way confirmEmailChange does (decision D3), and this phone signs in with it.
            if let token = reply["customToken"] as? String {
                _ = try? await Auth.auth().signIn(withCustomToken: token)
            }
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            dismiss()
        } catch {
            needsReauth = AccountCall.Failure.isReauth(error)
            self.error = error.localizedDescription
        }
    }

    private func startRecovery() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try await AccountCall.run("startTwoStepRecovery")
            recoverySent = true
        } catch { self.error = error.localizedDescription }
    }

    private func finishRecovery() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let reply = try await AccountCall.run("confirmTwoStepRecovery", ["code": recoveryCode])
            // 2026-09-24 fix-all #54: every other session is ended; this phone continues on the
            // session the server minted after the revoke (see turnOff above).
            if let token = reply["customToken"] as? String {
                _ = try? await Auth.auth().signIn(withCustomToken: token)
            }
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - The door after sign-in

/// 2026-09-24 decision D1: two-step gates EVERY new sign-in. The claim lists the `auth_time` of each
/// sign-in that entered the additional password; `firestore.rules` (`twoStepSatisfied`) and
/// `twoStepSessionPassed` in functions-account make the same test. This is the app's copy of it, so
/// RootView can show the password page instead of an app the database refuses to fill.
enum TwoStepGate {
    /// The same three-way test as the rules. No claim, or not required: through.
    static func sessionPassed(_ r: AuthTokenResult) -> Bool {
        guard let c = r.claims["twoStep"] as? [String: Any],
              (c["required"] as? Bool) == true else { return true }
        guard (c["ok"] as? Bool) == true else { return false }
        let t = Int64(r.authDate.timeIntervalSince1970.rounded())
        let tMs = Double(t) * 1000
        let legacyAt = (c["legacyAt"] as? NSNumber)?.doubleValue ?? 0
        if let list = c["authTimes"] as? [NSNumber] {
            return list.contains { $0.int64Value == t } || (legacyAt > 0 && tMs <= legacyAt)
        }
        let at = (c["at"] as? NSNumber)?.doubleValue ?? 0
        return at > 0 && tMs <= at
    }

    /// true: this sign-in must enter the password. false: through. nil: the token did not arrive in
    /// time (offline launch with an expired token), so the caller routes as usual and asks again later.
    /// ⚠️ A TIMEOUT, BECAUSE THIS IS ON THE BOOT PATH. An expired token means a network refresh, and
    /// launch must never wait on the network (see RootView.route).
    static func needsPassword(timeout: Double = 2) async -> Bool? {
        guard let user = Auth.auth().currentUser else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let once = Once()
            user.getIDTokenResult(forcingRefresh: false) { result, _ in
                if once.take() { cont.resume(returning: result.map { !sessionPassed($0) }) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                if once.take() { cont.resume(returning: nil) }
            }
        }
    }

    /// Called by AuthService right after a successful re-authentication, with the token held just
    /// before it. Re-authenticating gives the session a new `auth_time`, which is not on the list, so
    /// without this the phone would lock itself out the moment it proved who it is.
    /// `renewTwoStepSession` adds the new sign-in only if that earlier token was through the door.
    static func renewAfterReauth(previous: AuthTokenResult?) async {
        guard let previous,
              let c = previous.claims["twoStep"] as? [String: Any],
              (c["required"] as? Bool) == true,
              sessionPassed(previous) else { return }
        // owner, 2026-10-08: a failed renew used to only print, and the phone locked itself out at the
        // next token refresh (its new auth_time was never added to the server's list). The previous
        // token stays valid for a while, so: one try now, three more at 2s, 5s, 15s, then a marker on
        // disk that the next foreground / recovery picks up until that token has expired.
        guard let uid = Auth.auth().currentUser?.uid else { return }
        if await attemptRenew(token: previous.token) { return }
        for delay in [2.0, 5.0, 15.0] {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard Auth.auth().currentUser?.uid == uid else { return }
            if previous.expirationDate <= Date() { break }
            if await attemptRenew(token: previous.token) { return }
        }
        guard Auth.auth().currentUser?.uid == uid else { return }
        let expiry = previous.expirationDate
        UserDefaults.standard.set(["uid": uid, "token": previous.token, "expiry": expiry.timeIntervalSince1970] as [String: Any],
                                  forKey: pendingKey)
        debugLog("[Recovery] two-step renew failed 4 times; saved to retry until \(expiry)")
    }

    // MARK: - Pending renew (owner, 2026-10-08)

    private static let pendingKey = "twoStep.pendingRenew"
    private static let watchLock = NSLock()
    private static var watching = false
    private static var renewing = false

    /// Sync helpers so the lock is never held across an await. false when already in that state.
    private static func setFlag(renewing on: Bool) -> Bool {
        watchLock.lock(); defer { watchLock.unlock() }
        if on && renewing { return false }
        renewing = on
        return true
    }
    private static func markWatching() -> Bool {
        watchLock.lock(); defer { watchLock.unlock() }
        if watching { return false }
        watching = true
        return true
    }

    /// One call to the server plus a forced token refresh. true when the server accepted it.
    private static func attemptRenew(token: String) async -> Bool {
        do {
            _ = try await AccountCall.run("renewTwoStepSession", ["idToken": token])
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            return true
        } catch {
            debugLog("[Recovery] two-step renew failed: \(error.localizedDescription)")
            return false
        }
    }

    /// A saved renew for the signed-in account whose previous token is still valid, or nil.
    /// A stale one (other account, or the token has expired) is dropped here.
    private static func pendingRenew() -> String? {
        guard let d = UserDefaults.standard.dictionary(forKey: pendingKey),
              let uid = d["uid"] as? String, let token = d["token"] as? String,
              let expiry = d["expiry"] as? Double else { return nil }
        guard Auth.auth().currentUser?.uid == uid, Date().timeIntervalSince1970 < expiry - 5 else {
            UserDefaults.standard.removeObject(forKey: pendingKey)
            return nil
        }
        return token
    }

    /// Tries the saved renew once. true when there was one and it went through.
    /// ⛔ ONE RENEW IN FLIGHT, AND EVERY CALLER GETS ITS ANSWER — check, 2026-10-08. A second caller
    /// used to get `false` at once while the first was still running, so a foreground retry and a
    /// `needsTwoStep` arriving a second later raised the password page and the renew then succeeded
    /// under it. Now a caller during a renew awaits that same renew's result.
    @MainActor private static var inFlightRenew: Task<Bool, Never>?

    @MainActor @discardableResult
    static func retryPendingRenew() async -> Bool {
        if let running = inFlightRenew { return await running.value }
        let task = Task<Bool, Never> { @MainActor in
            guard let token = pendingRenew() else { return false }
            if await attemptRenew(token: token) {
                UserDefaults.standard.removeObject(forKey: pendingKey)
                debugLog("[Recovery] pending two-step renew went through")
                return true
            }
            return false
        }
        inFlightRenew = task
        let ok = await task.value
        inFlightRenew = nil
        return ok
    }

    /// Call ONCE at launch. Retries a saved renew on app foreground and on `SessionRecovery.recovered`.
    /// `needsTwoStep` is handled by RootView, which tries the renew FIRST and shows the password page
    /// only if it fails: one caller, so a second attempt cannot lose the `renewing` flag race and
    /// raise the page while the first one is about to succeed.
    static func startPendingRenewWatch() {
        guard markWatching() else { return }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            Task { await retryPendingRenew() }
        }
        nc.addObserver(forName: SessionRecovery.recovered, object: nil, queue: .main) { _ in
            Task { await retryPendingRenew() }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
}

/// The page RootView shows right after a sign-in on an account with two-step on. Same fields and
/// the same way back (recovery code) as `DisableAdditionalPasswordView`; the password here lets this
/// sign-in in instead of turning anything off.
struct TwoStepSignInView: View {
    let onPassed: () -> Void

    @State private var password = ""
    @State private var hint = ""
    @State private var busy = false
    @State private var error: String?
    @State private var recoveryCode = ""
    @State private var recoverySent = false

    var body: some View {
        Form {
            Section {
                SecureField("Additional password", text: $password)
                    .submitLabel(.continue)
                    .onSubmit { Task { await verify() } }
            } footer: {
                // Existing line from the settings page, true here word for word.
                Text("An additional password is required when you sign in on a new device.")
            }
            if !hint.isEmpty {
                Section {
                    HStack { Text("Hint"); Spacer(); Text(hint).foregroundStyle(.secondary) }
                }
            }
            Section {
                Button("I forgot this password") { Task { await startRecovery() } }
                    .disabled(busy)
            }
            if recoverySent {
                Section {
                    TextField("6-digit code", text: $recoveryCode)
                        .keyboardType(.numberPad)
                        .onChange(of: recoveryCode) { _, new in
                            let digits = String(new.filter(\.isNumber).prefix(6))
                            if digits != new { recoveryCode = digits }
                        }
                    Button("Turn Off With Code") { Task { await finishRecovery() } }
                        .disabled(recoveryCode.count != 6 || busy)
                } footer: {
                    Text("We sent a code to your recovery email.")
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle("Two-step verification")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Continue") { Task { await verify() } }
                    .disabled(password.isEmpty || busy)
                    .fontWeight(.semibold)
            }
        }
        .task {
            // The hint is the one thing readable before the password; a failure just leaves it off.
            if let d = try? await AccountCall.run("twoStepStatus") {
                hint = d["hint"] as? String ?? ""
                // Turned off from another device meanwhile: nothing to ask.
                if (d["enabled"] as? Bool) == false || (d["passed"] as? Bool) == true { onPassed() }
            }
        }
    }

    private func verify() async {
        guard !password.isEmpty, !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            try await AccountCall.run("verifyAdditionalPassword", ["password": password])
            // The claim lands on the next refresh; the rules read the token, so fetch it first.
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            onPassed()
        } catch { self.error = error.localizedDescription }
    }

    private func startRecovery() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try await AccountCall.run("startTwoStepRecovery")
            recoverySent = true
        } catch { self.error = error.localizedDescription }
    }

    private func finishRecovery() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let reply = try await AccountCall.run("confirmTwoStepRecovery", ["code": recoveryCode])
            // 2026-09-24 fix-all #54: every other session is ended; this phone continues on the
            // session the server minted after the revoke.
            if let token = reply["customToken"] as? String {
                _ = try? await Auth.auth().signIn(withCustomToken: token)
            }
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            onPassed()
        } catch { self.error = error.localizedDescription }
    }
}
