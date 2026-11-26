import SwiftUI

// CHAT PIN, THE SCREENS — owner's spec, 2026-09-11, drawn from his four reference screenshots.
//
// Three views and two parts:
//   ChatPinEntrySheet   somebody ELSE's pin — "Enter Chat Key", the slots, the keypad and the
//                       Enter button (his third screenshot).
//   ChatPinPage         MY pin — behind "Chat Key" in the Chats title menu (his first screenshot,
//                       where the reference app keeps "Number") and behind Privacy › Messages.
//   ChatPinSetSheet     choosing a pin, from that page.
//   ChatPinKeypad / ChatPinDigitsBox  the two parts both sheets are built from.
//
// ⛔ NO SYSTEM KEYBOARD. The reference draws its own keypad and so does this: a number pad the
// system offers comes with suggestions, a paste bar and a different height on every phone, and a
// pin is not a form field. The keypad below is twelve plain buttons.

/// The twelve keys. Appends up to `ChatPin.maxDigits`; the last key deletes.
struct ChatPinKeypad: View {
    @Binding var pin: String
    /// ⛔ DEAD WHILE A REQUEST IS IN FLIGHT — audit L6. Only the submit button was disabled, so the
    /// keys stayed live: typing during a verify mutated the value being verified and wiped the
    /// refusal the moment it arrived. A keypad that accepts presses it will not act on is lying.
    var disabled: Bool = false
    /// The empty bottom-left key becomes Paste (owner 2026-11-02: "add paste so users can paste a
    /// copied key"). Off for choosing your own key, on for entering someone else's.
    var allowsPaste: Bool = false

    private static let rows: [[String]] = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["", "0", "⌫"]]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Self.rows, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(row, id: \.self) { key in
                        if key.isEmpty && allowsPaste {
                            pasteKey
                        } else {
                        Button { tap(key) } label: {
                            Group {
                                if key == "⌫" {
                                    // ⛔ `delete.left`, NOT `chevron.left` — owner, 2026-09-11: "the
                                    // clear number icon looks like a back button". It was one: a
                                    // bare left chevron is the glyph every navigation bar in the app
                                    // uses to go back, so on a keypad it reads as "leave this sheet"
                                    // rather than "rub out a digit". `delete.left` is the key Apple's
                                    // own number pads draw for this and is the only symbol a person
                                    // will already know means backspace.
                                    Image(systemName: "delete.left").font(.system(size: 24, weight: .medium))
                                } else {
                                    Text(key).font(.system(size: 30, weight: .regular))
                                }
                            }
                            .foregroundStyle(Color(.label))
                            .frame(maxWidth: .infinity)
                            .frame(height: 60)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(key.isEmpty || disabled)
                        // The empty slot is invisible; a disabled keypad is visibly resting rather
                        // than gone, so the sheet does not appear to lose its keys mid-request.
                        .opacity(key.isEmpty ? 0 : (disabled ? 0.35 : 1))
                        .accessibilityLabel(key == "⌫" ? "Delete" : key)
                        }
                    }
                }
            }
        }
    }

    /// Apple's own Paste button, so iOS does not ask "Allow Paste?" every time: the tap itself is the
    /// permission. Whatever was copied ("482913", "Key: 482 913"), only its digits are kept, and only
    /// a whole key is taken.
    private var pasteKey: some View {
        PasteButton(payloadType: String.self) { strings in
            let digits = (strings.first ?? "").filter { ("0"..."9").contains($0) }
            guard digits.count >= ChatPin.minDigits else { return }
            Task { @MainActor in pin = String(digits.prefix(ChatPin.maxDigits)) }
        }
        .labelStyle(.titleOnly)
        .buttonBorderShape(.capsule)
        .tint(Color(.secondarySystemFill))
        .foregroundStyle(Color(.label))
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .frame(maxWidth: .infinity)
        .frame(height: 60)
    }

    private func tap(_ key: String) {
        if key == "⌫" {
            if !pin.isEmpty { pin.removeLast() }
            return
        }
        guard pin.count < ChatPin.maxDigits else { return }
        pin += key
    }
}

/// The digits typed so far on a grey plate.
///
/// ⛔ IT NO LONGER DRAWS SIX ZEROES — audit U1. Six placeholder slots said the key is six digits
/// long, which is not true: four is valid and the button enables there, so the plate and the button
/// contradicted each other on every 4- and 5-digit key. A person filling slots believed they had two
/// more to type.
///
/// What it draws now is what has been typed, with the four the key genuinely REQUIRES marked out and
/// the two optional ones appearing only as they are used. The caption under it says the rule in
/// words, which is the honest place for a rule.
struct ChatPinDigitsBox: View {
    let pin: String

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                // The required four are always shown, so the plate states the minimum rather than
                // the maximum; anything beyond them appears as it is typed.
                ForEach(0..<max(ChatPin.minDigits, pin.count), id: \.self) { i in
                    let filled = i < pin.count
                    Text(filled ? String(pin[pin.index(pin.startIndex, offsetBy: i)]) : "•")
                        .font(.system(size: 26, weight: .regular, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(filled ? Color(.label) : Color(.tertiaryLabel))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text("\(ChatPin.minDigits) to \(ChatPin.maxDigits) digits")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pin.isEmpty
                            ? "No digits entered, \(ChatPin.minDigits) to \(ChatPin.maxDigits) required"
                            : "\(pin.count) digits entered")
    }
}

/// The wrong-code shake: three swings either side of centre, the idiom the lock screen answers a
/// wrong passcode with. Driven by a COUNTER rather than a flag, so a second refusal is a second
/// animation and not a no-op — and because whole numbers land on `sin(nπ)`, every run starts and
/// ends exactly where the box sits.
private struct ShakeEffect: GeometryEffect {
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 8 * sin(animatableData * .pi * 6), y: 0))
    }
}

/// The full-width capsule at the bottom of both sheets: black on white (white on black at night)
/// when there is something to submit, grey with white text until then — his third screenshot.
private struct ChatPinSubmitButton: View {
    let title: String
    let enabled: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).font(.body.weight(.semibold)).opacity(busy ? 0 : 1)
                if busy { ProgressView().tint(Color(.systemBackground)) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color(.systemBackground) : Color.white)
        .background(enabled ? Color(.label) : Color(.systemGray3), in: Capsule())
        .disabled(!enabled || busy)
    }
}

/// The blue capsule on `ChatPinSetSheet` — his 2026-09-16 design, where the action reads "Continue"
/// and is painted in the accent rather than in the label colour.
///
/// ⚠️ SEPARATE FROM `ChatPinSubmitButton` ON PURPOSE. That one is black-on-white, it says "Save" or
/// "Unlock", and `ChatPinEntrySheet` still uses it. He asked about one sheet; repainting the shared
/// button would have changed the other one silently.
private struct ChatKeyContinueButton: View {
    let enabled: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text("Continue").font(.body.weight(.semibold)).opacity(busy ? 0 : 1)
                // fariinAction is white at night, so the spinner takes the text's colour.
                if busy { ProgressView().tint(Color.onFariinAction) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.onFariinAction)
        // Grey while there is nothing to submit, the same two states the other capsule has.
        .background(enabled ? Color.fariinAction : Color(.systemGray3), in: Capsule())
        .disabled(!enabled || busy)
    }
}

// MARK: - Somebody else's pin

/// "Enter @handle's Chat Key to contact them." Verified on the server; on success the conversation
/// is already accepted by the time `onSuccess` runs, so the caller only has to open it.
struct ChatPinEntrySheet: View {
    let uid: String
    /// Only the SENTENCE uses this now, as the stand-in until the handle arrives. There is no face
    /// and no name plate on the sheet any more — owner, 2026-09-11: he is already inside the chat
    /// with that person, so the sheet repeating who they are is a second answer to a question he
    /// did not ask. ⛔ Do not put the avatar back.
    let name: String
    /// "@handle" when the caller already has it. Fetched here when it does not.
    var handle: String? = nil
    let onSuccess: (String) -> Void

    /// ⚠️ SPELLED OUT. The `@State private` properties below make the synthesised memberwise init
    /// private too, and `private` does not reach the views that present this sheet — the same trap
    /// `MessageRequestsView` carries its own init for, which has cost a CI round trip before.
    init(uid: String, name: String, handle: String? = nil,
         onSuccess: @escaping (String) -> Void) {
        self.uid = uid
        self.name = name
        self.handle = handle
        self.onSuccess = onSuccess
    }

    @Environment(\.dismiss) private var dismiss
    @State private var pin = ""
    @State private var busy = false
    @State private var failure = ""
    @State private var handleText = ""
    /// ⛔ THE REASON A WRONG PIN SAID NOTHING (owner, 2026-09-11: "when i inter wrong pin didn't
    /// tell me"). The refusal below sets `failure` and then empties `pin` so the next attempt can be
    /// typed — and emptying `pin` is a change to `pin`, so the `onChange` that clears the message
    /// when the user starts typing ran on the same pass and wiped the sentence before it was ever
    /// drawn. The message was always correct; it just lived for less than one frame.
    ///
    /// This says which of the two emptied it. Only a digit the USER pressed clears the sentence.
    @State private var clearedByRefusal = false
    /// This phone's cooldown, latched from the server's refusal — audit U8. Enter is dead until it
    /// passes, and the sheet says so on open rather than after another spent attempt.
    @State private var lockedUntil: Date? = ChatPin.lockedUntil
    /// Ticks once a second ONLY while locked, so the countdown in the sentence stays true without a
    /// timer running on a sheet that is not waiting for anything.
    @State private var now = Date()
    @State private var shake: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // The header row is the X's own band — 48 tall at a 12 inset — so the title is
                // centred on the button and the divider below cannot reach it. At the title's own
                // 22 the divider came to rest at 60, exactly the circle's bottom edge, and a rule
                // tangent to the X reads as a mistake. Same row as the Choose sheet; see the longer
                // note there, which is where he reported it.
                Text("Enter Chat Key")
                    .font(.headline)
                    .frame(height: 48)
                    .padding(.top, 12)
                Divider()
                    .padding(.top, 12)
                    .padding(.horizontal, 20)

                (Text("Enter ") + Text(handleText.isEmpty ? name : handleText).fontWeight(.semibold)
                    + Text("’s Chat Key to contact them."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
                    .padding(.horizontal, 24)

                ChatPinDigitsBox(pin: pin)
                    .modifier(ShakeEffect(animatableData: shake))
                    .padding(.horizontal, 20)
                    .padding(.top, 14)

                // ONE SENTENCE, THE SERVER'S. A wrong pin, no pin and a block all read the same
                // here, on purpose (spec §7, §34); only the lockout names itself.
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(height: 20)
                    .padding(.top, 6)
                    .opacity(failure.isEmpty ? 0 : 1)

                ChatPinKeypad(pin: $pin, disabled: busy || isLocked, allowsPaste: true)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)

            }
        }
        // Anchored exactly as the Choose sheet's Save is, and for the same reason — the full
        // reasoning is written there. The two are one control on two sheets and must not drift.
        .safeAreaInset(edge: .bottom) {
            ChatPinSubmitButton(title: "Enter",
                                enabled: ChatPin.isValid(pin) && !isLocked,
                                busy: busy) { submit() }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 8)
        }
        // ⛔ A WAY OUT THAT IS NOT A GUESS — audit U5. The drag indicator was the only dismissal, and
        // a sheet whose whole subject is a secret should not make leaving it the undiscoverable
        // action. The app's own round X, in the app's own place for it.
        .overlay(alignment: .topLeading) {
            CloseXButton { dismiss() }
                .padding(.leading, 12)
                .padding(.top, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(Self.sheetHeight), .large])
        .presentationDragIndicator(.visible)
        .onChange(of: pin) { _, _ in
            if clearedByRefusal { clearedByRefusal = false } else { failure = "" }
        }
        .task {
            if let handle, !handle.isEmpty { handleText = handle; return }
            if let p = await ProfileStore.shared.fetch(uid), !p.handle.isEmpty { handleText = "@" + p.handle }
        }
        // The lock's own clock. Runs only while there IS a lock, and stops the moment it lapses.
        .task(id: lockedUntil) {
            guard let until = lockedUntil else { return }
            failure = ChatPin.lockSentence(until)
            while !Task.isCancelled, Date() < until {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                now = Date()
                if Date() < until { failure = ChatPin.lockSentence(until) }
            }
            guard !Task.isCancelled else { return }
            lockedUntil = nil
            failure = ""
        }
    }

    /// ⛔ THE SHEET IS AS TALL AS WHAT IS IN IT — owner, 2026-09-11: "space between number and Enter
    /// button looks big plz make small". The old `.fraction(0.84)` asked for a share of the SCREEN,
    /// so on a tall phone the content ended halfway up and the anchored button sat alone at the
    /// bottom with a band of nothing above it — and the band grew with the phone, which is why it
    /// looked worse on his than in any preview. A height detent cannot do that: the only gap left is
    /// the button's own 12.
    ///
    /// The sum, top to bottom, so the next change to this sheet can correct it instead of guessing:
    /// header 12 + 48 · divider 12 + 1 · sentence 14 + 20 · plate 14 + 83 · message 6 + 20 ·
    /// keypad 4 + (4 × 60) = 473, then the anchored button's 12 + 54 + 8.
    ///
    /// ⚠️ A sentence that wraps to two lines, or big Dynamic Type, simply scrolls — the content is
    /// in a `ScrollView` and `.large` is still in the list, so nothing is ever cut off.
    private static var sheetHeight: CGFloat { 473 + 74 + WallpaperPickerSheet.bottomInset }

    /// Read through `now` so the view re-evaluates as the countdown ticks.
    private var isLocked: Bool {
        guard let until = lockedUntil else { return false }
        return until > now
    }

    private func submit() {
        guard ChatPin.isValid(pin), !busy, !isLocked else { return }
        busy = true
        // The value being verified is frozen here rather than read inside the Task, so a keypad
        // press that lands in the same turn cannot change what was sent (audit L6's other half).
        let attempt = pin
        Task {
            do {
                let cid = try await ChatPin.verify(uid: uid, pin: attempt)
                busy = false
                // ⛔ THE CALLER RUNS AFTER THE SHEET IS GONE — audit U3. `dismiss()` starts an
                // animation; a push or a cover raised in the same turn fights it, and SwiftUI drops
                // one of the two. The handler is handed to the next runloop turn instead, which is
                // the same rule `MediaPresentGate` exists to enforce for the media viewer.
                dismiss()
                let handoff = onSuccess
                DispatchQueue.main.async { handoff(cid) }
            } catch {
                busy = false
                if let f = error as? ChatPin.Failure, let until = f.lockedUntil { lockedUntil = until }
                // Order matters only for readability; the flag is what protects the sentence.
                clearedByRefusal = true
                pin = ""
                failure = error.localizedDescription
                // A refused pin is worth feeling as well as reading — the same shake and the same
                // knock the lock screen answers a wrong passcode with.
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                withAnimation(.linear(duration: 0.4)) { shake += 1 }
            }
        }
    }
}

// MARK: - My pin

/// Behind "Chat Key" in the Chats title menu and Privacy › Messages. Shows the pin this phone set,
/// with Copy and Share; says "set on another device" when it cannot; offers Set, Change and Remove.
struct ChatPinPage: View {
    /// "Choose Your Own Key"; `locked` puts the Plus star beside the words (owner 2026-11-20: the
    /// star, not a text tag or a lock, marks a Plus feature; a Plus member sees no mark at all).
    private func chooseOwnKeyLabel(locked: Bool) -> some View {
        HStack(spacing: 6) {
            Text("Choose Your Own Key").foregroundStyle(.primary)
            if locked { PlusLockedMark() }
            Spacer()
        }
        .contentShape(Rectangle())
    }

    /// ⛔ ONE PAGE, ONE FLOW, EVERY DOOR (owner 2026-11-05): the Chats menu, Settings › Chats and
    /// Privacy › Messages all land here. With no key, "Create Chat Key" shows the explainer, and "Got it"
    /// starts the count-up and makes the key. `autoCreate` is the Privacy door, which has already
    /// shown the explainer: the page opens straight into making the key.
    var autoCreate: Bool = false
    init(autoCreate: Bool = false) { self.autoCreate = autoCreate }
    /// The explainer opens by itself once per visit at most; closing it leaves the Create button.
    @State private var introOffered = false
    @State private var autoStarted = false
    @State private var isSet = ChatPin.isSet
    @State private var mine = ChatPin.mine
    /// ⛔ THE SPINNER ONLY ON A GENUINELY FIRST VISIT — owner, 2026-09-11: "fix this loading",
    /// with the row photographed spinning.
    ///
    /// ⚠️ IT USED TO SPIN ON EVERY VISIT, whatever this phone already knew. `isSet` is cached in
    /// UserDefaults and `isSet` above seeds the page from it, so on all but the very first open
    /// there was a correct answer on hand and the row hid it behind a spinner anyway, for as long as
    /// the round trip took. Now the cached answer is drawn at once and the server quietly corrects
    /// it; the spinner is left for the one case with nothing to draw, and `refreshStatus` gives that
    /// case a deadline so it cannot last for ever.
    @State private var checking = !ChatPin.hasCachedStatus
    /// The what-is-a-Chat-Key sheet, shown before the keypad. See `ChatKeyIntroSheet`.
    @State private var explaining = false
    /// Raised by the explainer's "Got it" and acted on once that sheet is really gone.
    @State private var continueToKeypad = false
    /// The app makes the key (owner 2026-10-27): first key and Reset both call the server.
    @State private var generating = false
    /// The digits spinning while a key is made; `rollingTo` is the key once the server has answered.
    @State private var rolling = false
    @State private var rollingTo: String?
    @State private var confirmReset = false
    @State private var confirmRemove = false
    @State private var removing = false
    @State private var copied = false
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var failure = ""
    /// When the server says the key was last set. Only ever shown on the branch that cannot show
    /// the key itself — see `L8` on `ChatPin.lastSetAt`.
    @State private var setAt: Date?

    /// "4827" shown as "4 8 2 7": a number to read out, not a word to read.
    private var spaced: String { (mine ?? "").map(String.init).joined(separator: " ") }

    var body: some View {
        List {
            Section {
                if rolling {
                    VStack(spacing: 8) {
                        ChatKeySlotView(final: rollingTo) {
                            mine = rollingTo
                            isSet = true
                            rolling = false
                            rollingTo = nil
                        }
                        // ⛔ SAY WHAT IS HAPPENING (owner 2026-11-05: "the user doesn't know a key is
                        // being created"). The zeroes alone read as a frozen screen.
                        Text(rollingTo == nil ? "Creating your Chat Key…" : "Your new Chat Key")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                } else if isSet {
                    if let mine, !mine.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(spaced)
                                .font(.system(size: 34, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                            HStack(spacing: 10) {
                                Button {
                                    UIPasteboard.general.string = mine
                                    copied = true
                                    // ⛔ IT SAYS "Copied" AND THEN STOPS — audit L3. Nothing ever
                                    // set this back, so the button wore a checkmark for the rest of
                                    // the page's life and the next copy gave no feedback at all.
                                    copiedResetTask?.cancel()
                                    copiedResetTask = Task {
                                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                                        guard !Task.isCancelled else { return }
                                        copied = false
                                    }
                                } label: {
                                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity).padding(.vertical, 8).frame(minHeight: 40)   // audit 2026-11-26 (A59): grows with Dynamic Type
                                }
                                .buttonStyle(.plain)
                                .background(Color(.secondarySystemFill), in: Capsule())
                                ShareLink(item: "My Chat Key on Fariin is \(mine). Enter it to message me directly.") {
                                    Label { Text("Share") } icon: { Image("ic_link_share").renderingMode(.template) }
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity).padding(.vertical, 8).frame(minHeight: 40)   // audit 2026-11-26 (A59): grows with Dynamic Type
                                }
                                .buttonStyle(.plain)
                                .background(Color(.secondarySystemFill), in: Capsule())
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        // Set from another phone. The server holds only a hash, so there is nothing
                        // to show here but the fact; changing it from this phone puts it on screen.
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Your Chat Key was set on another device.", systemImage: "iphone")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            // ⛔ THE ONE THING THIS PHONE CAN HONESTLY SAY ABOUT IT — audit L8. The
                            // server has always returned `updatedAt` and nothing read it, so the
                            // branch that cannot show the key said nothing about it at all. A date
                            // is enough to recognise a key you set yourself from one you did not.
                            if let setAt {
                                Text("Set \(setAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                } else if checking {
                    HStack { Text("Chat Key"); Spacer(); ProgressView() }
                } else {
                    // ⛔ THE EXPLAINER STANDS BETWEEN THIS TAP AND THE KEYPAD — owner, 2026-09-11:
                    // "when I click Set a Chat Key, show a sheet like this explaining what a Chat
                    // Key is." Nothing on this page said what one was except the footer's single
                    // sentence, which is under the button rather than in front of it.
                    //
                    // ⚠️ ONLY ON "Set", NEVER ON "Change". This row is on screen for an account that
                    // has no key; somebody changing one has already been through this. That is also
                    // what makes a seen-flag unnecessary — the door is rare by construction.
                    //
                    // ⛔ EVERY DOOR CAN MAKE A KEY (owner 2026-11-05, reverses 2026-11-02's "only from
                    // the key mode"): this page sent people to Privacy › Messages instead, so Settings
                    // could not create one. Making a key here also sets the key mode (`makeKey`).
                    Button { explaining = true } label: {
                        HStack { Text("Create Chat Key"); if generating { Spacer(); ProgressView() } }
                    }
                    .disabled(generating)
                }
            } header: {
                Text(isSet ? "Your Chat Key" : "")
            } footer: {
                // "make it can call and message who know the pin" — owner, 2026-09-11. A pin makes
                // the chat accepted, and an accepted chat is what "friend" means for calls too.
                Text("Anyone with your Chat Key can message and call you. Share it only with people you trust.")
            }

            if isSet {
                Section {
                    // ⛔ RESET, NOT CHANGE (owner 2026-10-27): a new random key from the server.
                    Button { confirmReset = true } label: {
                        HStack { Text("Reset Chat Key"); if generating { Spacer(); ProgressView() } }
                    }
                    .disabled(generating)
                    Button(role: .destructive) { confirmRemove = true } label: {
                        HStack { Text("Remove Chat Key"); if removing { Spacer(); ProgressView() } }
                    }
                    .disabled(removing)
                } footer: {
                    // Spec §22: rotating controls NEW access only.
                    Text("Resetting gives you a new key and the old one stops working. People who already used it stay in your chats.")
                }
            }

            // Your own digits: the Fariin Plus feature `chatKey` (owner 2026-11-19). ⛔ ONLY FOR
            // ACCOUNTS ALLOWED TO SEE PLUS (`PlusStore.visible`, today @v): everyone else never sees
            // this row, and the server refuses them too. With Plus the row opens the page that
            // chooses the key; without it, the Fariin Plus page.
            if ChatPin.showsChooseOwn {
                Section {
                    if ChatPin.mayChooseOwn {
                        NavigationLink {
                            ChooseChatKeyPage {
                                isSet = true
                                mine = ChatPin.mine
                                setAt = ChatPin.lastSetAt
                                copied = false
                                failure = ""
                                ChatPinPage.syncMessagesMode(keyExists: true)
                            }
                        } label: {
                            chooseOwnKeyLabel(locked: false)
                        }
                        .disabled(generating || rolling)
                    } else {
                        // Locked (owner 2026-11-20): the feature's Plus sheet, not a pushed page.
                        Button { PlusStore.presentLocked(feature: "chatKey") } label: {
                            chooseOwnKeyLabel(locked: true)
                        }
                        .disabled(generating || rolling)
                    }
                } footer: {
                    Text("Fariin makes a random 6-digit key for you, different from everyone else's.")
                }
            }

            if !failure.isEmpty {
                Section { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Chat Key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        // ⛔ EVERY VISIT, NOT THE FIRST — audit L2. `.task` runs once per view lifetime and
        // `@State isSet` is seeded once, so a page SwiftUI had kept alive went on showing what the
        // server said the first time: remove the key on another phone, come back here, and this one
        // still offered to "Change" a key that no longer existed. `onAppear` is the re-entry.
        .task {
            // The Privacy door already explained the key and the person said "Got it": start at
            // once rather than after the status round trip (up to 8 s of a page doing nothing).
            if autoCreate, !autoStarted {
                autoStarted = true
                introOffered = true   // already shown by the Privacy page
                makeKey()
            } else {
                ChatPin.warmGenerate()
            }
            await refresh()
        }
        .onAppear { Task { await refresh() } }
        .sheet(isPresented: $explaining, onDismiss: {
            // Only when "Got it" was pressed; the ✕ leaves this false and nothing follows.
            if continueToKeypad { continueToKeypad = false; makeKey() }
        }) {
            ChatKeyIntroSheet { continueToKeypad = true }
        }
        .alert("Reset your Chat Key?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { makeKey() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll get a new key and the old one will stop working.")
        }
        .alert("Remove your Chat Key?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Nobody will be able to use it to message you. People who already did stay in your chats.")
        }
    }

    /// What this phone knows is shown at once; the server's answer refines it. A phone that could
    /// not ask keeps what it had rather than flipping to "not set".
    private func refresh() async {
        let answer = await ChatPin.refreshStatus()
        // A key being made right now outranks a status answer read before it existed.
        guard !generating, !rolling else { checking = false; return }
        if let set = answer {
            isSet = set
            ChatPinPage.syncMessagesMode(keyExists: set)
        }
        mine = ChatPin.mine
        setAt = ChatPin.lastSetAt
        checking = false
        // ⛔ THE EXPLAINER NEVER OPENS BY ITSELF (owner 2026-11-05, build 1098: opening Chat Key by
        // mistake threw the sheet at him). It opens only from "Create Chat Key"; "Got it" there makes
        // the key. Reverses the same day's open-on-arrival.
    }

    /// ⛔ KEY EXISTS ⇔ "People who know my key" (owner 2026-11-05). Only ever called with a real
    /// server answer or right after a successful create / remove, never on a failed status check.
    /// Hidden by the admin panel: the stored choice is left alone, as the Privacy page does.
    @MainActor
    static func syncMessagesMode(keyExists: Bool) {
        let mode = PrivacyPrefs.mine("messages")
        if keyExists {
            guard MsgPolicy.shared.chatKeyVisible, mode != .contacts else { return }
            PrivacyPrefs.setMine("messages", .contacts)
        } else if mode == .contacts {
            PrivacyPrefs.setMine("messages", .everyone)
        }
    }

    /// A new random key from the server, shown here at once.
    private func makeKey() {
        guard !generating else { return }
        // The tap on Reset / Get a Chat Key buzzes as the digits start to spin (owner 2026-10-27).
        Haptics.impact(.medium)
        generating = true
        rollingTo = nil
        // No fade: a fade showed the old key under the zeroes for a moment (owner 2026-10-28).
        rolling = true
        Task {
            do {
                // The digits spin until the key arrives, then settle one by one (`ChatKeySlotView`),
                // which shows it and ends the roll.
                let pin = try await ChatPin.generate()
                // A key exists now, so the Messages mode is the key mode (owner 2026-11-05).
                ChatPinPage.syncMessagesMode(keyExists: true)
                setAt = ChatPin.lastSetAt
                copied = false
                failure = ""
                rollingTo = pin
            } catch {
                rolling = false
                failure = error.localizedDescription
            }
            generating = false
        }
    }

    private func remove() {
        removing = true
        Task {
            do {
                try await ChatPin.remove()
                isSet = false
                mine = nil
                failure = ""
                // ⛔ AND THE MODE THAT DEPENDED ON IT COMES BACK TO EVERYONE — owner, 2026-09-11,
                // reporting the other half of this: a Messages setting of "People who know my key"
                // with no key is an account nobody new can contact at all. Removing the key here is
                // the one moment we KNOW that has happened, so it is healed at the source rather
                // than left for the privacy page to notice on its next visit (it does that too).
                ChatPinPage.syncMessagesMode(keyExists: false)
            } catch {
                failure = error.localizedDescription
            }
            removing = false
        }
    }
}

/// Choosing a pin: the same plate and keypad as entering one, with Save instead of Enter.
struct ChatPinSetSheet: View {
    let onSaved: () -> Void

    /// Spelled out for the reason `ChatPinEntrySheet`'s is.
    init(onSaved: @escaping () -> Void) { self.onSaved = onSaved }

    @Environment(\.dismiss) private var dismiss
    @State private var pin = ""
    @State private var busy = false
    @State private var failure = ""
    @FocusState private var focused: Bool
    // ⛔ NO CONFIRM STEP — owner, 2026-09-11: "revert U6, I don't want the Chat Key to be entered
    // twice. Keep the original flow: the user enters the Chat Key once and saves it directly."
    //
    // The audit's reasoning was that the digits are never echoed while typing, so a slip becomes
    // your key silently. His answer stands on its own: the key IS echoed the moment it is saved —
    // `ChatPinPage` shows it back in full, spaced out, with Copy and Share — so a mistyped key is
    // visible on the very next screen and costs one tap on Change to correct. A second pass buys a
    // check the page already performs.
    //
    // ⚠️ THE REST OF THE AUDIT'S WORK ON THIS SHEET STAYS: the keypad rests while a request is in
    // flight, the saved value is frozen when it is sent, the handoff runs a runloop turn after the
    // dismissal, and there is a way out that is not a guess.

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // ⛔ THE TITLE OCCUPIES THE X'S OWN BAND — owner, 2026-09-11: "X button and text
                // they are ovoloping". The X is an overlay, so it takes no room in this stack: the
                // title was 22 tall at a 26 inset and the sentence under it began at 56, while the
                // button — 48 tall at a 12 inset — reaches 60. The sentence is full width, so its
                // first line ran straight under it.
                //
                // A 48-tall row at the same 12 inset makes the header exactly as tall as the
                // button beside it, so the title stays centred on the X and everything after it
                // starts below 60 by construction rather than by a number that happens to clear.
                // The entry sheet's header is the same row, for the same reason.
                Text("Choose a Chat Key")
                    .font(.headline)
                    .frame(height: 48)
                    .padding(.top, 12)
                Text("\(ChatPin.minDigits) to \(ChatPin.maxDigits) digits. Anyone who knows it can message and call you directly.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                    .padding(.horizontal, 24)

                // ⛔ ONE PLAIN FIELD AND THE SYSTEM NUMBER KEYS — owner, 2026-09-16, with the design
                // he wants drawn out: "redesign plz make it like this designer exactly … also use
                // keyboard numbers".
                //
                // ⚠️ THIS REVERSES THE 2026-09-11 SHEET, which is the one that shipped in build 745
                // on the morning he asked. The digits plate and `ChatPinKeypad` were built for this
                // screen that day; his new design uses neither. Both are LEFT IN THE FILE, not
                // deleted: `ChatPinEntrySheet` still draws both, and that sheet was not in his ask.
                //
                // The digits never echo, so the field is secure and stays empty-looking until the
                // keyboard fills it; the count below is what tells him the typing is landing.
                SecureField("", text: $pin)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 26, weight: .regular, design: .rounded))
                    .monospacedDigit()
                    .focused($focused)
                    .disabled(busy)
                    .frame(maxWidth: .infinity)
                    .frame(height: 64)
                    .background(Color(.secondarySystemFill),
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 20)
                    .padding(.top, 24)
                    // ⚠️ A `numberPad` HAS NO RETURN KEY AND NO WAY TO REFUSE A PASTE, so the field
                    // is the wrong place to trust. Non-digits are stripped and the length is capped
                    // here, which is also what stops a paste from carrying the key past its maximum.
                    .onChange(of: pin) { _, new in
                        let digits = String(new.filter(\.isNumber).prefix(ChatPin.maxDigits))
                        if digits != new { pin = digits }
                    }

                // His line, in his two weights: the sentence grey, the requirement itself solid.
                (Text("PIN must be at least ").foregroundColor(Color(.secondaryLabel))
                 + Text("\(ChatPin.minDigits) to \(ChatPin.maxDigits) digits").foregroundColor(Color(.label)))
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                    .padding(.horizontal, 24)

                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(height: 20)
                    .padding(.top, 6)
                    .opacity(failure.isEmpty ? 0 : 1)
            }
        }
        // The keys are the point of the screen, so they are up when it opens rather than after a tap.
        .onAppear { focused = true }
        // ⛔ SAVE IS ANCHORED TO THE SHEET, NOT PARKED AFTER THE KEYPAD — owner, 2026-09-11: "the
        // Save button position is wrong", with the dead band under it circled.
        //
        // ⚠️ IT WAS THE LAST ITEM IN A `ScrollView`'s stack, and this sheet opens at a detent
        // (0.72) taller than its own content. A scroll view lays its content out from the top and
        // leaves whatever is left over BELOW it, so Save came to rest somewhere in the middle of
        // the sheet with an empty band beneath — which reads as a mistake rather than as space.
        //
        // A `safeAreaInset` is the system-positioned place for a sheet's one action: it is pinned to
        // the bottom edge, it keeps clear of the home indicator on its own, the keypad above it
        // scrolls under it when the sheet is dragged to `.large`, and it stays reachable at every
        // detent instead of moving with the content. That is his own distinction — the keypad is app
        // content inside the safe area, the action is edge-attached.
        .safeAreaInset(edge: .bottom) {
            // ⛔ BLUE, AND IT SAYS CONTINUE — his 2026-09-16 design. `ChatPinSubmitButton` is the
            // black-on-white capsule from his third screenshot of 09-11 and it is SHARED with
            // `ChatPinEntrySheet`, which he did not ask about, so this sheet carries its own button
            // rather than repainting both.
            ChatKeyContinueButton(enabled: ChatPin.isValid(pin), busy: busy) { save() }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                // ⚠️ 8, NOT THE OLD 16. A `safeAreaInset` already sits above the home indicator, so
                // the old bottom padding would now be stacked on top of that inset and push the
                // button up off the edge again — the same gap, smaller.
                .padding(.bottom, 8)
        }
        // The same way out as the entry sheet — see the note there (audit U5).
        .overlay(alignment: .topLeading) {
            CloseXButton { dismiss() }
                .padding(.leading, 12)
                .padding(.top, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        // ⛔ ONE TALL DETENT NOW, AND THE 09-11 ARITHMETIC IS GONE WITH THE KEYPAD IT MEASURED.
        // `sheetHeight` summed a header, a plate and four rows of our own keys; none of those are on
        // this screen any more, and a sheet that hugs 200pt of content would put Continue in the
        // middle of the phone. His design is a full page with the keys under it — that is `.large`,
        // and the anchored button rides above the keyboard on its own.
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .onChange(of: pin) { _, _ in failure = "" }
    }

    // ⛔ `sheetHeight` IS DELETED HERE, 2026-09-16, and its arithmetic went with the keypad. It read
    // `479 + 74 + WallpaperPickerSheet.bottomInset` — a header, the sentence, the digits plate, the
    // failure line and four rows of our own keys — and every term after the sentence is off this
    // screen now. `ChatPinEntrySheet` keeps its own, which still measures a plate and a keypad that
    // are still there.

    private func save() {
        guard ChatPin.isValid(pin), !busy else { return }
        busy = true
        // Frozen here rather than read inside the Task, so a key press landing in the same turn
        // cannot change what is saved — audit L6's other half, which stays.
        let chosen = pin
        Task {
            do {
                try await ChatPin.set(chosen)
                busy = false
                // Handed to the next runloop turn for the reason the entry sheet's is — audit U3.
                dismiss()
                let handoff = onSaved
                DispatchQueue.main.async { handoff() }
            } catch {
                busy = false
                // The typed key stays on screen: it was refused by the server, not mistyped, and
                // clearing it would make the person re-enter something that was already right.
                failure = error.localizedDescription
            }
        }
    }
}

/// CHOOSE YOUR OWN KEY (Fariin Plus feature `chatKey`, owner 2026-11-19). Pushed from the Chat Key
/// page for an account that has the feature "on". A plain settings page: the key in one field with
/// the number keys up, the rules under it ticking as they are met, Save in the bar.
///
/// The rules are the server's (`ownKey.js` in functions-chatpin, mirrored in `ChatPin.ownKeyProblem`):
/// 4 to 6 digits, which is what the Enter sheet on both apps accepts; not one digit repeated; not a
/// straight run up or down. Whether somebody else holds it only the server knows, and it claims the
/// key in one transaction, so two people saving the same digits at once cannot both get it.
///
/// The digits are shown while typing (unlike someone else's key in the Enter sheet): this is your
/// own key, and the Chat Key page shows it in full the moment it is saved anyway.
struct ChooseChatKeyPage: View {
    let onSaved: () -> Void
    /// The Fariin Plus feature preview: the digits typed so far, from the caller. The page cannot be
    /// typed in or saved, and asks for no keyboard. Nil everywhere else.
    private let previewKey: String?

    init(onSaved: @escaping () -> Void) {
        self.onSaved = onSaved
        self.previewKey = nil
    }

    /// The page as the Fariin Plus preview shows it, with `previewKey` typed in.
    init(previewKey: String) {
        self.onSaved = {}
        self.previewKey = previewKey
    }

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var busy = false
    @State private var failure = ""
    @FocusState private var focused: Bool

    /// What the field holds: the typed key, or the preview's.
    private var shown: String { previewKey ?? key }
    private var field: Binding<String> {
        if let previewKey { return .constant(previewKey) }
        return $key
    }

    private var lengthMet: Bool { ChatPin.isValid(shown) }
    private var repeatMet: Bool { shown.count >= ChatPin.minDigits && !ChatPin.isRepeat(shown) }
    private var runMet: Bool { shown.count >= ChatPin.minDigits && !ChatPin.isRun(shown) }
    private var ready: Bool { ChatPin.ownKeyProblem(shown) == nil }

    var body: some View {
        List {
            Section {
                TextField("Enter your key", text: field)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .focused($focused)
                    .disabled(busy)
                    .padding(.vertical, 6)
                    // A number pad cannot refuse a paste: anything but ASCII digits is dropped and
                    // the length capped here.
                    .onChange(of: key) { _, new in
                        let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(ChatPin.maxDigits))
                        if digits != new { key = digits }
                        failure = ""
                    }
            } footer: {
                Text("Your current key stops working when you save. People who already used it stay in your chats.")
            }

            Section {
                rule("\(ChatPin.minDigits) to \(ChatPin.maxDigits) digits", met: lengthMet)
                rule("Not one digit repeated, like 1111", met: repeatMet)
                rule("Not a run, like 1234 or 4321", met: runMet)
            } header: {
                Text("Rules")
            } footer: {
                Text("Every Chat Key is different. If someone already has this one, you'll be asked to choose another.")
            }

            if !failure.isEmpty {
                Section { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Choose Your Own Key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if busy {
                    ProgressView()
                } else {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .disabled(!ready)
                }
            }
        }
        .allowsHitTesting(previewKey == nil)
        .onAppear { if previewKey == nil { focused = true } }
    }

    private func rule(_ text: String, met: Bool) -> some View {
        Label {
            Text(text).foregroundStyle(.primary)
        } icon: {
            Image(systemName: met ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(met ? Color.green : Color(.tertiaryLabel))
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(met ? "Met" : "Not met")
    }

    private func save() {
        guard previewKey == nil, ready, !busy else { return }
        busy = true
        // Frozen here, so a key press in the same turn cannot change what is saved.
        let chosen = key
        Task {
            do {
                try await ChatPin.set(chosen)
                busy = false
                Haptics.notify(.success)
                onSaved()
                dismiss()
            } catch {
                busy = false
                // The digits stay: the server refused them (taken, or a limit), they were not mistyped.
                failure = error.localizedDescription
            }
        }
    }
}

/// ⛔ THE KEY IS COUNTED UP TO, LIKE A METER (owner 2026-10-28, his video): six zeroes while the
/// server chooses; once the key is here the whole number counts up from 000000 to it, every digit
/// rolling upward, fast first and slowing at the end, all six stopping together. Then `onDone`
/// shows the key as usual.
///
/// ⚠️ `shown` IS RESET AT THE START OF EVERY RUN. The old version kept its "how many have stopped"
/// count from the last Reset, so the second Reset flashed the whole key and then rolled again.
struct ChatKeySlotView: View {
    /// nil while the server is still choosing: the zeroes wait.
    let final: String?
    let onDone: () -> Void
    @State private var shown = Array(repeating: 0, count: 6)
    private let count = 6

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { i in
                Text(String(shown[i]))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(shown[i])))
                    .frame(width: 22)
                    .clipped()
            }
        }
        .accessibilityLabel(final == nil ? "Making your Chat Key" : "Your Chat Key")
        .task(id: final) {
            shown = Array(repeating: 0, count: count)
            guard let f = final, f.count == count, let target = Int(f) else { return }
            // The zeroes hold a beat before counting, as in his video.
            try? await Task.sleep(nanoseconds: 300_000_000)
            let steps = 40
            for s in 1...steps {
                guard !Task.isCancelled else { return }
                let t = Double(s) / Double(steps)
                let eased = 1 - pow(1 - t, 3)
                let value = s == steps ? target : Int(Double(target) * eased)
                let text = String(value)
                let digits = (String(repeating: "0", count: max(0, count - text.count)) + text)
                    .compactMap(\.wholeNumberValue)
                withAnimation(.snappy(duration: 0.18)) { shown = digits }
                if s % 4 == 0 { Haptics.impact(.light) }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            // All six stopped: the success buzz (owner 2026-10-27).
            Haptics.notify(.success)
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            onDone()
        }
    }
}
