import SwiftUI
import UIKit

// ⛔ DELETE A GROUP FROM THE CHAT LIST — owner 2026-10-27, with the reference app's alert: the group's
// photo on top, "Delete Group", "Are you sure you want to leave <name>?", a red Delete Group and a
// Cancel. A SwiftUI `.alert` has no room for a picture, so this is its own centred card.
//
// Confirming leaves the group the way the group page's Leave does (`LeaveGroupUndo`: out of the list
// at once, an Undo bar, the real leave 5 s later). The owner is told who takes over first, the same
// line the group page shows, so leaving from the list never hands a group on unannounced.

/// Its own window over everything (the `AppUpdateGate` way), so the dim covers the tab bar too and
/// no sheet slides up underneath it.
@MainActor enum LeaveGroupAlertDoor {
    private static var window: UIWindow?

    static func show(_ conv: Conversation) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: LeaveGroupAlert(conv: conv) { close() })
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }

    private static func close() {
        window?.isHidden = true
        window = nil
    }
}

struct LeaveGroupAlert: View {
    let conv: Conversation
    let onClose: () -> Void

    @State private var shown = false
    private var me: String { AuthService.shared.uid ?? "" }
    private var name: String { conv.displayName(me) }
    /// ⛔ A CHANNEL IS LEFT AS A CHANNEL (owner 2026-10-30: "places where the channel takes the group
    /// way"). From the chat list a channel said "Delete Group" and ran the group leave, which a
    /// follower (not a member) cannot do, so he stayed following. A follower unfollows here, as the
    /// channel page's Leave does; words say channel.
    private var isChannel: Bool { conv.isChannel }
    private var followerOnly: Bool { conv.isChannel && conv.isFollower(me) }
    /// A channel's OWNER is never offered Leave here, as on the channel page (GroupInfoView hides
    /// Leave from the owner): the owner leaving empties the channel and the server removes it from
    /// every follower. The swipe asks the channel page's own Delete Channel question instead, in the
    /// same red words, and runs the same delete (with its Undo).
    private var ownsChannel: Bool { conv.isChannel && conv.isOwner(me) }
    private var actionTitle: String { ownsChannel ? "Delete Channel" : isChannel ? "Leave Channel" : "Delete Group" }

    /// The heir `ChatService.leaveGroup` picks: the longest-serving admin still a member, else the
    /// longest-serving member.
    private var ownerLine: String? {
        guard conv.isOwner(me), !ownsChannel else { return nil }
        guard let heir = conv.admins.first(where: { $0 != me && conv.users.contains($0) })
                ?? conv.users.first(where: { $0 != me }) else { return nil }
        let who = conv.names[heir].flatMap { $0.isEmpty ? nil : $0 } ?? "another member"
        return "You own this \(isChannel ? "channel" : "group"), so \(who) will become the owner."
    }

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.35 : 0)
                .ignoresSafeArea()
                .onTapGesture { close() }
            if shown {
                card
                    .transition(.scale(scale: 1.08).combined(with: .opacity))
            }
        }
        // Opened on the same spring as before; closed by `close()` on its own curve, which says when
        // it has finished.
        .onAppear { withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = true } }
    }

    private var card: some View {
        VStack(spacing: 0) {
            AvatarView(name: name, photoUrl: conv.displayPhoto(me), size: 64)
                .avatarSquircle(isChannel)
                .padding(.top, 22)
            Text(actionTitle)
                .font(.system(size: 17, weight: .semibold))
                .padding(.top, 12)
            Group {
                if ownsChannel {
                    Text("This permanently deletes the channel and all its posts for everyone. Its followers lose it too. This cannot be undone.")
                } else {
                    Text("Are you sure you want to leave ") + Text(name).bold() + Text("?")
                }
            }
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .padding(.top, 6).padding(.horizontal, 20)
            if let ownerLine {
                Text(ownerLine)
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6).padding(.horizontal, 20)
            }
            VStack(spacing: 8) {
                button(ownsChannel ? "Delete for Everyone" : actionTitle, color: .red, weight: .semibold) {
                    if ownsChannel {
                        LeaveGroupUndo.shared.start(cid: conv.id, title: name, kind: .deleteChannel)
                    } else if followerOnly {
                        // The Undo bar too (owner 2026-11-16), as a group's leave has.
                        LeaveGroupUndo.shared.start(cid: conv.id, title: name, kind: .unfollow)
                    } else {
                        LeaveGroupUndo.shared.start(cid: conv.id, title: name)
                    }
                    close()
                }
                button("Cancel", color: .primary, weight: .regular) { close() }
            }
            .padding(.horizontal, 14).padding(.top, 18).padding(.bottom, 14)
        }
        .frame(width: 290)
        // Liquid glass, as the system's own alerts (owner 2026-10-27).
        .liquidGlass(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private func button(_ title: String, color: Color, weight: Font.Weight,
                        _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: weight))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity).frame(height: 48)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// The card and the dim fade to the end before the window goes (it was pulled at a fixed 0.2 s,
    /// while the 0.3 spring was still running, so the last frames were cut off). Once only.
    private func close() {
        guard shown else { return }
        withAnimation(.easeOut(duration: 0.2)) { shown = false } completion: { onClose() }
    }
}

// ⛔ A PLAIN CONFIRM IN THE SAME CARD (owner 2026-11-11: deleting channel posts showed the group
// admin sheet). Title, one short line, a red action pill and Cancel, stacked: the Leave/Delete
// Group card above without the photo. Its own window, so it sits over the selection bar too.
@MainActor enum GlassConfirmDoor {
    private static var window: UIWindow?

    static func show(title: String, message: String, confirm: String,
                     cancel: String = "Cancel", confirmColor: Color = .red,
                     second: String? = nil, onSecond: (@MainActor () -> Void)? = nil,
                     onConfirm: @escaping @MainActor () -> Void) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: GlassConfirmAlert(title: title, message: message,
                                                                   confirm: confirm, onConfirm: onConfirm,
                                                                   onClose: { close() },
                                                                   cancel: cancel, confirmColor: confirmColor,
                                                                   second: second, onSecond: onSecond))
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }

    private static func close() {
        window?.isHidden = true
        window = nil
    }
}

struct GlassConfirmAlert: View {
    let title: String
    let message: String
    let confirm: String
    let onConfirm: @MainActor () -> Void
    let onClose: () -> Void
    /// "Cancel" and a red action by default; a plain question (Backup PIN nudge) passes its own.
    var cancel: String = "Cancel"
    var confirmColor: Color = .red
    /// An optional second action between the confirm and Cancel (live location: Open Live Map).
    var second: String? = nil
    var onSecond: (@MainActor () -> Void)? = nil

    @State private var shown = false

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.35 : 0)
                .ignoresSafeArea()
                .onTapGesture { close() }
            if shown {
                card
                    .transition(.scale(scale: 1.08).combined(with: .opacity))
            }
        }
        // Opened on the same spring as before; closed by `close()` on its own curve, which says when
        // it has finished.
        .onAppear { withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = true } }
    }

    private var card: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 22).padding(.horizontal, 20)
            Text(message)
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .padding(.top, 6).padding(.horizontal, 20)
            VStack(spacing: 8) {
                button(confirm, color: confirmColor, weight: .semibold) {
                    onConfirm()
                    close()
                }
                if let second {
                    button(second, color: .primary, weight: .semibold) {
                        onSecond?()
                        close()
                    }
                }
                button(cancel, color: .primary, weight: .regular) { close() }
            }
            .padding(.horizontal, 14).padding(.top, 18).padding(.bottom, 14)
        }
        .frame(width: 290)
        .liquidGlass(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private func button(_ title: String, color: Color, weight: Font.Weight,
                        _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: weight))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity).frame(height: 48)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// The card and the dim fade to the end before the window goes (it was pulled at a fixed 0.2 s,
    /// while the 0.3 spring was still running, so the last frames were cut off). Once only.
    private func close() {
        guard shown else { return }
        withAnimation(.easeOut(duration: 0.2)) { shown = false } completion: { onClose() }
    }
}

/// ⛔ THE UNDO BAR WHEREVER THE LEAVE HAPPENED (owner 2026-11-20: a channel left from Settings >
/// Fariin News went back to Settings with no Undo; it only lived on the chat list). The chat list's
/// "You left the channel. Undo" bar as its own view, so any screen a channel can be opened from
/// hosts the same bar over the same `LeaveGroupUndo` state. `notice`: the chat list's folder line.
struct LeaveUndoBar: View {
    var notice: String? = nil
    /// An open chat hosting the bar (owner 2026-11-21: Clear Messages goes back to the chat with
    /// the Undo bar): only that chat's own clear and its failure show there.
    var onlyChat: String? = nil
    /// The Undo bar following a finger down (swiped away = done now).
    @State private var undoDragY: CGFloat = 0

    /// Quiet grey, not the action black (owner 2026-10-31: "the black is too noisy"): a medium grey
    /// by day (his pick, from the reference app's bar), a dark grey at night; white words on both.
    static let fill = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(white: 0.17, alpha: 1) : UIColor(white: 0.35, alpha: 1) })

    var body: some View {
        let leave = LeaveGroupUndo.shared
        let showsBar = barShown(leave)
        VStack(spacing: 8) {
            // ⛔ SOLID, WITH THE PHOTO (owner 2026-10-31: the glass bar was near invisible, he found
            // Undo too late and lost his channel). The group's photo and name so it says what went,
            // and a ring counting down the seconds left; Undo at the far end, 40 pt tall.
            if showsBar, let title = leave.barTitle {
                Button { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { leave.undo() } } label: {
                    HStack(spacing: 10) {
                        TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                            let left = max(0, leave.barEnds.timeIntervalSince(ctx.date))
                            ZStack {
                                Circle().stroke(Color.white.opacity(0.3), lineWidth: 2)
                                Circle().trim(from: 0, to: left / LeaveGroupUndo.window)
                                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: left)
                                Text("\(Int(left.rounded(.up)))")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .contentTransition(.numericText(countsDown: true))
                                    .animation(.smooth(duration: 0.25), value: Int(left.rounded(.up)))
                            }
                            .frame(width: 24, height: 24)
                        }
                        AvatarView(name: title, photoUrl: leave.barPhoto, size: 24)
                            .avatarSquircle(leave.barKind == .deleteChannel || (leave.barKind.isClear && leave.barIsChannel))
                        Text(Self.words(leave))
                            .font(.subheadline).lineLimit(1)
                        // Hugs its words, not the screen's width (owner 2026-10-31: full width was too long).
                        Text("Undo").font(.subheadline.weight(.semibold)).padding(.leading, 6)
                    }
                    .foregroundStyle(Color.white)
                    .padding(.leading, 8).padding(.trailing, 18)
                    .frame(height: 40)
                    .background(LeaveUndoBar.fill, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                // Swipe down to send it away: the leave or delete runs now (owner 2026-10-31).
                .offset(y: undoDragY)
                .gesture(DragGesture(minimumDistance: 8)
                    .onChanged { undoDragY = max(0, $0.translation.height) }
                    .onEnded { v in
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                            if v.translation.height > 24 || v.predictedEndTranslation.height > 60 { leave.commit() }
                            undoDragY = 0
                        }
                    })
                .accessibilityLabel("\(title). Undo")
                // Rises from below and settles, sinks away the same way.
                .transition(.move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.9, anchor: .bottom)))
            }
            if let failure = leave.failure, failureShown(leave) {
                Text(failure)
                    .font(.footnote).foregroundStyle(.red)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .liquidGlass(Capsule())
                    .onTapGesture {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                            leave.failure = nil; leave.failureCid = nil
                        }
                    }
                    .transition(.opacity)
            }
            // Plus chat folders: "Added to Work", "Removed from Work", "Already in Work" (G2, G3).
            // The same quiet grey bar, words only, gone by itself after two seconds.
            if let note = notice {
                Text(note)
                    .font(.subheadline).lineLimit(1)
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 18)
                    .frame(height: 40)
                    .background(LeaveUndoBar.fill, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 8)   // just above the tab bar (the layer already ends at its top)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: leave.barTitle)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: notice)
        // The failure line too: it is set from the clear's own task with no transaction, so its
        // `.transition(.opacity)` never ran and the red capsule cut in above the composer.
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: leave.failure)
    }

    /// What the bar says went. A clear: "All posts cleared." in a channel, "History cleared." in a group.
    private static func words(_ leave: LeaveGroupUndo) -> String {
        switch leave.barKind {
        case .deleteGroup: return "Group deleted."
        case .deleteChannel: return "Channel deleted."
        case .clearAll: return leave.barIsChannel ? "All posts cleared." : "History cleared."
        case .leave, .unfollow: return leave.barIsChannel ? "You left the channel." : "You left the group."
        case .newsUnfollow: return "Removed from Chats"   // News channel bar (newsfeed SPEC 8.8)
        }
    }

    /// An open chat shows only its own clear. Every other place shows the rest, and a clear only
    /// while its chat is not the one on screen (a wide window shows the list and the chat together).
    /// News' "Remove from Chats" keeps its page open too, so it is said there the same way.
    private func barShown(_ leave: LeaveGroupUndo) -> Bool {
        if let onlyChat { return leave.barKind.keepsChat && leave.barCid == onlyChat }
        guard leave.barKind.keepsChat, let cid = leave.barCid else { return true }
        return cid != AppRouter.shared.activeChatId
    }

    /// The same split for a failure: a failed clear is said in its own open chat.
    private func failureShown(_ leave: LeaveGroupUndo) -> Bool {
        if let onlyChat { return leave.failureCid == onlyChat }
        guard let cid = leave.failureCid else { return true }
        return cid != AppRouter.shared.activeChatId
    }
}
