import XCTest
@testable import Forvalte

/// Scripted server answer from the vectors (`status` 0 = network error).
struct ServerSubmit {
    var status: Int, code: String?, nextAction: String?
    init(_ d: [String: Any]?) { status = d?["status"] as? Int ?? 200; code = d?["code"] as? String; nextAction = d?["nextAction"] as? String }
    func result() throws -> PurchaseResult {
        if status == 200 { return PurchaseResult(state: "verified", entitlement: try JSONDecoder().decode(Entitlement.self, from: Data(#"{"plan":"hosted","status":"active"}"#.utf8))) }
        if status == 0 { throw ForvalteError.transport("simulated network failure") }
        throw ForvalteError(status: status, code: code ?? "unknown", message: "simulated", requestId: "req", nextAction: nextAction)
    }
}

final class MockStore: AppleStore, @unchecked Sendable {
    var steps: [StorePurchase]
    var restoreTxs: [StoreTransaction]
    var purchaseCalls = 0
    var finished: [String] = []
    var seen: [(String, String)] = []
    init(steps: [StorePurchase] = [], restoreTxs: [StoreTransaction] = []) { self.steps = steps; self.restoreTxs = restoreTxs }
    func purchase(productId: String, appAccountToken: String) async throws -> StorePurchase { purchaseCalls += 1; seen.append((productId, appAccountToken)); return steps.removeFirst() }
    func restore() async throws -> [StoreTransaction] { restoreTxs }
    func currentEntitlements() async throws -> [StoreTransaction] { restoreTxs }
    func finish(transactionId: String) async throws { finished.append(transactionId) }
    func manageSubscriptions() async throws {}
}

final class MockBackend: ForvalteBackend, @unchecked Sendable {
    var context: PurchaseContext
    var submits: [String: ServerSubmit] = [:]   // by signed transaction
    var submitCalls = 0, entitlementCalls = 0
    var sentContextId: String?
    var keys: [IdempotencyKey] = []
    init(context: PurchaseContext) { self.context = context }
    func purchaseContext(offeringId: String, quantity: Int?, key: IdempotencyKey) async throws -> PurchaseContext { context }
    func submitPurchase(contextId: String, signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult {
        submitCalls += 1; sentContextId = contextId; keys.append(key)
        return try submits[signedTransaction]!.result()
    }
    func submitRestore(signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult {
        submitCalls += 1; keys.append(key)
        return try submits[signedTransaction]!.result()
    }
    func entitlement() async throws -> Entitlement { entitlementCalls += 1; return try ServerSubmit(nil).result().entitlement }
}

func kind(_ o: FlowOutcome) -> String {
    switch o {
    case .verified: "verified"
    case .cancelled: "cancelled"
    case .pending: "pending"
    case .refused: "refused"
    case .retryable: "retryable"
    case .storeError: "store_error"
    }
}
func code(_ o: FlowOutcome) -> String? {
    switch o { case .refused(let e, _), .retryable(let e): e.code; default: nil }
}

final class FlowVectorTests: XCTestCase {
    func testAppleBuyCases() async throws {
        let vectors = try loadVectors("flow-vectors.json")
        var ran = 0
        for c in vectors["buy_cases"] as! [[String: Any]] {
            let ctxJSON = c["context"] as! [String: Any]
            guard ctxJSON["provider"] as! String == "apple" else { continue }   // Google rows belong to the Android SDK
            ran += 1
            let name = c["name"] as! String, expect = c["expect"] as! [String: Any]
            let ctx = try JSONDecoder().decode(PurchaseContext.self, from: JSONSerialization.data(withJSONObject: ctxJSON))
            let steps = (c["storeSteps"] as! [[String: Any]]).map { s -> StorePurchase in
                switch s["result"] as! String {
                case "cancelled": return .cancelled
                case "pending": return .pending
                default: return .purchased(StoreTransaction(finishToken: s["finishToken"] as! String, signedTransaction: (s["evidence"] as! [String: Any])["signedTransaction"] as! String))
                }
            }
            let store = MockStore(steps: steps), backend = MockBackend(context: ctx)
            if case .purchased(let tx)? = steps.first { backend.submits[tx.signedTransaction] = ServerSubmit(c["serverSubmit"] as? [String: Any]) }

            let outcome = await PurchaseFlow(store: store, backend: backend).buy(offeringId: c["offeringId"] as! String, quantity: c["seats"] as? Int)

            XCTAssertEqual(kind(outcome), expect["outcome"] as? String, name)
            XCTAssertEqual(!store.finished.isEmpty, expect["finishCalled"] as? Bool, name)
            if let token = expect["finishedToken"] as? String { XCTAssertEqual(store.finished, [token], name) }
            XCTAssertEqual(store.purchaseCalls, expect["storePurchaseCalls"] as? Int, name)
            XCTAssertEqual(backend.submitCalls, expect["submitCalls"] as? Int, name)
            if let want = expect["code"] as? String { XCTAssertEqual(code(outcome), want, name) }
            if let sent = expect["purchaseContextIdSent"] as? Bool { XCTAssertEqual(backend.sentContextId == ctx.id, sent, name) }
            XCTAssertEqual(store.seen.first?.0, ctx.productId, name)
            XCTAssertEqual(store.seen.first?.1, ctx.appAccountToken, name)
            if case .purchased(let tx)? = steps.first { XCTAssertEqual(backend.keys.first, .forAppleTransaction(tx.signedTransaction), name) }
        }
        XCTAssertEqual(ran, 10)
    }

    func testRestoreDrain() async throws {
        let vectors = try loadVectors("flow-vectors.json")
        for c in vectors["restore_drain_cases"] as! [[String: Any]] {
            let name = c["name"] as! String, expect = c["expect"] as! [String: Any]
            let txJSON = c["transactions"] as! [[String: Any]]
            let txs = txJSON.map { StoreTransaction(finishToken: $0["finishToken"] as! String, signedTransaction: ($0["evidence"] as! [String: Any])["signedTransaction"] as! String) }
            let backend = MockBackend(context: .init(id: "i", productId: "p", appAccountToken: "t"))
            for (tx, j) in zip(txs, txJSON) { backend.submits[tx.signedTransaction] = ServerSubmit(j["serverSubmit"] as? [String: Any]) }
            let store = MockStore(restoreTxs: txs)
            let flow = PurchaseFlow(store: store, backend: backend)

            for run in [0, 1] {   // user-initiated restore, then launch-time drain: same decision table
                store.finished = []; backend.entitlementCalls = 0
                let outcomes: [FlowOutcome]
                if run == 0 { outcomes = try await flow.restore().get().results } else { outcomes = await flow.drain().results }
                XCTAssertEqual(outcomes.map(kind), expect["outcomes"] as? [String], name)
                XCTAssertEqual(store.finished, expect["finishedTokens"] as? [String], name)
                XCTAssertEqual(backend.entitlementCalls, expect["entitlementCalls"] as? Int, name)
            }
        }
    }

    func testUnknownThrownErrorIsRetryableAndNeverFinishes() async throws {
        struct Boom: Error {}
        final class Throwing: ForvalteBackend, @unchecked Sendable {
            func purchaseContext(offeringId: String, quantity: Int?, key: IdempotencyKey) async throws -> PurchaseContext { throw Boom() }
            func submitPurchase(contextId: String, signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult { throw Boom() }
            func submitRestore(signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult { throw Boom() }
            func entitlement() async throws -> Entitlement { throw Boom() }
        }
        let store = MockStore(restoreTxs: [StoreTransaction(finishToken: "t", signedTransaction: "j")])
        let flow = PurchaseFlow(store: store, backend: Throwing())
        guard case .retryable = await flow.buy(offeringId: "o") else { return XCTFail("buy must be retryable") }
        let drained = await flow.drain()
        XCTAssertEqual(drained.results.map(kind), ["retryable"])
        XCTAssertTrue(store.finished.isEmpty)
    }

    func testIdempotencyKeys() {
        XCTAssertEqual(IdempotencyKey.forAppleTransaction("abc").value, "apple:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertNotEqual(IdempotencyKey.random(), IdempotencyKey.random())
        XCTAssertEqual(IdempotencyKey.random().value.count, 36)
    }
}
