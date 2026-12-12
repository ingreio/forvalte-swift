import XCTest
@testable import Forvalte

final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var seen: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var req = request
        if req.httpBody == nil, let s = req.httpBodyStream { s.open(); var d = Data(); var b = [UInt8](repeating: 0, count: 4096); while s.hasBytesAvailable { let n = s.read(&b, maxLength: b.count); if n <= 0 { break }; d.append(b, count: n) }; req.httpBody = d }
        Self.seen.append(req)
        let (status, headers, body) = Self.handler!(req)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ClientTests: XCTestCase {
    var session: URLSession!
    override func setUp() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: cfg)
        StubProtocol.seen = []
        StubProtocol.handler = { _ in (200, [:], Data("{}".utf8)) }
    }
    func client(userToken: String? = nil) -> ForvalteClient { ForvalteClient(baseURL: "https://forvalte.test/", apiKey: "sk_secret", userToken: userToken, session: session) }
    func reply(_ json: String, status: Int = 200) { StubProtocol.handler = { _ in (status, [:], Data(json.utf8)) } }

    func testCustomerIdIsEscaped() async throws {
        reply(#"{"plan":"p","status":"active"}"#)
        _ = try await client().entitlement(customerId: "a/b ?c#é")
        XCTAssertEqual(StubProtocol.seen.last?.url?.absoluteString, "https://forvalte.test/v1/customers/a%2Fb%20%3Fc%23%C3%A9/entitlement")
        XCTAssertEqual(ForvalteClient.escape("Az09-._~"), "Az09-._~")
    }

    func testIdentifyRequestAndOptionalFields() async throws {
        reply(#"{"id":"a/b ?c#é"}"#)
        let id = try await client(userToken: "oidc.jwt").identify(customerId: "a/b ?c#é")
        XCTAssertEqual(id, IdentifiedCustomer(id: "a/b ?c#é"))
        var req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "PUT")
        XCTAssertEqual(req.url?.absoluteString, "https://forvalte.test/v1/customers/a%2Fb%20%3Fc%23%C3%A9")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk_secret")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Forvalte-User-Token"), "oidc.jwt")
        XCTAssertNil(req.value(forHTTPHeaderField: "Idempotency-Key"))
        var body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        XCTAssertTrue(body.isEmpty)

        reply(#"{"id":"c"}"#)
        _ = try await client().identify(customerId: "c", name: "Ada")
        req = StubProtocol.seen.last!
        body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        XCTAssertEqual(body["name"] as? String, "Ada")
        XCTAssertNil(body["email"])

        _ = try await client().identify(customerId: "c", name: "", email: "")
        body = try JSONSerialization.jsonObject(with: StubProtocol.seen.last!.httpBody!) as! [String: Any]
        XCTAssertEqual(body["name"] as? String, "")
        XCTAssertEqual(body["email"] as? String, "")
    }

    func testAuthHeaders() async throws {
        reply(#"{"plan":"p","status":"active"}"#)
        _ = try await client().entitlement(customerId: "c")
        XCTAssertEqual(StubProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"), "Bearer sk_secret")
        XCTAssertNil(StubProtocol.seen.last?.value(forHTTPHeaderField: "X-Forvalte-User-Token"))
        _ = try await client(userToken: "oidc.jwt.value").entitlement(customerId: "c")
        XCTAssertEqual(StubProtocol.seen.last?.value(forHTTPHeaderField: "X-Forvalte-User-Token"), "oidc.jwt.value")
        XCTAssertEqual(StubProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"), "Bearer sk_secret")
    }

    func testPurchaseContextRequest() async throws {
        reply(#"{"provider":"apple","id":"i","productId":"p","appAccountToken":"t","capacity":2}"#)
        let ctx = try await client().purchaseContext(customerId: "c", request: .init(offeringId: "hosted_monthly", quantity: 2), key: IdempotencyKey("k1"))
        XCTAssertEqual(ctx, PurchaseContext(id: "i", productId: "p", appAccountToken: "t", capacity: 2))
        let req = StubProtocol.seen.last!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Idempotency-Key"), "k1")
        let body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        XCTAssertEqual(body["provider"] as? String, "apple")
        XCTAssertEqual(body["offeringId"] as? String, "hosted_monthly")
        XCTAssertEqual(body["quantity"] as? Int, 2)
    }

    func testPublicEndpointsSendNoCredentialAndParseKeys() async throws {
        reply(#"{"keys":[{"keyId":"staging-1","publicKey":"A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg"}]}"#)
        let keys = try await client(userToken: "u").licenseKeys(app: "my app")
        XCTAssertEqual(keys.keys, [PublicKeyEntry(keyId: "staging-1", publicKey: "A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg")])
        XCTAssertEqual(StubProtocol.seen.last?.url?.path, "/v1/apps/my app/license-keys")
        XCTAssertEqual(StubProtocol.seen.last?.url?.absoluteString, "https://forvalte.test/v1/apps/my%20app/license-keys")
        XCTAssertNil(StubProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(StubProtocol.seen.last?.value(forHTTPHeaderField: "X-Forvalte-User-Token"))

        reply(#"{"license":"a.b.c","licenseKey":"lk_x","keyId":"staging-1"}"#)
        let issued = try await client().exchangeLicense(app: "app", signedTransaction: "jws", label: "me")
        XCTAssertEqual(issued.licenseKey, "lk_x")
        XCTAssertEqual(StubProtocol.seen.last?.url?.path, "/v1/apps/app/licenses/exchange")
        XCTAssertNil(StubProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"))
        let body = try JSONSerialization.jsonObject(with: StubProtocol.seen.last!.httpBody!) as! [String: Any]
        XCTAssertEqual((body["evidence"] as? [String: Any])?["provider"] as? String, "apple")
        XCTAssertEqual(body["label"] as? String, "me")

        reply(#"{"license":"a.b.c","keyId":"staging-1","expiresAt":"2027-01-01T00:00:00Z"}"#)
        let refreshed = try await client().refreshLicense(app: "app", licenseKey: "lk_x")
        XCTAssertEqual(refreshed.expiresAt, "2027-01-01T00:00:00Z")
        XCTAssertEqual(StubProtocol.seen.last?.url?.path, "/v1/apps/app/licenses/refresh")
    }

    func testErrorEnvelopeAndOutage() async {
        reply(#"{"error":{"code":"purchase_not_eligible","message":"no","requestId":"r1","nextAction":"finish"}}"#, status: 422)
        do { _ = try await client().entitlement(customerId: "c"); XCTFail() } catch let e as ForvalteError {
            XCTAssertEqual(e, ForvalteError(status: 422, code: "purchase_not_eligible", message: "no", requestId: "r1", nextAction: "finish"))
            XCTAssertTrue(e.shouldFinish); XCTAssertFalse(e.isRetryable)
        } catch { XCTFail("\(error)") }
        reply("<html>bad gateway</html>", status: 503)
        do { _ = try await client().entitlement(customerId: "c"); XCTFail() } catch let e as ForvalteError {
            XCTAssertEqual(e.code, "http_503"); XCTAssertEqual(e.nextAction, "retry"); XCTAssertTrue(e.isRetryable); XCTAssertFalse(e.shouldFinish)
        } catch { XCTFail("\(error)") }
    }

    func testTransportFailureIsStatusZeroRetryable() async {
        let cfg = URLSessionConfiguration.ephemeral   // no stub: unroutable host
        let dead = ForvalteClient(baseURL: "http://127.0.0.1:1", apiKey: "k", session: URLSession(configuration: cfg))
        do { _ = try await dead.offerings(); XCTFail() } catch let e as ForvalteError { XCTAssertEqual(e.status, 0); XCTAssertTrue(e.isRetryable) } catch { XCTFail("\(error)") }
    }

    func testDebugRedaction() {
        let c = client(userToken: "oidc.jwt.value")
        for text in [c.debugDescription, c.description, String(reflecting: c), "\(c)"] {
            XCTAssertFalse(text.contains("sk_secret"), text)
            XCTAssertFalse(text.contains("oidc.jwt.value"), text)
            XCTAssertTrue(text.contains("[REDACTED]"), text)
        }
        let issued = IssuedLicense(license: "a.b.c", licenseKey: "lk_secret", keyId: "k")
        XCTAssertFalse(String(reflecting: issued).contains("lk_secret"))
        XCTAssertFalse(String(reflecting: issued).contains("a.b.c"))
        let tx = StoreTransaction(finishToken: "12345", signedTransaction: "jws.secret.x")
        XCTAssertFalse(String(reflecting: tx).contains("jws.secret.x"))
        XCTAssertFalse(String(reflecting: tx).contains("12345"))
    }
}
