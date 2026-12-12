import CryptoKit
import Foundation

/// An API refusal or transport failure. `code` is an open string (new server codes decode fine).
public struct ForvalteError: Error, Sendable, Equatable, CustomStringConvertible {
    public var status: Int
    public var code: String
    public var message: String
    public var requestId: String
    public var nextAction: String?

    public init(status: Int, code: String, message: String, requestId: String = "", nextAction: String? = nil) {
        self.status = status; self.code = code; self.message = message; self.requestId = requestId; self.nextAction = nextAction
    }
    /// A failure that never reached a verdict (status 0): always retryable.
    public static func transport(_ message: String) -> ForvalteError {
        ForvalteError(status: 0, code: "network_error", message: message, nextAction: "retry")
    }
    static func from(_ error: Error) -> ForvalteError { error as? ForvalteError ?? .transport(String(describing: error)) }

    /// Verified but permanently refused: the store transaction must be finished.
    public var shouldFinish: Bool { ["purchase_owned_by_another_customer", "purchase_unbound", "purchase_not_eligible"].contains(code) }
    /// An outage is never "inactive": never finish, retry later.
    public var isRetryable: Bool { status == 0 || status == 503 || ["provider_unavailable", "storage_unavailable"].contains(code) }
    public var description: String { "forvalte \(status) (\(code)): \(message)" }
}

public struct IdempotencyKey: Sendable, Hashable, CustomStringConvertible {
    public let value: String
    public init(_ value: String) { self.value = value }
    public static func random() -> IdempotencyKey { IdempotencyKey(UUID().uuidString.lowercased()) }
    public static func forAppleTransaction(_ jws: String) -> IdempotencyKey {
        IdempotencyKey("apple:" + SHA256.hash(data: Data(jws.utf8)).map { String(format: "%02x", $0) }.joined())
    }
    public var description: String { value }
}

/// What the server hands out before an Apple purchase (`provider: "apple"`).
public struct AppleContext: Codable, Sendable, Equatable {
    public var id: String, productId: String, appAccountToken: String
    public var capacity: Int?
}
public typealias PurchaseContext = AppleContext

public struct PurchaseContextRequest: Codable, Sendable {
    public var offeringId: String
    public var provider = "apple"
    public var quantity: Int?
    public init(offeringId: String, quantity: Int? = nil) { self.offeringId = offeringId; self.quantity = quantity }
}
public struct AppleEvidence: Codable, Sendable {
    public var provider = "apple"
    public var signedTransaction: String
    public init(signedTransaction: String) { self.signedTransaction = signedTransaction }
}
public struct PurchaseRequest: Codable, Sendable {
    public var purchaseContextId: String?
    public var evidence: AppleEvidence
}
public struct RestoreRequest: Codable, Sendable { public var evidence: AppleEvidence }
public struct PurchaseResult: Codable, Sendable { public var state: String, entitlement: Entitlement }

public struct EntitlementAccess: Codable, Sendable, Equatable {
    public var active: Bool, status: String
    public var planId: String?, accessUntil: String?
}
public struct Entitlement: Codable, Sendable, Equatable {
    public var plan: String, status: String
    public var grants: [String: Bool]?
    public var entitlements: [String: EntitlementAccess]?
    public var capacity: Int?
    public var accessUntil: String?, offeringId: String?, interval: String?, provider: String?, renewsAt: String?, manage: String?
    public var willRenew: Bool?, provisional: Bool?, trialEligible: Bool?
    public var nextActions: [String]?
    public var environment: String?
}

public struct CapacityRange: Codable, Sendable, Equatable { public var min: Int, max: Int? }
public struct Offering: Codable, Sendable, Equatable {
    public var id: String, plan: String, planId: String, interval: String
    public var active: Bool
    public var entitlements: [String]?
    public var trialDays: Int?, unitPrice: Int?
    public var currency: String?
    public var capacity: CapacityRange?
}
public struct OfferingsResponse: Codable, Sendable, Equatable { public var offerings: [Offering] }
public struct IdentifiedCustomer: Codable, Sendable, Equatable {
    public var id: String
    public init(id: String) { self.id = id }
}

public struct LicenseKeysResponse: Codable, Sendable, Equatable { public var keys: [PublicKeyEntry] }

/// Debug output never includes the license or its refresh key.
public struct IssuedLicense: Codable, Sendable, CustomDebugStringConvertible {
    public var license: String, licenseKey: String, keyId: String
    public var expiresAt: String?
    public var debugDescription: String { "IssuedLicense(keyId: \(keyId), license: [REDACTED], licenseKey: [REDACTED])" }
}
public struct RefreshedLicense: Codable, Sendable, CustomDebugStringConvertible {
    public var license: String, keyId: String
    public var expiresAt: String?
    public var debugDescription: String { "RefreshedLicense(keyId: \(keyId), license: [REDACTED])" }
}
