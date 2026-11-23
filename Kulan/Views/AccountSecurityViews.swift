import SwiftUI
import FirebaseAuth
import FirebaseFunctions
import AuthenticationServices   // 2026-09-24 fix-all #203: SignInAgainSection's Apple button

// ⛔ ACCOUNT SECURITY — the screens for his 2026-09-16 Account page: Email address, Password and
// Two-step verification. The server for all three is `functions-account` in the backend repo, and
// the reasoning behind the mechanism lives there rather than being repeated here.
//
// ⚠️ THREE RULES THESE SCREENS SHARE, so they are stated once:
//
// 1. **The bottom bar is hidden on every one of them** — his ask, twice ("also hide bottom nav bar
//    when iam in email page", and again for the password page). A tab bar under a page that is one
//    step of a flow invites you to walk out halfway through.
//
// 2. **The server decides, the screen reports.** Not one of these views checks whether a code is
//    right, whether an address is taken or how many tries are left. Every refusal arrives as an
//    `HttpsError` and is shown as its own sentence, because the server is deliberately vague about
//    some of them (a taken address answers "sent" and mails nothing — see `startEmailChange`) and a
//    screen that second-guessed that would leak exactly what the server is hiding.
//
// 3. **A fresh sign-in is the server's demand, not ours.** `requireFresh` refuses a token older than
//    five minutes on anything that changes an address or a password, and returns `reauth: true` in
//    its details. `AccountCall` turns that into `.needsReauth` so a screen can send the person back
//    through the door rather than showing them an error they cannot act on.

// MARK: - Calling the account functions

/// The one place these screens talk to `functions-account`.
enum AccountCall {
    enum Failure: LocalizedError {
        /// The server wants a fresh sign-in first — `requireFresh`'s `reauth: true`.
        case needsReauth
        /// Anything else, already phrased for a person by the function that refused.
        case message(String)

        var errorDescription: String? {
            switch self {
            case .needsReauth: return "For your security, sign in again to continue."
            case .message(let m): return m
            }
        }
    }

    /// Calls that change something the Security Checkup reads; a success marks it stale.
    private static let securityChanging: Set<String> = [
        "passkeyRegistrationVerify", "deletePasskey", "confirmPasswordReset", "confirmEmailChange",
    ]

    @discardableResult
    static func run(_ name: String, _ payload: [String: Any] = [:]) async throws -> [String: Any] {
        do {
            // 20 s, not the SDK's 70 s (2026-11-17 loading audit): long enough for a mail to go out.
            let callable = Functions.functions(region: "me-central1").httpsCallable(name)
            callable.timeoutInterval = 20
            let result = try await callable.call(payload)
            if securityChanging.contains(name) { SecurityCheckup.settingChanged() }
            return result.data as? [String: Any] ?? [:]
        } catch {
            let ns = error as NSError
            // ⚠️ THE DETAILS DICTIONARY IS WHERE THE SERVER PUTS MACHINE-READABLE FACTS — `reauth`
            // here, `lockedUntil` and `retryAfter` elsewhere. The message is for the person; this is
            // for the screen.
            // ⚠️ THE LITERAL "details", NOT `FunctionsErrorDetailsKey`. `ChatPin.lockDeadline`
            // already records why: the constant is public in the Functions SDK and its value IS this
            // string, but there is no Mac here to compile against, and a name that turns out not to
            // be exported costs a 40-minute round trip where the string cannot.
            if let details = ns.userInfo["details"] as? [String: Any],
               details["reauth"] as? Bool == true {
                throw Failure.needsReauth
            }
            // No network, or a call that timed out, has no sentence from the server: the screen showed
            // the SDK's own text ("UNAVAILABLE", or an error-domain line). Same words Chat Key uses.
            let code = FunctionsErrorCode(rawValue: ns.code)
            if ns.domain != FunctionsErrorDomain || code == .unavailable || code == .deadlineExceeded {
                throw Failure.message("Try again in a moment.")
            }
            throw Failure.message(ns.localizedDescription)
        }
    }
}

// MARK: - Sign in again (2026-09-24 fix-all #203)

/// 2026-09-24 fix-all #203: WHAT `.needsReauth` NOW OFFERS. The screens printed "For your security,
/// sign in again to continue." in red and stopped there, with no door to do it through. This section
/// sits under that line and runs the re-auth the app already has (`AuthService.reauthApple/Google/
/// Email`, the same three Delete Account and Password use), then calls `onVerified` so the screen can
/// retry what was refused. Wording is Password's "One more check" section.
struct SignInAgainSection: View {
    var onVerified: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            let methods = AuthService.shared.reauthMethods
            if methods.contains(.apple) {
                SignInWithAppleButton(.continue) { request in
                    AuthService.shared.prepareAppleRequest(request)
                } onCompletion: { result in
                    switch result {
                    case .success(let auth):
                        reauth { try await AuthService.shared.reauthApple(authorization: auth) }
                    case .failure(let e):
                        if (e as NSError).code != ASAuthorizationError.canceled.rawValue {
                            error = "Apple couldn't verify you. Please try again."
                        }
                    }
                }
                .signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
                .id(scheme)
                .frame(height: 44)
            }
            if methods.contains(.google) {
                Button("Continue with Google") {
                    reauth { try await AuthService.shared.reauthGoogle() }
                }
            }
            if methods.contains(.email) {
                SecureField("Your current password", text: $password)
                    .textContentType(.password)
                Button("Verify") {
                    reauth { try await AuthService.shared.reauthEmail(password: password) }
                }
                .disabled(password.isEmpty)
            }
            if busy { BusyArc.small(.secondary) }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        } header: {
            Text("One more check")
        } footer: {
            Text("You have been signed in a while, so we need to confirm it is really you before changing this.")
        }
        .disabled(busy)
    }

    private func reauth(_ work: @escaping () async throws -> Void) {
        busy = true; error = nil
        Task {
            do {
                try await work()
                busy = false; password = ""
                onVerified()
            } catch {
                busy = false
                // A cancel comes back nil from plainMessage and says nothing, as on Password.
                self.error = AuthService.plainMessage(error)
            }
        }
    }
}

extension AccountCall.Failure {
    /// 2026-09-24 fix-all #203: is this the server's "sign in again" refusal?
    static func isReauth(_ error: Error) -> Bool {
        if case .needsReauth? = error as? AccountCall.Failure { return true }
        return false
    }
}

// MARK: - 5. Email address

/// "Change email" — his first screenshot: the current connection in one card, the new address in
/// another, and **Send code** in the navigation bar rather than at the bottom of the page.
struct ChangeEmailView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var newEmail = ""
    @State private var sending = false
    @State private var error: String?
    @State private var needsReauth = false   // 2026-09-24 fix-all #203
    /// Set once the server has accepted the request, which pushes the code screen.
    @State private var awaitingCode = false

    private var auth: AuthService { .shared }

    /// What the account signs in with today. Apple first, then Google, then a password address —
    /// the order the Sign-in Methods list already uses, so the two screens agree about which door is
    /// "the" one when several are attached.
    private var currentDoor: (method: AuthService.SignInMethod, address: String)? {
        for m in [AuthService.SignInMethod.apple, .google, .email] {
            if let id = auth.connectedIdentifier(m) { return (m, id) }
        }
        return nil
    }

    private var canSend: Bool {
        !sending && newEmail.contains("@") && newEmail.contains(".")
            && newEmail.trimmingCharacters(in: .whitespaces).lowercased() != (Auth.auth().currentUser?.email ?? "").lowercased()
    }

    var body: some View {
        List {
            if let door = currentDoor {
                Section {
                    HStack(spacing: 12) {
                        providerMark(door.method)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(door.method.title).font(.body)
                            Text(door.address)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        // His green tick: this address is confirmed, which is a fact about the
                        // account rather than decoration.
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.system(size: 20))
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("Current email").textCase(nil)
                }
            }

            Section {
                TextField("you@example.com", text: $newEmail)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(sending)
            } header: {
                Text("New email").textCase(nil)
            } footer: {
                Text("We'll send a 6-digit code to your new address to confirm it's yours.")
            }

            if let error {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            // 2026-09-24 fix-all #203: the door the "sign in again" line asks for, then a retry.
            if needsReauth {
                SignInAgainSection {
                    needsReauth = false; error = nil
                    Task { await send() }
                }
            }
        }
        .navigationTitle("Change email")
        .navigationBarTitleDisplayMode(.inline)
        // His ask, and the reason is in the file header.
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Send code") { Task { await send() } }
                    .disabled(!canSend)
                    .opacity(sending ? 0.4 : 1)
            }
        }
        .navigationDestination(isPresented: $awaitingCode) {
            EmailCodeView(address: newEmail.trimmingCharacters(in: .whitespaces).lowercased()) {
                // The address is live now; this whole flow is done, so leave together.
                dismiss()
            }
        }
    }

    @ViewBuilder private func providerMark(_ m: AuthService.SignInMethod) -> some View {
        switch m {
        case .apple:
            Image(systemName: "apple.logo").font(.system(size: 22)).frame(width: 28)
        case .google:
            // The mark the sign-in doors already use.
            Image("google-g").resizable().scaledToFit().frame(width: 22, height: 22).frame(width: 28)
        case .email:
            Image(systemName: "envelope.fill").font(.system(size: 19)).frame(width: 28)
        }
    }

    private func send() async {
        guard canSend else { return }
        sending = true
        error = nil
        defer { sending = false }
        do {
            try await AccountCall.run("startEmailChange",
                                      ["newEmail": newEmail.trimmingCharacters(in: .whitespaces)])
            awaitingCode = true
        } catch {
            self.error = error.localizedDescription
            needsReauth = AccountCall.Failure.isReauth(error)   // 2026-09-24 fix-all #203
        }
    }
}

/// The second screen: the code, and **Confirm** in the bar. Pushed only once the server has accepted
/// the address, so there is never a code screen for a request that was refused.
struct EmailCodeView: View {
    let address: String
    var onDone: () -> Void

    @State private var code = ""
    @State private var working = false
    @State private var error: String?
    @State private var needsReauth = false   // 2026-09-24 fix-all #203

    private var canConfirm: Bool { !working && code.count == 6 }

    var body: some View {
        List {
            Section {
                TextField("6-digit code", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .disabled(working)
                    // ⚠️ A NUMBER PAD HAS NO RETURN KEY AND CANNOT REFUSE A PASTE, so the field is
                    // the wrong place to trust — same rule the Chat Key sheet follows.
                    .onChange(of: code) { _, new in
                        let digits = String(AsciiDigits.only(new).prefix(6))   // K-50
                        if digits != new { code = digits }
                    }
            } header: {
                Text("Verification code").textCase(nil)
            } footer: {
                Text("We sent a code to \(address). Enter it below to confirm.")
            }

            if let error {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            // 2026-09-24 fix-all #203: the door the "sign in again" line asks for, then a retry.
            if needsReauth {
                SignInAgainSection {
                    needsReauth = false; error = nil
                    Task { await confirm() }
                }
            }
        }
        .navigationTitle("Change email")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Confirm") { Task { await confirm() } }
                    .disabled(!canConfirm)
                    .opacity(working ? 0.4 : 1)
            }
        }
    }

    private func confirm() async {
        guard canConfirm else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            // 2026-09-24 decision D3: the token from before, for the two-step renew below.
            let before = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: false)
            let reply = try await AccountCall.run("confirmEmailChange", ["code": code])
            // ⛔ THE TOKEN IS REFRESHED BEFORE ANYTHING READS THE NEW STATE. `confirmEmailChange`
            // revokes every refresh token — the address is an account's recovery route, so the other
            // devices come back through the front door — and this one has to pick up its new token
            // before the app asks Firebase who it is, or it reads the old address back.
            // 2026-09-24 decision D3: that revoke includes THIS phone's refresh token, so a refresh
            // alone failed and the phone was signed out later without a word. The server now hands
            // back a session minted after the revoke; signing in with it re-authenticates in place.
            if let token = reply["customToken"] as? String {
                _ = try await Auth.auth().signIn(withCustomToken: token)
                // A new sign-in has a new auth_time; keep a two-step session through the door (D1).
                await TwoStepGate.renewAfterReauth(previous: before)
            }
            _ = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: true)
            await ProfileStore.shared.refreshMe()
            onDone()
        } catch {
            self.error = error.localizedDescription
            needsReauth = AccountCall.Failure.isReauth(error)   // 2026-09-24 fix-all #203
        }
    }
}
