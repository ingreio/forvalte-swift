import CryptoKit
import XCTest
@testable import Forvalte

final class LicenseTests: XCTestCase {
    var vectors: [String: Any]!
    var keys: [PublicKeyEntry]!
    var now: Int64!

    override func setUpWithError() throws {
        vectors = try loadVectors("license-vectors.json")
        keys = [PublicKeyEntry(keyId: vectors["keyId"] as! String, publicKey: vectors["publicKey"] as! String)]
        now = (vectors["verificationTime"] as! NSNumber).int64Value
    }

    func testVectors() throws {
        for c in vectors["cases"] as! [[String: Any]] {
            let name = c["name"] as! String, token = c["license"] as! String
            let result = Result { try verifyLicense(token, expectedApp: "vector-app", keys: keys, nowUnix: now) }
            if c["valid"] as! Bool {
                let claims = try result.get()
                XCTAssertEqual(claims.iss, "forvalte", name)
                if name == "subscription" { XCTAssertEqual(claims.capacity, 4); XCTAssertEqual(claims.entitlements, ["export", "sync"]) }
                if name == "one_time" { XCTAssertEqual(claims.label, "Example buyer"); XCTAssertNil(claims.exp) }
            } else {
                switch (name, result) {
                case ("tampered", .failure(let e)): XCTAssertEqual(e as? LicenseError, .invalidSignature)
                case ("expired", .failure(let e)): XCTAssertEqual(e as? LicenseError, .expired(exp: 1796490000))
                default: XCTFail("\(name) must fail, got \(result)")
                }
            }
        }
    }

    func testExpiryBoundaryIsExclusive() throws {
        let sub = (vectors["cases"] as! [[String: Any]])[1]["license"] as! String
        XCTAssertThrowsError(try verifyLicense(sub, expectedApp: "vector-app", keys: keys, nowUnix: 1799082000)) // exp == now
        XCTAssertNoThrow(try verifyLicense(sub, expectedApp: "vector-app", keys: keys, nowUnix: 1799081999))
    }

    func testWrongAppIsRejected() throws {
        let token = (vectors["cases"] as! [[String: Any]])[0]["license"] as! String
        XCTAssertThrowsError(try verifyLicense(token, expectedApp: "other-app", keys: keys, nowUnix: now)) {
            XCTAssertEqual($0 as? LicenseError, .appMismatch(expected: "other-app", actual: "vector-app"))
        }
    }

    func testUnknownKidIsRejected() throws {
        let token = (vectors["cases"] as! [[String: Any]])[0]["license"] as! String
        let other = [PublicKeyEntry(keyId: "someone-else", publicKey: keys[0].publicKey)]
        XCTAssertThrowsError(try verifyLicense(token, expectedApp: "vector-app", keys: other, nowUnix: now)) {
            XCTAssertEqual($0 as? LicenseError, .unknownKey("test-ed25519-1"))
        }
    }

    func testWrongKeyFailsSignature() throws {
        let token = (vectors["cases"] as! [[String: Any]])[0]["license"] as! String
        let wrong = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let k = [PublicKeyEntry(keyId: keys[0].keyId, publicKey: wrong)]
        XCTAssertThrowsError(try verifyLicense(token, expectedApp: "vector-app", keys: k, nowUnix: now)) { XCTAssertEqual($0 as? LicenseError, .invalidSignature) }
    }

    // MARK: locally signed tokens (the vectors' seed) for header/claim variations

    func b64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }

    func sign(header: [String: Any], claims: [String: Any]) throws -> String {
        let seed = base64url(vectors["seed"] as! String)!
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let h = b64(try JSONSerialization.data(withJSONObject: header)), p = b64(try JSONSerialization.data(withJSONObject: claims))
        return "\(h).\(p).\(b64(try key.signature(for: Data("\(h).\(p)".utf8))))"
    }

    let goodHeader: [String: Any] = ["alg": "EdDSA", "typ": "forvalte-license+jwt", "kid": "test-ed25519-1"]
    let goodClaims: [String: Any] = ["iss": "forvalte", "app": "vector-app", "jti": "j", "plan": "p", "entitlements": ["x"], "iat": 1]

    func testLocallySignedTokenVerifies() throws {
        XCTAssertEqual(try verifyLicense(sign(header: goodHeader, claims: goodClaims), expectedApp: "vector-app", keys: keys, nowUnix: now).plan, "p")
    }

    func testWrongAlgTypIssuer() throws {
        func fail(_ header: [String: Any], _ claims: [String: Any], _ expected: LicenseError) throws {
            XCTAssertThrowsError(try verifyLicense(sign(header: header, claims: claims), expectedApp: "vector-app", keys: keys, nowUnix: now)) { XCTAssertEqual($0 as? LicenseError, expected) }
        }
        try fail(goodHeader.merging(["alg": "none"]) { $1 }, goodClaims, .unsupportedAlgorithm("none"))
        try fail(goodHeader.merging(["alg": "HS256"]) { $1 }, goodClaims, .unsupportedAlgorithm("HS256"))
        try fail(goodHeader.merging(["typ": "JWT"]) { $1 }, goodClaims, .invalidType("JWT"))
        try fail(goodHeader, goodClaims.merging(["iss": "evil"]) { $1 }, .invalidIssuer("evil"))
        try fail(goodHeader, goodClaims.merging(["app": "x"]) { $1 }, .appMismatch(expected: "vector-app", actual: "x"))
    }

    func testMalformedTokens() {
        for t in ["", "a.b", "a.b.c.d", "..", "a.b.", "!!.@@.##"] {
            XCTAssertThrowsError(try verifyLicense(t, expectedApp: "vector-app", keys: keys, nowUnix: now), t) { XCTAssertEqual($0 as? LicenseError, .malformedToken) }
        }
    }
}
