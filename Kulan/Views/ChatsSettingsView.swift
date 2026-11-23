import SwiftUI
import Photos

// Settings > Chats. Sits between Appearance and Stories, on the owner's layout (2026-08-04).
//
// Same bones as every other settings sub-page: native List, one Section per idea, the explanation
// as the section FOOTER rather than a second line inside the row — that is what makes an iOS
// settings page read as one page instead of a stack of cards.
struct ChatsSettingsView: View {
    @AppStorage(AutoSaveToPhotos.defaultsKey) private var saveToPhotos = false
    @AppStorage(UnknownChatArchiver.defaultsKey) private var autoArchiveUnknown = false
    /// ⛔ THE SWITCH THAT MAKES THE LINK PREVIEW AVOIDABLE. Building one means THIS PHONE contacting
    /// the linked site before anything is sent, so it is a request the person makes whether they
    /// meant to or not — paste a link to ask somebody about it, delete it unsent, and the site has
    /// your address and the time. Theirs has exactly this setting for exactly this reason. Default
    /// on, as theirs is.
    @AppStorage("linkPreviewsEnabled") private var linkPreviews = true
    /// Multi-action swipe (owner 2026-11-08): off by default, and its up / down actions. See `MultiSwipe`.
    @AppStorage(MultiSwipe.onKey) private var swipeActions = false
    @AppStorage(MultiSwipe.upKey) private var swipeUp = MultiSwipe.Choice.upDefault.rawValue
    @AppStorage(MultiSwipe.downKey) private var swipeDown = MultiSwipe.Choice.downDefault.rawValue
    @State private var confirmClear = false
    @State private var clearing = false
    @State private var photosDenied = false
    /// ⛔ SO THE ROW HEARS ABOUT A NEW KEY — audit L1. `ChatPin.isSet` / `.mine` are statics over
    /// UserDefaults and the Keychain, which publish nothing; reading `version` here is what makes
    /// SwiftUI ask again after the key page has been and gone.
    private var pinState = ChatPinState.shared
    /// @Observable: the Chat Folders row follows Plus (and the folders' count) live.
    private var folders = ChatFoldersStore.shared

    private var chatCount: Int { ConversationsRepository.shared.conversations.count }

    var body: some View {
        List {
            // ⛔ CHAT PIN, FIRST ON THIS PAGE — owner, 2026-09-11: "chatpin feature also add in
            // setting/chats ... user can see easy". The same page the Chats title menu and
            // Privacy › Messages open; this is a third door, not a second copy.
            // owner 2026-10-18: gone while the admin panel hides the Chat Key (MsgPolicy).
            if MsgPolicy.shared.chatKeyVisible {
            Section {
                NavigationLink { ChatPinPage() } label: {
                    HStack {
                        Text("Chat Key").newBadge("chats.chatKey")
                        Spacer()
                        // `_ = pinState.version` is the subscription; the value is read below.
                        let _ = pinState.version
                        Text(ChatPin.mine ?? (ChatPin.isSet ? "On" : "Off")).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("A private number you can share. Anyone who knows it can message and call you directly.")
            }
            }

            // Fariin Plus chat folders (owner 2026-11-19): only while Plus is visible to this account
            // and the feature is not "off". Without Plus the page shows the way to it.
            if folders.settingsShown {
                Section {
                    NavigationLink { ChatFoldersPage() } label: {
                        HStack(spacing: 6) {
                            Text("Chat Folders")
                            if !folders.featureOn { PlusLockedMark() }
                            Spacer()
                            if folders.featureOn && folders.folders.count > 1 {
                                Text("\(folders.folders.count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Sort your chats into folders and switch between them at the top of your chat list.")
                }
            }

            Section {
                // Audit 2026-09-24: the switch only wrote the flag. Photos access was asked for later,
                // from a background task in the middle of opening some chat, and if it was refused
                // the switch stayed ON while nothing was ever saved. It is asked here now, on the tap.
                Toggle("Save to Photos", badge: "chats.saveToPhotos", isOn: Binding(get: { saveToPhotos }, set: { on in
                    saveToPhotos = on
                    guard on else { return }
                    AutoSaveToPhotos.noteTurnedOn()   // audit L24: from now on, not the history
                    Task { @MainActor in
                        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                        guard status != .authorized, status != .limited else { return }
                        saveToPhotos = false
                        photosDenied = true
                    }
                })).tint(.green)
            } footer: {
                Text("Automatically save received photos and videos to your Photos library.")
            }

            Section {
                Toggle("Link Previews", badge: "chats.linkPreviews", isOn: $linkPreviews).tint(.green)
            } footer: {
                Text("Show a preview card for links you type or paste. Your phone contacts the site to build it, before the message is sent.")
            }

            // Multi-action swipe: only for the accounts in its gate for now (owner 2026-11-08).
            if MultiSwipe.allowed {
            Section {
                Toggle("Swipe Actions", isOn: $swipeActions).tint(.green)
                if swipeActions {
                    Picker("Slide Up For", selection: $swipeUp) {
                        ForEach(MultiSwipe.Choice.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Picker("Slide Down For", selection: $swipeDown) {
                        ForEach(MultiSwipe.Choice.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                }
            } footer: {
                Text(swipeActions
                     ? "Swipe a message left to reply. Keep holding and slide up or down for the actions above. Photos and videos save instead of copying, and Quote works in channels only."
                     : "Swipe a message left to reply, then slide up or down for more actions.")
            }
            }

            // ⛔ 2026-10-18, owner: a stranger's first message is a Message Request now, so "people
            // you've never replied to" had nothing left to catch. What skips Requests is your Chat
            // Key: someone who types it opens a chat straight away. THOSE chats are what this moves
            // (see UnknownChatArchiver.sweep).
            Section {
                Toggle("Automatically Archive", badge: "chats.autoArchive", isOn: $autoArchiveUnknown).tint(.green)
                    // From this moment on: chats already opened with the key stay where they are.
                    .onChange(of: autoArchiveUnknown) { _, on in
                        UserDefaults.standard.set(on ? Date().timeIntervalSince1970 * 1000 : 0,
                                                  forKey: UnknownChatArchiver.sinceKey)
                    }
            } header: {
                Text("New Chats from Your Chat Key")
            } footer: {
                Text("When someone uses your Chat Key to message you, the chat goes to Archived, muted.")
            }

            // Transfer Chats (device-storage plan phase 4). Chat Backup moved to its own row in
            // Settings (owner 2026-11-12).
            if ChatTransfer.enabled {
                Section {
                    NavigationLink { ChatTransferPage() } label: { Text("Transfer Chats") }
                } footer: {
                    Text("Move your chats to a new phone with a QR code.")
                }
            }

            Section {
                Button(role: .destructive) { confirmClear = true } label: {
                    HStack {
                        Text("Clear Chat History").newBadge("chats.clearHistory")
                        if clearing { Spacer(); ProgressView() }
                    }
                }
                .disabled(clearing || chatCount == 0)
            } footer: {
                // The only red row in Settings with nothing written under it. Every other one says
                // what it does before you touch it — Reset All Notifications, Turn Off Stories,
                // Delete Account — and this is the most destructive of the lot. Saying it only
                // inside the confirm means the first time you learn what the button does is after
                // you have already pressed it.
                Text("Deletes every message, photo, video and call in your chats from all your devices. Channels you follow and the Fariin chat are kept. It cannot be undone.")
            }
        }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
        // ALERT, NOT confirmationDialog, and this one matters more than most. On iOS 26 a
        // confirmationDialog attached to a plain view renders as an anchored popover and DROPS the
        // cancel button, because a popover expects to be dismissed by tapping outside. The owner
        // photographed exactly that on the official chat's Block sheet: a floating bubble with one
        // red button and no way out inside it.
        //
        // Here the one red button says "Delete Everything" and the copy says it cannot be undone. A
        // confirmation for the most destructive action in the app must not be the one that loses its
        // Cancel. The old comment argued for an action sheet on shape grounds, and the shape is fine
        // in principle — it is what BottomActionSheet exists for — but a system dialog that silently
        // drops Cancel is not the shape it claims to be.
        .alert("Clear Chat History?", isPresented: $confirmClear) {
            Button("Delete Everything", role: .destructive) { Task { await clearEverything() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to permanently delete all chat history, including messages, photos, videos, documents, voice messages, and call history, from all of your devices? This action cannot be undone.")
        }
        // Same shape as the app's other "access is off" alerts (microphone, location).
        .alert("Photos access is off", isPresented: $photosDenied) {
            Button("Open Settings") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Allow Photos access in Settings to save received photos and videos.") }
    }

    /// Clears every chat the way the per-chat Delete does — `clearedAt` on the conversation, which
    /// is written SERVER-side and so reaches every device you are signed in on, which is what the
    /// sheet promises. It clears YOUR copy: the other person keeps theirs, exactly like deleting
    /// one chat does. Nothing here can touch someone else's device.
    private func clearEverything() async {
        clearing = true
        // A channel I follow is skipped (2026-11-22, shared with Android): `deleteForMe` leaves a
        // followed channel, so Clear Chat History unfollowed every channel without saying so, while
        // the question only talks about messages. There is no per-follower clear mark to set instead.
        let ids = ConversationsRepository.shared.conversations.map(\.id)
            .filter { ChatService.followedChannelPosts($0) == nil && !OfficialChannel.isOfficial($0) }   // the Fariin chat is kept too
        await withTaskGroup(of: Void.self) { g in
            for id in ids { g.addTask { await ChatService.deleteForMe(id) } }
        }
        // The call history the alert names: every row on the Calls tab, hidden the way its own
        // Delete hides one, and the server's stamp so my other devices drop them too (K-51).
        let calls = Set(CallsRepository.shared.calls.map(\.id))
        if !calls.isEmpty { await CallsRepository.shared.delete(ids: calls) }
        await CallsCleared.clearEverywhere()
        clearing = false
    }
}
