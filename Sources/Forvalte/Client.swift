import Foundation

/// Thin `URLSession` client. Server-relay: `apiKey` is the server credential. Client-direct:
/// `apiKey` is the app key and `userToken` the signed-in user's OIDC JWT (`X-Forvalte-User-Token`).
public struct ForvalteClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let baseURL: String
    private let apiKey: String
    private let userToken: String?
    private let session: URLSession

    public init(baseURL: String, apiKey: String, userToken: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.apiKey = apiKey; self.userToken = userToken; self.session = session
    }
    public var description: String { debugDescription }
    public var debugDescription: String { "ForvalteClient(baseURL: \(baseURL), apiKey: [REDACTED], userToken: \(userToken == nil ? "nil" : "[REDACTED]"))" }

    /// Escapes everything but RFC 3986 unreserved characters.
    static func escape(_ segment: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: unreserved) ?? segment
    }
    private func customer(_ id: String, _ suffix: String) -> String { "/v1/customers/\(Self.escape(id))\(suffix)" }
    private func app(_ id: String, _ suffix: String) -> String { "/v1/apps/\(Self.escape(id))\(suffix)" }

    private func send<R: Decodable>(_ method: String, _ path: String, auth: Bool = true, key: IdempotencyKey? = nil, body: (any Encodable)? = nil) async throws -> R {
        guard let url = URL(string: baseURL + path) else { throw ForvalteError(status: 0, code: "invalid_url", message: path) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if auth {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            if let userToken { req.setValue(userToken, forHTTPHeaderField: "X-Forvalte-User-Token") }
        }
        if let key { req.setValue(key.value, forHTTPHeaderField: "Idempotency-Key") }
        if let body {
            req.httpBody = try JSONEncoder().encode(AnyEncodable(body))
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req) } catch { throw ForvalteError.transport(error.localizedDescription) }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let requestId = http?.value(forHTTPHeaderField: "X-Request-Id") ?? ""
        if (200..<300).contains(status) {
            do { return try JSONDecoder().decode(R.self, from: data) }
            catch { throw ForvalteError(status: status, code: "decode_error", message: String(describing: error), requestId: requestId) }
        }
        if let e = try? JSONDecoder().decode(Envelope.self, from: data).error {
            throw ForvalteError(status: status, code: e.code, message: e.message, requestId: e.requestId ?? requestId, nextAction: e.nextAction)
        }
        throw ForvalteError(status: status, code: "http_\(status)", message: String(decoding: data, as: UTF8.self), requestId: requestId, nextAction: status == 503 ? "retry" : nil)
    }

    public func offerings() async throws -> OfferingsResponse { try await send("GET", "/v1/offerings") }
    /// Records or updates a customer's external ID and optional profile fields at signup, login, or backfill.
    /// Omitted (`nil`) fields preserve stored values; empty strings (`""`) clear them.
    public func identify(customerId: String, name: String? = nil, email: String? = nil) async throws -> IdentifiedCustomer {
        struct Body: Encodable { var name: String?, email: String? }
        return try await send("PUT", customer(customerId, ""), body: Body(name: name, email: email))
    }
    public func entitlement(customerId: String) async throws -> Entitlement { try await send("GET", customer(customerId, "/entitlement")) }
    public func purchaseContext(customerId: String, request: PurchaseContextRequest, key: IdempotencyKey = .random()) async throws -> PurchaseContext {
        try await send("POST", customer(customerId, "/purchase-contexts"), key: key, body: request)
    }
    public func submitPurchase(customerId: String, request: PurchaseRequest, key: IdempotencyKey) async throws -> PurchaseResult {
        try await send("POST", customer(customerId, "/purchases"), key: key, body: request)
    }
    public func submitRestore(customerId: String, request: RestoreRequest, key: IdempotencyKey) async throws -> PurchaseResult {
        try await send("POST", customer(customerId, "/restores"), key: key, body: request)
    }
    /// Public: the signed Apple one-time purchase is the proof; no credential is sent.
    public func exchangeLicense(app appId: String, signedTransaction: String, label: String? = nil) async throws -> IssuedLicense {
        struct Body: Encodable { var evidence: AppleEvidence, label: String? }
        return try await send("POST", app(appId, "/licenses/exchange"), auth: false, body: Body(evidence: .init(signedTransaction: signedTransaction), label: label))
    }
    public func refreshLicense(app appId: String, licenseKey: String) async throws -> RefreshedLicense {
        struct Body: Encodable { var licenseKey: String }
        return try await send("POST", app(appId, "/licenses/refresh"), auth: false, body: Body(licenseKey: licenseKey))
    }
    public func licenseKeys(app appId: String) async throws -> LicenseKeysResponse { try await send("GET", app(appId, "/license-keys"), auth: false) }

    /// A `ForvalteBackend` bound to one customer, for `PurchaseFlow`.
    public func backend(customerId: String) -> some ForvalteBackend { CustomerBackend(client: self, customerId: customerId) }
}

private struct Envelope: Decodable {
    struct Body: Decodable { var code: String, message: String, requestId: String?, nextAction: String? }
    var error: Body
}
private struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}

private struct CustomerBackend: ForvalteBackend {
    let client: ForvalteClient, customerId: String
    func purchaseContext(offeringId: String, quantity: Int?, key: IdempotencyKey) async throws -> PurchaseContext {
        try await client.purchaseContext(customerId: customerId, request: .init(offeringId: offeringId, quantity: quantity), key: key)
    }
    func submitPurchase(contextId: String, signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult {
        try await client.submitPurchase(customerId: customerId, request: .init(purchaseContextId: contextId, evidence: .init(signedTransaction: signedTransaction)), key: key)
    }
    func submitRestore(signedTransaction: String, key: IdempotencyKey) async throws -> PurchaseResult {
        try await client.submitRestore(customerId: customerId, request: .init(evidence: .init(signedTransaction: signedTransaction)), key: key)
    }
    func entitlement() async throws -> Entitlement { try await client.entitlement(customerId: customerId) }
}
