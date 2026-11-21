import SwiftUI

// FARIIN PLUS: GIFT (feature `gifts`, owner 2026-11-19, approved look "12 GIFT"). Opened from the
// "Gift Fariin Plus" row on a person's profile and from the profile's ••• menu, both of which exist
// only while `PlusStore.giftsShown`.
//
// The page: their avatar and "To <Name>", the lengths the panel offers (plusConfig giftMonths) as
// cards, one line saying what happens, and Send Gift. The server (`plusGift`) decides everything
// again; a refusal comes back in its own plain words ("This person can't get Fariin Plus yet.").
// No payment yet (owner: decided later), so nothing here asks for one.

struct PlusGiftView: View {
    let uid: String
    let name: String
    let photoUrl: String?
    /// The Fariin Plus feature preview: the lengths offered, the one picked and whether the sent
    /// page shows, all from the caller. Nothing can be tapped and nothing is sent. Nil everywhere else.
    var preview: PlusGiftPreview? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var months: Int?
    @State private var sending = false
    @State private var sent: Int?
    @State private var errorText: String?

    private var store: PlusStore { PlusStore.shared }
    /// Gifts "locked": allowed to see Plus but without it. The server says PLUS_REQUIRED; the page
    /// says so up front instead of letting the button fail.
    private var locked: Bool { preview == nil && store.state("gifts") == .locked }
    private var shownName: String { name.isEmpty ? "this person" : name }
    private var offered: [Int] { preview?.months ?? store.giftMonths }
    private var picked: Int? { preview.map { $0.pick } ?? months }
    private var sentShown: Int? {
        if let preview { return preview.sent ? preview.pick : nil }
        return sent
    }

    var body: some View {
        NavigationStack {
            Group {
                if let sent = sentShown { doneContent(sent) } else { pickContent }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Gift Fariin Plus")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .tint(.primary)
                        .accessibilityLabel("Close")
                }
            }
            .alert("Gift not sent", isPresented: Binding(get: { errorText != nil },
                                                         set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorText ?? "")
            }
        }
        .allowsHitTesting(preview == nil)
        .onAppear {
            // The middle length when there are three or more (the approved look picks 3 of 1/3/12).
            if preview == nil, months == nil, !store.giftMonths.isEmpty {
                let list = store.giftMonths
                months = list.count >= 3 ? list[1] : list[0]
            }
        }
        // Gifts gone while the page is open (Plus hidden, gifts switched off): close it.
        .onChange(of: store.giftsShown) { _, shown in if preview == nil && !shown && sent == nil { dismiss() } }
    }

    // MARK: - Choosing

    private var pickContent: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                AvatarView(name: name, photoUrl: photoUrl, size: 64)
                Text("To \(shownName)").font(.headline).lineLimit(1)
            }
            .padding(.top, 8)

            HStack(spacing: 8) {
                ForEach(offered, id: \.self) { m in monthCard(m) }
            }

            Text("\(shownName) gets a message from Fariin, and Plus turns on right away.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            if locked {
                Text("Sending gifts comes with Fariin Plus.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }

            Spacer(minLength: 0)

            Button { Task { await send() } } label: {
                ZStack {
                    Text("Send Gift").opacity(sending ? 0 : 1)
                    if sending { ProgressView().tint(.white) }
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(Capsule().fill(PlusBadgeStyle.color))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(sending || picked == nil || locked)
            .opacity(picked == nil || locked ? 0.5 : 1)
        }
    }

    private func monthCard(_ m: Int) -> some View {
        let on = picked == m
        return Button { months = m } label: {
            VStack(spacing: 2) {
                Text("\(m)").font(.title2.weight(.bold)).foregroundStyle(.primary)
                Text(m == 1 ? "month" : "months").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(on ? PlusBadgeStyle.color : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(sending)
        .accessibilityLabel(m == 1 ? "1 month" : "\(m) months")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: - Sent

    private func doneContent(_ m: Int) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image("ic_gift").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 56, height: 56)
                .foregroundStyle(PlusBadgeStyle.color)
            Text("Gift Sent").font(.title2.weight(.bold))
            Text("Fariin Plus for \(m == 1 ? "1 month" : "\(m) months") is on for \(shownName) now.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
            Button { dismiss() } label: {
                Text("Done")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Capsule().fill(PlusBadgeStyle.color))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Sending

    private func send() async {
        guard preview == nil, let m = months, !sending, !locked else { return }
        sending = true
        defer { sending = false }
        do {
            try await store.gift(to: uid, months: m)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            sent = m
        } catch PlusStore.GiftError.refused(let text) {
            errorText = text
        } catch {
            errorText = "Couldn't send the gift. Check your connection and try again."
        }
    }
}

/// What the gift page shows inside the Fariin Plus feature preview (`PlusGiftView.preview`).
struct PlusGiftPreview: Equatable {
    var months: [Int]
    var pick: Int
    var sent: Bool
}
