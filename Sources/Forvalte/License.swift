import CryptoKit
import Foundation

/// A verification key as served by `GET /v1/apps/{app}/license-keys`.
public struct PublicKeyEntry: Codable, Sendable, Equatable {
    public var keyId: String
    /// Unpadded base64url of the raw 32-byte Ed25519 public key.
    public var publicKey: String
    public init(keyId: String, publicKey: String) { self.keyId = keyId; self.publicKey = publicKey }
}

public struct LicenseClaims: Codable, Sendable, Equatable {
    public var iss: String, app: String, jti: String, plan: String
    public var entitlements: [String]
    public var capacity: Int?
    public var label: String?
    public var iat: Int64
    public var exp: Int64?
}

public enum LicenseError: Error, Equatable, Sendable {
    case malformedToken, unsupportedAlgorithm(String), invalidType(String), unknownKey(String)
    case invalidPublicKey, invalidSignature, invalidIssuer(String)
    case appMismatch(expected: String, actual: String), expired(exp: Int64)
}

/// Unpadded base64url only; `+`, `/` and `=` are rejected.
func base64url(_ s: String) -> Data? {
    guard !s.isEmpty, !s.contains(where: { "+/=".contains($0) }) else { return nil }
    let b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: b64 + String(repeating: "=", count: (4 - b64.count % 4) % 4))
}

/// Verifies an Ed25519 JWS license offline: signature, `iss`, `app`, then `exp`.
public func verifyLicense(_ token: String, expectedApp: String, keys: [PublicKeyEntry], nowUnix: Int64) throws -> LicenseClaims {
    struct Header: Decodable { var alg: String, typ: String, kid: String }
    let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3, let headerData = base64url(parts[0]), let payload = base64url(parts[1]),
          let header = try? JSONDecoder().decode(Header.self, from: headerData) else { throw LicenseError.malformedToken }
    guard header.alg == "EdDSA" else { throw LicenseError.unsupportedAlgorithm(header.alg) }
    guard header.typ == "forvalte-license+jwt" else { throw LicenseError.invalidType(header.typ) }
    guard let entry = keys.first(where: { $0.keyId == header.kid }) else { throw LicenseError.unknownKey(header.kid) }
    guard let raw = base64url(entry.publicKey), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { throw LicenseError.invalidPublicKey }
    guard let sig = base64url(parts[2]), key.isValidSignature(sig, for: Data("\(parts[0]).\(parts[1])".utf8)) else { throw LicenseError.invalidSignature }
    guard let claims = try? JSONDecoder().decode(LicenseClaims.self, from: payload) else { throw LicenseError.malformedToken }
    guard claims.iss == "forvalte" else { throw LicenseError.invalidIssuer(claims.iss) }
    guard claims.app == expectedApp else { throw LicenseError.appMismatch(expected: expectedApp, actual: claims.app) }
    if let exp = claims.exp, nowUnix >= exp { throw LicenseError.expired(exp: exp) }
    return claims
}
