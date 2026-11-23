import Foundation
import UIKit
import Intents
import FirebaseAuth

/// "Hey Siri, call Eric on Fariin" (owner 2026-11-12).
///
/// Fariin has no phone numbers, so Siri cannot find people in Contacts. It learns them the system
/// way instead: every call this phone makes is DONATED as an INStartCallIntent naming the person
/// (their uid as the handle), and Siri then offers those names. A spoken name Siri has never seen
/// is matched here against this account's 1:1 chats (`StartCallIntentHandler`). Calls from the
/// Phone app's Recents list arrive the same way.
enum SiriCalls {
    /// The activity types iOS hands the app for a call (Siri, Recents, CarPlay).
    static let activityTypes = [
        NSStringFromClass(INStartCallIntent.self),
        "INStartAudioCallIntent",
        "INStartVideoCallIntent",
    ]

    /// ⛔ APP LOCK HOLDS A CALL TOO (bug hunt J-41): a Siri or Recents call rang from the owner's
    /// account with no Face ID. RootView sets this whenever its lock goes up or down and when the
    /// app comes to the front; a call asked for meanwhile waits and starts after the unlock.
    /// Starts as the switch, so a cold launch is locked before RootView has drawn.
    @MainActor static var appLocked = UserDefaults.standard.bool(forKey: "appLockEnabled") {
        didSet {
            // Bug hunt K-29: an open story holds still behind the lock, with its own pause reason,
            // so a cancelled Face ID cannot play it on or send "seen" for stories nobody saw.
            if oldValue != appLocked {
                NotificationCenter.default.post(name: .init(appLocked ? "pauseStory" : "resumeStory"), object: "appLock")
            }
            guard !appLocked, let held = heldCall else { return }
            heldCall = nil
            guard Date().timeIntervalSince(held.at) < 60 else { return }   // a stale ask is dropped
            CallService.shared.startCall(to: held.uid, name: held.name, video: held.video)
        }
    }
    @MainActor private static var heldCall: (uid: String, name: String, video: Bool, at: Date)?

    static func person(uid: String, name: String) -> INPerson {
        let comps = PersonNameComponentsFormatter().personNameComponents(from: name) ?? PersonNameComponents()
        return INPerson(personHandle: INPersonHandle(value: uid, type: .unknown),
                        nameComponents: comps, displayName: name, image: nil,
                        contactIdentifier: nil, customIdentifier: uid)
    }

    /// After a call starts: Siri learns that this name is a Fariin call.
    static func donate(uid: String, name: String, video: Bool) {
        guard !uid.isEmpty, !name.isEmpty else { return }
        let intent = INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil,
                                       audioRoute: .unknown, destinationType: .normal,
                                       contacts: [person(uid: uid, name: name)],
                                       callCapability: video ? .videoCall : .audioCall)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.donate(completion: nil)
        // No permission popup from the app (owner 2026-11-12: other apps never ask). Siri asks by
        // itself the first time someone uses it with Fariin.
    }

    /// 1:1 chats whose person's name matches what was said, best match first.
    @MainActor static func matches(_ spoken: String) -> [INPerson] {
        guard let me = Auth.auth().currentUser?.uid else { return [] }
        let said = fold(spoken)
        guard !said.isEmpty else { return [] }
        var exact: [INPerson] = [], partial: [INPerson] = []
        // Never a message request (bug hunt J-42): a stranger with a friend's name must not get the call.
        for c in ConversationsRepository.shared.conversations
        where !c.isGroup && !c.isChannel && MessageRequests.stance(c, myUid: me) != .incoming {
            let uid = c.otherUid(me)
            guard !uid.isEmpty else { continue }
            let name = c.name(for: me)
            let n = fold(name)
            if n == said {
                exact.append(person(uid: uid, name: name))
            } else if n.hasPrefix(said + " ") || n.split(separator: " ").contains(Substring(said)) {
                partial.append(person(uid: uid, name: name))
            }
        }
        return exact.isEmpty ? partial : exact
    }

    /// One of my 1:1 chats' people. Before the chat list has loaded (a cold launch from Recents), a
    /// string shaped like an account id (letters and digits, 20 or more) is let through as before.
    @MainActor private static func isKnownUid(_ uid: String) -> Bool {
        guard !uid.isEmpty, let me = Auth.auth().currentUser?.uid else { return false }
        let convs = ConversationsRepository.shared.conversations
        if convs.isEmpty {
            return (20...128).contains(uid.count) && uid.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        return convs.contains { !$0.isGroup && !$0.isChannel && $0.otherUid(me) == uid }
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Siri (or Recents) handed the app a call: start it. Returns whether it was one.
    @MainActor @discardableResult
    static func handle(_ activity: NSUserActivity) -> Bool {
        guard let intent = activity.interaction?.intent else { return false }
        let contact: INPerson?
        var video = false
        if let i = intent as? INStartCallIntent {
            contact = i.contacts?.first
            video = i.callCapability == .videoCall
        } else if let i = intent as? INStartVideoCallIntent {
            contact = i.contacts?.first
            video = true
        } else if let i = intent as? INStartAudioCallIntent {
            contact = i.contacts?.first
        } else {
            return false
        }
        guard let contact else { return false }
        var uid = contact.customIdentifier ?? contact.personHandle?.value ?? ""
        var name = contact.displayName
        // ⛔ ONLY A KNOWN UID IS DIALED (bug hunt H-118): a call back from the Phone app's Recents
        // carries the CallKit handle, which is the person's NAME. Dialed as an account id it said
        // "This account no longer exists", and a "/" in it crashed. Anything that is not one of my
        // 1:1 chats' people is looked up by name instead.
        if !isKnownUid(uid) {
            let handle = contact.personHandle?.value ?? ""
            // Only when exactly one chat has that name (bug hunt J-42): two people called "Ahmed"
            // must not mean the one who wrote last gets the call.
            let byName = matches(name), byHandle = matches(handle)
            let found = byName.count == 1 ? byName.first
                : (byName.isEmpty && byHandle.count == 1 ? byHandle.first : nil)
            uid = found?.customIdentifier ?? ""
            name = found?.displayName ?? name
        }
        guard !uid.isEmpty else { return false }
        let lockOn = UserDefaults.standard.bool(forKey: "appLockEnabled")
        if lockOn && (appLocked || UIApplication.shared.applicationState != .active) {
            heldCall = (uid, name, video, Date())
            return true
        }
        CallService.shared.startCall(to: uid, name: name, video: video)
        return true
    }
}

/// Siri's side of "call Eric on Fariin", answered inside the app (no Intents extension): finds the
/// person among this account's chats, then hands the call to the app.
final class StartCallIntentHandler: NSObject, INStartCallIntentHandling {
    func resolveContacts(for intent: INStartCallIntent,
                         with completion: @escaping ([INStartCallContactResolutionResult]) -> Void) {
        guard let people = intent.contacts, !people.isEmpty else {
            completion([.needsValue()])
            return
        }
        Task { @MainActor in
            let results: [INStartCallContactResolutionResult] = people.map { p in
                if let id = p.customIdentifier, !id.isEmpty { return .success(with: p) }
                let found = SiriCalls.matches(p.displayName)
                switch found.count {
                case 0: return .unsupported()
                case 1: return .success(with: found[0])
                default: return .disambiguation(with: Array(found.prefix(5)))
                }
            }
            completion(results)
        }
    }

    func resolveCallCapability(for intent: INStartCallIntent,
                               with completion: @escaping (INStartCallCallCapabilityResolutionResult) -> Void) {
        completion(.success(with: intent.callCapability == .videoCall ? .videoCall : .audioCall))
    }

    func handle(intent: INStartCallIntent, completion: @escaping (INStartCallIntentResponse) -> Void) {
        let activity = NSUserActivity(activityType: NSStringFromClass(INStartCallIntent.self))
        completion(INStartCallIntentResponse(code: .continueInApp, userActivity: activity))
    }
}
