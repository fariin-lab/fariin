import SwiftUI

// Full-screen "Disappearing Messages" picker (standard style): a description, a radio list
// of durations, and a Custom Time sub-picker. X cancels, checkmark commits the highlighted timer.
struct DisappearingMessagesView: View {
    let cid: String
    var onApply: (Int) -> Void
    /// Pushed onto a navigation stack (Group Settings, owner 2026-10-20) rather than a sheet: no
    /// stack of its own and no X, the back arrow instead.
    var pushed = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Int
    @State private var showCustom = false

    private var dark: Bool { scheme == .dark }

    // Preset durations (seconds), matching the mockup.
    private let presets: [(String, Int)] = [
        ("Off", 0), ("4 weeks", 2_419_200), ("1 week", 604_800), ("1 day", 86_400),
        ("8 hours", 28_800), ("1 hour", 3_600), ("5 minutes", 300), ("30 seconds", 30),
    ]

    init(cid: String, current: Int, pushed: Bool = false, onApply: @escaping (Int) -> Void) {
        self.pushed = pushed
        self.cid = cid; self.onApply = onApply
        _selected = State(initialValue: current)
    }

    var body: some View {
        if pushed { page } else { NavigationStack { page } }
    }

    private var page: some View {
        Group {
            // Native inset-grouped List (not a custom card): standard rows, dividers, checkmark + chevron.
            List {
                Section {
                    ForEach(Array(presets.enumerated()), id: \.offset) { _, opt in
                        optionRow(opt.0, opt.1)
                    }
                    Button { showCustom = true } label: {
                        HStack(spacing: 0) {
                            checkSlot(isCustomSelected)
                            Text("Custom Time").foregroundStyle(.primary)
                            Spacer()
                            // Selected custom duration as a trailing gray value (native detail style),
                            // not inline parentheses.
                            if isCustomSelected {
                                Text(ChatService.disappearLabel(selected))
                                    .foregroundStyle(.secondary)
                                    .padding(.trailing, 6)
                            }
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    // NOT "after they have been seen", which is what this said and is not what the
                    // code does. `ThreadRepository.sweepExpired` and `rebuild` both measure from
                    // `createdAt`, so the clock starts when a message is SENT and runs whether
                    // anybody opened the chat or not. Telling people it waits for a read would have
                    // them expect a message to sit there safely until it was seen.
                    // cid "" = Settings > Privacy: the default timer for new chats, not one chat.
                    Text(cid.isEmpty
                         ? "New chats you start get this timer: their messages disappear once the chosen time has passed since they were sent."
                         : Conversation.Right.isChannel(cid)
                         ? "New posts in this channel disappear for every follower once the chosen time has passed since they were posted."
                         : "New messages in this chat disappear once the chosen time has passed since they were sent, whether or not they have been read.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .textCase(nil)   // keep normal case (not the uppercased section-header style)
                        .padding(.bottom, 6)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Disappearing Messages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !pushed {
                    if #available(iOS 26.0, *) {
                        ToolbarItem(placement: .cancellationAction) { CloseXButton { dismiss() } }
                            .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .cancellationAction) { CloseXButton { dismiss() } }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        // Panel switch "Auto-delete" (owner 2026-12-04): turning it OFF is always allowed.
                        if selected != 0, AppFeature.refused(.autoDelete) { return }
                        onApply(selected); dismiss()
                    } label: {
                        Image(systemName: "checkmark").font(.headline).foregroundStyle(Color.fariinAction)
                    }
                }
            }
            .sheet(isPresented: $showCustom) {
                CustomTimePicker(seconds: selected) { selected = $0 }
            }
        }
    }

    // Fixed-width leading checkmark GUTTER (native picker-list style): every row's text shares the
    // same indent whether or not it's selected — the old inline checkmark shifted only the selected
    // row's text to the right.
    @ViewBuilder private func checkSlot(_ on: Bool) -> some View {
        ZStack {
            if on { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Color.fariinAction) }
        }
        .frame(width: 34, alignment: .leading)
    }

    private func optionRow(_ label: String, _ seconds: Int) -> some View {
        Button { selected = seconds } label: {
            HStack(spacing: 0) {
                checkSlot(selected == seconds)
                Text(label).foregroundStyle(.primary)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // The custom row is selected when the value isn't one of the presets.
    private var isCustomSelected: Bool { selected != 0 && !presets.contains { $0.1 == selected } }
}

// A value + unit wheel picker for a custom disappearing timer.
private struct CustomTimePicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: Int
    @State private var unit: Unit
    var onDone: (Int) -> Void

    enum Unit: String, CaseIterable, Identifiable {
        case seconds, minutes, hours, days, weeks
        var id: String { rawValue }
        var mult: Int { switch self { case .seconds: 1; case .minutes: 60; case .hours: 3600; case .days: 86400; case .weeks: 604800 } }

        /// ⛔ THE NUMBERS THIS UNIT IS ALLOWED TO TAKE (owner, 2026-08-21: "custom 1 secends
        /// 2 secemds upto 5 remove plz lets start 30secemds").
        ///
        /// Seconds start at THIRTY, which is where the preset list starts as well, so the two halves
        /// of this screen finally agree on a floor. Anything shorter was never a real timer: a
        /// message is not always on screen when it is written, and five seconds is gone before the
        /// person it was sent to has looked at their phone.
        ///
        /// Every unit stops where the next one begins rather than running to 99. Sixty seconds IS a
        /// minute and twenty-four hours IS a day, and offering both spellings of the same duration
        /// is how a picker ends up with two ways to say one thing and a label that disagrees with
        /// what was chosen. Weeks stop at twelve because the longest preset is four.
        var range: ClosedRange<Int> {
            switch self {
            case .seconds: 30...59
            case .minutes: 1...59
            case .hours:   1...23
            case .days:    1...30
            case .weeks:   1...12
            }
        }
    }

    /// The smallest timer this screen will produce, in seconds. The preset list uses it too, so
    /// there is one number rather than two that have to be kept level.
    static let floorSeconds = 30

    init(seconds: Int, onDone: @escaping (Int) -> Void) {
        self.onDone = onDone
        // Seed the wheels from the current value (largest whole unit that fits), never below the
        // floor — an old chat set to 5 seconds opens on 30 rather than on a wheel with no selection.
        let s = max(Self.floorSeconds, seconds)
        let u: Unit = [.weeks, .days, .hours, .minutes, .seconds].first { s % $0.mult == 0 && s / $0.mult >= 1 } ?? .seconds
        _unit = State(initialValue: u)
        _value = State(initialValue: min(max(s / u.mult, u.range.lowerBound), u.range.upperBound))
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                Picker("", selection: $value) {
                    ForEach(Array(unit.range), id: \.self) { Text("\($0)").tag($0) }
                }.pickerStyle(.wheel).frame(maxWidth: .infinity)
                Picker("", selection: $unit) {
                    ForEach(Unit.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }.pickerStyle(.wheel).frame(maxWidth: .infinity)
            }
            // ⚠️ THE NUMBER WHEEL HAS TO BE PULLED BACK INTO RANGE WHEN THE UNIT MOVES, or a wheel
            // sitting on 45 that is switched to Hours holds a value its own list no longer contains:
            // the wheel draws blank, nothing is selected, and Set commits the number that is not
            // there. This is why every unit's range starts at its own lower bound rather than at 1.
            .onChange(of: unit) { _, u in
                value = min(max(value, u.range.lowerBound), u.range.upperBound)
            }
            .padding()
            .navigationTitle("Custom Time")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CloseXToolbarItem(placement: .cancellationAction) { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    // BLUE, like every confirm on iOS and like the checkmark on the screen behind
                    // it (his ask). A toolbar confirmationAction draws in the label's own colour,
                    // and plain `Button("Set")` inherits the sheet's, which came out black.
                    Button("Set") { onDone(value * unit.mult); dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.fariinAction)
                }
            }
            .presentationDetents([.height(320)])
        }
    }
}
