import Foundation
#if canImport(StoreKit)
import StoreKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
#endif

/// A verified store transaction. `finishToken` is the StoreKit transaction id; it is the only thing `finish` needs.
public struct StoreTransaction: Sendable, Equatable, CustomDebugStringConvertible {
    public var finishToken: String
    public var signedTransaction: String
    public init(finishToken: String, signedTransaction: String) { self.finishToken = finishToken; self.signedTransaction = signedTransaction }
    public var debugDescription: String { "StoreTransaction(finishToken: [REDACTED], signedTransaction: [REDACTED])" }
}
public enum StorePurchase: Sendable, Equatable { case purchased(StoreTransaction), cancelled, pending }

public protocol AppleStore: Sendable {
    func purchase(productId: String, appAccountToken: String) async throws -> StorePurchase
    /// Syncs with the App Store (user-initiated), then returns what the user owns.
    func restore() async throws -> [StoreTransaction]
    func currentEntitlements() async throws -> [StoreTransaction]
    func finish(transactionId: String) async throws
    func manageSubscriptions() async throws
}

public protocol ForvalteBackend: Sendable {
    func purchaseContext(offeringId: String, quantity: Int?, key: IdempotencyKey) async throws -> PurchaseContext
    func submitPurchase(contextId: String, signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult
    func submitRestore(signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult
    func entitlement() async throws -> Entitlement
}

public enum FlowOutcome: Sendable {
    case verified(Entitlement), cancelled, pending
    /// The server refused. `finished`: the transaction was finished (permanent refusal only).
    case refused(ForvalteError, finished: Bool)
    /// Outage or network error: the transaction stays unfinished; retry via `drain()`.
    case retryable(ForvalteError)
    case storeError(String)
}
public struct DrainOutcome: Sendable { public var results: [FlowOutcome]; public var entitlement: Result<Entitlement, ForvalteError> }

/// Finish a transaction only once the server verified it or permanently refused it, never on an outage.
public struct PurchaseFlow<S: AppleStore, B: ForvalteBackend>: Sendable {
    let store: S, backend: B
    public init(store: S, backend: B) { self.store = store; self.backend = backend }

    public func buy(offeringId: String, quantity: Int? = nil) async -> FlowOutcome {
        let ctx: PurchaseContext
        do { ctx = try await backend.purchaseContext(offeringId: offeringId, quantity: quantity, key: .random()) }
        catch { let e = ForvalteError.from(error); return e.isRetryable ? .retryable(e) : .refused(e, finished: false) }
        let result: StorePurchase
        do { result = try await store.purchase(productId: ctx.productId, appAccountToken: ctx.appAccountToken) }
        catch { return .storeError(String(describing: error)) }
        switch result {
        case .cancelled: return .cancelled
        case .pending: return .pending
        case .purchased(let tx):
            return await settle(tx) { try await backend.submitPurchase(contextId: ctx.id, signedTransaction: tx.signedTransaction, key: .forAppleTransaction(tx.signedTransaction)) }
        }
    }

    /// User-initiated restore: sync with the App Store, then submit everything it returns.
    public func restore() async -> Result<DrainOutcome, Error> {
        do { return .success(await drain(try await store.restore())) } catch { return .failure(error) }
    }

    /// Submits `transactions` (default: current entitlements, e.g. at launch or from `StoreKit2Store.updates()`).
    public func drain(_ transactions: [StoreTransaction]? = nil) async -> DrainOutcome {
        var txs = transactions ?? []
        if transactions == nil { txs = (try? await store.currentEntitlements()) ?? [] }
        var results: [FlowOutcome] = []
        for tx in txs {
            results.append(await settle(tx) { try await backend.submitRestore(signedTransaction: tx.signedTransaction, key: .forAppleTransaction(tx.signedTransaction)) })
        }
        let entitlement: Result<Entitlement, ForvalteError>
        do { entitlement = .success(try await backend.entitlement()) } catch { entitlement = .failure(.from(error)) }
        return DrainOutcome(results: results, entitlement: entitlement)
    }

    private func settle(_ tx: StoreTransaction, _ submit: () async throws -> PurchaseResult) async -> FlowOutcome {
        do {
            let result = try await submit()
            try? await store.finish(transactionId: tx.finishToken)
            return .verified(result.entitlement)
        } catch {
            let e = ForvalteError.from(error)
            if e.shouldFinish { try? await store.finish(transactionId: tx.finishToken); return .refused(e, finished: true) }
            return e.isRetryable ? .retryable(e) : .refused(e, finished: false)
        }
    }
}

#if canImport(StoreKit)
public enum StoreKit2Error: Error { case productNotFound(String), invalidAppAccountToken, unverified }

/// Live StoreKit 2 implementation. Hold one instance for the app's lifetime.
public actor StoreKit2Store: AppleStore {
    private var unfinished: [UInt64: Transaction] = [:]
    public init() {}

    private func record(_ result: VerificationResult<Transaction>) throws -> StoreTransaction {
        guard case .verified(let t) = result else { throw StoreKit2Error.unverified }
        unfinished[t.id] = t
        return StoreTransaction(finishToken: String(t.id), signedTransaction: result.jwsRepresentation)
    }

    public func purchase(productId: String, appAccountToken: String) async throws -> StorePurchase {
        guard let token = UUID(uuidString: appAccountToken) else { throw StoreKit2Error.invalidAppAccountToken }
        guard let product = try await Product.products(for: [productId]).first else { throw StoreKit2Error.productNotFound(productId) }
        switch try await product.purchase(options: [.appAccountToken(token)]) {
        case .success(let result): return .purchased(try record(result))
        case .userCancelled: return .cancelled
        case .pending: return .pending
        @unknown default: return .pending
        }
    }
    public func restore() async throws -> [StoreTransaction] { try await AppStore.sync(); return try await currentEntitlements() }
    public func currentEntitlements() async throws -> [StoreTransaction] {
        var out: [StoreTransaction] = []
        for await result in Transaction.currentEntitlements { if let tx = try? record(result) { out.append(tx) } }
        return out
    }
    public func finish(transactionId: String) async throws {
        if let id = UInt64(transactionId), let t = unfinished.removeValue(forKey: id) { await t.finish() }
    }
    public func manageSubscriptions() async throws { try await Self.showManage() }

    /// Transactions that arrive outside `buy` (renewals, Ask to Buy approvals): feed each to `PurchaseFlow.drain([tx])`.
    public nonisolated func updates() -> AsyncStream<StoreTransaction> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates { if let tx = try? await self.record(result) { continuation.yield(tx) } }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @MainActor private static func showManage() async throws {
        #if os(iOS)
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { try await AppStore.showManageSubscriptions(in: scene) }
        #elseif os(macOS)
        NSWorkspace.shared.open(URL(string: "https://apps.apple.com/account/subscriptions")!)
        #endif
    }
}
#endif
