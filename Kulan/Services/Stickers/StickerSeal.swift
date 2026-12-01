import Foundation
import Sodium

// ⛔ ONE KEY PER STICKER, SEALED ONCE — video stickers, owner 2026-12-01 (vsticker SPEC D6, 2.3, R36).
//
// A sticker in my library is sealed ONCE with ONE random 32-byte secretbox key. The MP4 (or PNG), the
// poster, the thumb and the sealed meta each get their OWN random nonce under that key, and the
// ciphertext goes to our server once. A send uploads nothing: it wraps that one key for the chat
// (`encMeta`), exactly the way a photo's fresh file key is wrapped (1:1 `k`/`kn`, group `w`), and the
// message's `enc.n` is the poster's nonce, `stkVideoEnc.n` the MP4's. So `Crypto.decryptBytes` opens
// both with the message's `enc` (the MP4 through `StickerWire.videoMeta`), on old and new builds.
//
// The key never leaves the phone in the clear: Keychain item `stk.<sid>` (this device only), plus a
// copy sealed to my own identity keypair in `stickerLib/{sid}.wrappedKey` for a new phone.
// Never derived from the content (no cross-user dedup: two people's same clip are two keys).
enum StickerSeal {
    private static let sodium = Sodium()

    /// A fresh random sticker key.
    static func newKey() -> Bytes { sodium.secretBox.key() }

    /// `data` sealed under `key` with a fresh nonce. nil only if libsodium refuses.
    static func seal(_ data: Data, key: Bytes) -> (cipher: Data, nonce: String)? {
        guard key.count == 32,
              let sealed: (authenticatedCipherText: Bytes, nonce: SecretBox.Nonce) =
                sodium.secretBox.seal(message: Bytes(data), secretKey: key) else { return nil }
        return (Data(sealed.authenticatedCipherText), Data(sealed.nonce).base64EncodedString())
    }

    /// Reverse of `seal`. nil = wrong key, wrong nonce or damaged bytes.
    static func open(_ cipher: Data, key: Bytes, nonce: String) -> Data? {
        guard key.count == 32, let n = Data(base64Encoded: nonce), n.count == 24,
              let opened = sodium.secretBox.open(authenticatedCipherText: Bytes(cipher),
                                                 secretKey: key, nonce: Bytes(n)) else { return nil }
        return Data(opened)
    }

    // MARK: The private meta (R1: nothing that shows what a private sticker is leaves in plain text)

    struct Meta: Codable, Equatable {
        var mini: String?
        var keywords: [String]?
        var emojis: [String]?
    }

    /// `meta` sealed under the sticker key: (base64 ciphertext, nonce).
    static func sealMeta(_ meta: Meta, key: Bytes) -> (b64: String, nonce: String)? {
        guard let json = try? JSONEncoder().encode(meta), let s = seal(json, key: key) else { return nil }
        return (s.cipher.base64EncodedString(), s.nonce)
    }

    static func openMeta(_ b64: String, key: Bytes, nonce: String) -> Meta? {
        guard let c = Data(base64Encoded: b64), let json = open(c, key: key, nonce: nonce) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: json)
    }

    /// The message's `stkMetaEnc` (only the mini, sealed with its own nonce stored inside): base64 of
    /// nonce(24) + ciphertext, so the message needs no second field for it. <= 2000 chars.
    static func messageMeta(mini: String?, key: Bytes) -> String? {
        guard let mini, !mini.isEmpty,
              let json = try? JSONEncoder().encode(Meta(mini: mini)),
              let s = seal(json, key: key), let n = Data(base64Encoded: s.nonce) else { return nil }
        let out = (n + s.cipher).base64EncodedString()
        return out.count <= 2000 ? out : nil
    }

    /// Reverse of `messageMeta`, with the key opened from the message's `enc` (Crypto.openFileKey).
    static func openMessageMeta(_ b64: String, key: Bytes) -> String? {
        guard let raw = Data(base64Encoded: b64), raw.count > 24 else { return nil }
        let n = raw.prefix(24).base64EncodedString()
        guard let json = open(Data(raw.dropFirst(24)), key: key, nonce: n),
              let m = try? JSONDecoder().decode(Meta.self, from: json) else { return nil }
        return m.mini
    }

    // MARK: Keychain (this device only)

    private static func keychainName(_ sid: String) -> String { "stk.\(sid)" }

    @discardableResult
    static func storeKey(_ key: Bytes, sid: String) -> Bool {
        guard key.count == 32, !sid.isEmpty else { return false }
        return Keychain.set(keychainName(sid), Data(key).base64EncodedString())
    }

    static func key(sid: String) -> Bytes? {
        guard !sid.isEmpty, let b64 = Keychain.get(keychainName(sid)),
              let d = Data(base64Encoded: b64), d.count == 32 else { return nil }
        return Bytes(d)
    }

    static func deleteKey(sid: String) {
        guard !sid.isEmpty else { return }
        Keychain.delete(keychainName(sid))
    }

    /// The key for `sid`: the Keychain, else the copy sealed to my identity (a new phone), which is
    /// then kept in the Keychain. nil = this phone cannot open the sticker.
    static func key(sid: String, wrapped: String?) async -> Bytes? {
        if let k = key(sid: sid) { return k }
        guard let wrapped, let k = await Crypto.shared.openKeyFromSelf(wrapped) else { return nil }
        storeKey(k, sid: sid)
        return k
    }

    // MARK: A send

    /// The message's `enc` for sending library sticker `sid` into `cid`: the one key wrapped for the
    /// chat, with the poster's nonce. nil = this phone has no key for it, or the chat is a group that
    /// keeps its files in the clear (a key wrapped for today's members would lock out guests and later
    /// members): the caller then sends the old per-message way.
    static func encMeta(sid: String, posterNonce: String, cid: String, members: [String]?) async throws -> EncMeta? {
        guard let key = key(sid: sid) else { return nil }
        if Crypto.isGroupCid(cid), !GroupCrypto.sealNewMessages, await ChatService.groupIsPlain(cid) { return nil }
        return try await Crypto.shared.wrapStickerKey(key, nonce: posterNonce, toCid: cid, members: members)
    }
}
