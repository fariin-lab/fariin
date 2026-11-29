import Foundation
import StoreKit
import FirebaseFunctions

/// FARIIN PLUS PAYMENTS ON iPHONE (owner 2026-11-19): App Store auto-renewable subscriptions with
/// StoreKit 2, checked on our server. iPhone pays only through the App Store; nothing else.
///
/// ⛔ HIDDEN. Version 1.0 went to App Review saying nothing is sold. Nothing in this file touches
/// StoreKit until PlusStore says Plus is visible to this account AND the server's purchases switch
/// is "on" (or an App Store subscription is already tied to this account). No product fetch, no
/// listener, no restore for anyone else: `activate()` is the only door, and only PlusStore opens it.
///
/// ⛔ THE PHONE NEVER UNLOCKS PLUS. After a purchase, a restore, or a renewal StoreKit reports, the
/// signed transaction (its JWS) goes to `plusAppStoreVerify`. The server checks Apple's signature,
/// that the purchase belongs to this account (`appAccountToken`, issued by `plusPurchaseToken`), and
/// writes the entitlement. PlusStore then reads it back like any other change.
@MainActor @Observable
final class PlusPurchases {
    static let shared = PlusPurchases()

    /// App Store Connect, subscription group "Fariin Plus". Must match functions-admin lib/appstore.js.
    static let monthlyID = "com.kulan.messenger.native.plus.monthly"
    static let yearlyID = "com.kulan.messenger.native.plus.yearly"
    static let productIDs = [monthlyID, yearlyID]

    /// The plans as the App Store sells them (names and local prices from StoreKit), monthly first.
    private(set) var products: [Product] = []
    /// The App Store answered (with plans or without).
    private(set) var loaded = false
    /// A purchase or a restore is running: the buttons wait.
    private(set) var busy = false
    /// Plain words for an alert after a purchase or restore.
    var notice: String?

    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var active = false
    /// Bumped on every stop, so a listener from an earlier account ends on its next turn.
    @ObservationIgnored private var generation = 0

    private init() {}

    enum Outcome {
        /// The server took it: the entitlement is written.
        case ok
        /// A firm no with words the person can act on (another account's subscription, a bad purchase).
        case refused(String)
        /// Payments are hidden for this account (switch off, not allowed): nothing to say.
        case hidden
        /// Offline or server trouble: kept for the next try.
        case failed
    }

    // MARK: - On and off (PlusStore only)

    /// Starts listening for transactions. Called by PlusStore when payments are open to this account.
    func activate() {
        guard !active else { return }
        active = true
        generation += 1
        let gen = generation
        listener = Task { [weak self] in
            // Anything bought or renewed while the app was closed and not yet confirmed, then
            // everything new while it runs (renewals, Ask to Buy approvals, refunds, other devices).
            for await result in Transaction.unfinished {
                guard let self, self.generation == gen else { return }
                if case .ok = await self.send(result) { PlusStore.shared.refresh() }
            }
            for await result in Transaction.updates {
                guard let self, self.generation == gen else { return }
                if case .ok = await self.send(result) { PlusStore.shared.refresh() }
            }
        }
    }

    /// Payments closed or another account: forget everything. Store notifications on the server keep
    /// a paid subscription up to date without the app.
    func deactivate() {
        generation += 1
        active = false
        listener?.cancel(); listener = nil
        if !products.isEmpty { products = [] }
        if loaded { loaded = false }
        if busy { busy = false }
        if notice != nil { notice = nil }
    }

    // MARK: - Plans

    func loadProducts() async {
        guard active else { return }
        let gen = generation
        var list: [Product] = []
        do {
            list = try await Product.products(for: Self.productIDs)
        } catch {
            list = []
        }
        guard gen == generation else { return }
        products = list
            .filter { $0.type == .autoRenewable }
            .sorted { Self.rank($0.id) < Self.rank($1.id) }
        loaded = true
    }

    private static func rank(_ id: String) -> Int {
        productIDs.firstIndex(of: id) ?? productIDs.count
    }

    // MARK: - Offers (owner 2026-11-29, fariin-plans/PLUS-OFFERS-1129.md)

    /// One offer on one plan, exactly as StoreKit sells it. Every price shown for an offer comes
    /// from here (the store's own displayPrice), never from our server, so the page cannot show a
    /// price the App Store will not charge.
    struct OfferTerms: Equatable {
        /// "intro" or "promo".
        let kind: String
        /// The App Store offer id (promo); nil for an introductory offer.
        let offerID: String?
        /// The store's price for one offer period, e.g. "$0.99".
        let price: String
        let mode: Product.SubscriptionOffer.PaymentMode
        /// One offer period (e.g. 1 month) and how many of them (payAsYouGo: 3 = three months).
        let unit: Product.SubscriptionPeriod.Unit
        let unitValue: Int
        let periodCount: Int
    }

    /// The terms StoreKit gives `product` for the server's `offer`, or nil when StoreKit does not
    /// back it: no such offer in App Store Connect, the person is not eligible, or it has ended.
    /// intro: Product.SubscriptionInfo.isEligibleForIntroOffer must say yes.
    /// promo: the offer must exist on the product, and this Apple Account must have had a Fariin
    /// Plus subscription before (the App Store's rule for promotional offers); the purchase then
    /// needs the server's signature (plusOfferSign).
    /// code: never a price in the app (the code is redeemed in the App Store's own sheet).
    func terms(for product: Product, offer: PlusStore.Offer) async -> OfferTerms? {
        guard active, offer.endsAt > Date(), offer.products.contains(product.id),
              let sub = product.subscription else { return nil }
        let picked: Product.SubscriptionOffer
        switch offer.kind {
        case "intro":
            guard let o = sub.introductoryOffer else { return nil }
            guard await sub.isEligibleForIntroOffer else { return nil }
            picked = o
        case "promo":
            guard let id = offer.storeOfferId,
                  let o = sub.promotionalOffers.first(where: { $0.id == id }) else { return nil }
            guard await hadPlusBefore() else { return nil }
            picked = o
        default:
            return nil
        }
        return OfferTerms(kind: offer.kind, offerID: picked.id, price: picked.displayPrice, mode: picked.paymentMode,
                          unit: picked.period.unit, unitValue: picked.period.value, periodCount: picked.periodCount)
    }

    /// This Apple Account has bought a Fariin Plus plan before (any transaction, ended or not).
    private func hadPlusBefore() async -> Bool {
        for await result in Transaction.all {
            if Self.productIDs.contains(result.unsafePayloadValue.productID) { return true }
        }
        return false
    }

    /// `plusOfferSign({productId, offerId})`: the server's signature for a promotional offer. nil
    /// when the server refuses (the offer ended, the key is not set up) or cannot be reached.
    private struct SignedOffer {
        let keyID: String
        let nonce: UUID
        let timestamp: Int
        let signature: Data
        let token: UUID
    }

    private func signOffer(productID: String, offerID: String) async -> SignedOffer? {
        do {
            let r = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusOfferSign").call(["productId": productID, "offerId": offerID])
            guard let d = r.data as? [String: Any],
                  let keyID = d["keyId"] as? String,
                  let nonce = (d["nonce"] as? String).flatMap(UUID.init(uuidString:)),
                  let ts = (d["timestamp"] as? NSNumber)?.intValue,
                  let sig = (d["signature"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let token = (d["appAccountToken"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return SignedOffer(keyID: keyID, nonce: nonce, timestamp: ts, signature: sig, token: token)
        } catch {
            return nil
        }
    }

    // MARK: - Buy and restore

    /// `terms`: the offer shown on the button, if any. An introductory offer needs nothing extra
    /// (the App Store applies it to an eligible person on its own); a promotional one is signed by
    /// the server first. The App Store's own sheet always shows the price it will charge.
    func purchase(_ product: Product, terms: OfferTerms? = nil) async {
        guard active, !busy else { return }
        busy = true
        defer { busy = false }
        guard let token = await accountToken() else {
            notice = "Could not start the purchase. Check your connection and try again."
            return
        }
        // One Apple Account pays for one Fariin account (bug hunt J-79): buying here would change
        // and bill the other account's plan, and this account would get nothing.
        for await result in Transaction.currentEntitlements {
            let t = result.unsafePayloadValue
            guard Self.productIDs.contains(t.productID), let owner = t.appAccountToken, owner != token else { continue }
            notice = "This Apple Account already has Fariin Plus on another Fariin account."
            return
        }
        var options: Set<Product.PurchaseOption> = [.appAccountToken(token)]
        if let terms, terms.kind == "promo", let offerID = terms.offerID {
            guard let signed = await signOffer(productID: product.id, offerID: offerID), signed.token == token else {
                notice = "This offer is not available right now."
                return
            }
            options.insert(.promotionalOffer(offerID: offerID, keyID: signed.keyID, nonce: signed.nonce,
                                             signature: signed.signature, timestamp: signed.timestamp))
        }
        do {
            let result = try await product.purchase(options: options)
            switch result {
            case .success(let verification):
                switch await send(verification) {
                case .ok:
                    PlusStore.shared.refresh()
                case .refused(let words):
                    notice = words
                case .hidden, .failed:
                    notice = "Your purchase went through, but Fariin could not confirm it yet. Fariin Plus turns on shortly. If it does not, tap Restore Purchases."
                }
            case .pending:
                notice = "Your purchase is waiting for approval. Fariin Plus turns on once it is approved."
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            notice = "The purchase did not go through. Try again."
        }
    }

    /// Restore Purchases: asks the App Store to sync (it may ask to sign in), then sends every
    /// current Fariin Plus subscription on this Apple Account to the server.
    func restore() async {
        guard active, !busy else { return }
        busy = true
        defer { busy = false }
        // A cancelled sign-in or no connection: still look at what the phone already has.
        try? await AppStore.sync()
        var found = false
        var confirmed = false
        var refusal: String?
        for await result in Transaction.currentEntitlements {
            guard Self.productIDs.contains(result.unsafePayloadValue.productID) else { continue }
            found = true
            switch await send(result) {
            case .ok: confirmed = true
            case .refused(let words): refusal = words
            case .hidden, .failed: break
            }
        }
        if confirmed {
            PlusStore.shared.refresh()
            notice = "Your Fariin Plus subscription is restored."
        } else if let refusal {
            notice = refusal
        } else if found {
            notice = "Fariin could not confirm your subscription right now. Try again in a moment."
        } else {
            notice = "No Fariin Plus subscription was found for this Apple Account."
        }
    }

    // MARK: - Server

    /// `plusPurchaseToken`: the UUID that ties a purchase to this Fariin account.
    private func accountToken() async -> UUID? {
        do {
            let r = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusPurchaseToken").call([String: Any]())
            guard let s = (r.data as? [String: Any])?["token"] as? String else { return nil }
            return UUID(uuidString: s)
        } catch {
            return nil
        }
    }

    /// `plusAppStoreVerify({jws})`. The transaction is finished once the server has answered for
    /// good (yes, or a firm no); otherwise StoreKit hands it over again on the next launch.
    @discardableResult
    private func send(_ result: VerificationResult<Transaction>) async -> Outcome {
        let transaction = result.unsafePayloadValue
        guard Self.productIDs.contains(transaction.productID) else { return .hidden }
        let outcome: Outcome
        do {
            _ = try await Functions.functions(region: "me-central1")
                .httpsCallable("plusAppStoreVerify").call(["jws": result.jwsRepresentation])
            outcome = .ok
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            let details = e.userInfo[FunctionsErrorDetailsKey] as? [String: Any]
            let firm = e.code == FunctionsErrorCode.invalidArgument.rawValue
                || e.code == FunctionsErrorCode.failedPrecondition.rawValue
            if e.code == FunctionsErrorCode.notFound.rawValue {
                outcome = .hidden
            } else if firm, details?["code"] is String, !e.localizedDescription.isEmpty {
                outcome = .refused(e.localizedDescription)
            } else {
                outcome = .failed
            }
        } catch {
            outcome = .failed
        }
        switch outcome {
        case .ok, .refused: await transaction.finish()
        case .hidden, .failed: break
        }
        return outcome
    }
}
