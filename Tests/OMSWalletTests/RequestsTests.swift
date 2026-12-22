import Foundation
import CryptoKit
import Testing
@testable import OMSWallet

@Test func TestKeccak256() async throws {
    let input = "challenge123456"
    let expected = "0x752c0acc530a06ddbccae9295f7fd287037f7e2c19272c7506adce3175075fdd"

    let result = "0x" + ByteUtils.bytesToHex(data: Keccak256.keccak256Bytes(Array(input.utf8)))

    #expect(result == expected)
}

@Test func TestEmailAuthChallenge() async throws {
    let challenge = "challenge"
    let code = "123456"
    let expected = "2oXiHHjzvN3XzdxGxWTK_c9hZf7pom0OovssPvI7q3M"

    let answer = RequestUtils.hashEmailAuthAnswer(
        challenge: challenge,
        code: code
    )

    #expect(answer == expected)
}

@Test func TestOidcIdTokenPayloadHelpersMatchParityVector() throws {
    // Literal vector: header {"alg":"none","typ":"JWT"}, payload {"aud":"demo-web-client-id",
    // "email":"user@example.com","exp":1910000100,"iss":"https://accounts.google.com",
    // "sub":"google-sub-123"}. The handle is base64url(SHA-256(token)), computed outside the SDK.
    let idToken = "eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0"
        + ".eyJhdWQiOiJkZW1vLXdlYi1jbGllbnQtaWQiLCJlbWFpbCI6InVzZXJAZXhhbXBsZS5jb20iLCJleHAiOjE5MTAw"
        + "MDAxMDAsImlzcyI6Imh0dHBzOi8vYWNjb3VudHMuZ29vZ2xlLmNvbSIsInN1YiI6Imdvb2dsZS1zdWItMTIzIn0"
        + ".test-signature"

    #expect(try OidcIdToken.expiresAtEpochSeconds(idToken) == 1_910_000_100)
    #expect(OidcIdToken.handleHash(idToken) == "eFZOodqrVYyRrQXoMyRVFyFSAj4PsRNgR8ktA8AaeUI")
}

@Test(arguments: [
    (#"{"sub":"oidc-sub-123"}"#, "OIDC ID token is missing an exp claim."),
    (#"{"exp":1e100}"#, "OIDC ID token exp claim is invalid."),
])
func TestOidcIdTokenRequiresValidExpirationClaim(
    payloadJSON: String,
    expectedMessage: String
) throws {
    let payload = try #require(
        try JSONSerialization.jsonObject(with: Data(payloadJSON.utf8)) as? [String: Any]
    )
    let idToken = try fakeOidcIdToken(payload: payload)

    let error = #expect(throws: OMSWalletError.self) { try OidcIdToken.expiresAtEpochSeconds(idToken) }

    #expect(error?.code == .validationError)
    #expect(error?.localizedDescription == expectedMessage)
}

@Test func TestP256DerSignatureConvertsToRaw() throws {
    let expectedRawSignature = Array(repeating: UInt8(0), count: 31)
        + [UInt8(0x80)]
        + Array(repeating: UInt8(0), count: 31)
        + [UInt8(0x01)]
    let derSignature = Data(
        [0x30, 0x07, 0x02, 0x02, 0x00, 0x80, 0x02, 0x01, 0x01]
    )

    let decoded = try P256EcdsaSignatureEncoding.derToRaw(derSignature)

    #expect(decoded == expectedRawSignature)
}

@Test func TestParseUnits() throws {
    #expect(try parseUnits(value: "1", decimals: 18) == "1000000000000000000")
    #expect(try parseUnits(value: "1.23", decimals: 6) == "1230000")
    #expect(try parseUnits(value: ".5", decimals: 6) == "500000")
    #expect(try parseUnits(value: "1.2300", decimals: 2) == "123")
    #expect(try parseUnits(value: "0.000000000000000001", decimals: 18) == "1")
}

@Test(arguments: [
    (UnitConversionError.invalidDecimals(-1), "decimals must be 0 or more, got -1."),
    (.invalidValue("1,5"), "Invalid amount \"1,5\": parseUnits takes a decimal number with \".\" as the separator, "
        + "formatUnits a whole number of base units."),
    (.fractionalComponentExceedsDecimals(value: "1.25", decimals: 1), "Amount \"1.25\" has more than 1 decimal places."),
])
func TestUnitConversionErrorsAreReadable(error: UnitConversionError, message: String) {
    #expect((error as any Error).localizedDescription == message)
}

@Test func TestFormatUnits() throws {
    #expect(try formatUnits(value: "1000000000000000000", decimals: 18) == "1")
    #expect(try formatUnits(value: "1230000", decimals: 6) == "1.23")
    #expect(try formatUnits(value: "1", decimals: 6) == "0.000001")
    #expect(try formatUnits(value: "1200000", decimals: 6) == "1.2")
    #expect(try formatUnits(value: "1", decimals: 18) == "0.000000000000000001")
}

@Test func TestParseUnitsRoundsExtraPrecisionToNearestBaseUnit() throws {
    #expect(try parseUnits(value: "1.2345", decimals: 2) == "123")
    #expect(try parseUnits(value: "1.235", decimals: 2) == "124")
    #expect(try parseUnits(value: "1.995", decimals: 2) == "200")
    #expect(try parseUnits(value: "1.5", decimals: 0) == "2")
    #expect(try parseUnits(value: "-1.5", decimals: 0) == "-2")
    #expect(try parseUnits(value: "0.0000000000000000005", decimals: 18) == "1")
}

@Test func TestOMSWalletSessionParsesExpiresAt() throws {
    let session = OMSWalletSession(
        expiresAt: "2026-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com"))
    )

    #expect(OMSWalletSession.parseDate(session.expiresAt) == Date(timeIntervalSince1970: 1_767_225_600))
    #expect(OMSWalletSession.parseDate("2026-01-01T00:00:00.500Z") == Date(timeIntervalSince1970: 1_767_225_600.5))
    #expect(OMSWalletSession.parseDate("not-a-date") == nil)
}

@Test func TestStorableCredentialsRoundTripSessionMetadata() throws {
    let wallet = Wallet(
        id: "wallet-1",
        type: .tron,
        address: "TW39NT9SCCv7aomYYXgh4wcUWag4XtVe2H",
        reference: "main",
        keyOrigin: .imported
    )
    let credentials = StorableCredentials(
        wallet: wallet,
        signerCredentialId: "0xsigner",
        alg: .ecdsaP256Sha256,
        expiresAt: "2026-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        expiryBounds: testExpiryBounds
    )

    let json = try credentials.jsonString()
    let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let restored = try StorableCredentials.from(jsonString: json)

    #expect(object["version"] as? Int == 2)
    #expect(object["walletId"] == nil)
    #expect(object["walletAddress"] == nil)
    #expect(restored.version == 2)
    #expect(restored.wallet == wallet)
    #expect(restored.signerCredentialId == "0xsigner")
    #expect(restored.alg == .ecdsaP256Sha256)
    #expect(restored.expiresAt == "2026-01-01T00:00:00Z")
    #expect(restored.auth == .email(OMSWalletEmailSessionAuth(email: "user@example.com")))
    #expect(object["expiryCeilingEpochSeconds"] as? Double == 4_102_444_800)
    #expect(restored.expiryBounds == testExpiryBounds)
}

@Test func TestOidcRedirectAuthMatchesCustomSchemesWithoutAuthority() throws {
    #expect(
        OIDCRedirectAuth.matchesRedirectURI(
            callbackURL: "omsclientswiftdemo:/callback?code=auth-code&state=state-123",
            redirectURI: "omsclientswiftdemo:/callback"
        )
    )
}

@Test func TestOidcRedirectAuthValidateStateRejectsNonBase64State() throws {
    let pending = PendingOIDCRedirectAuth(
        verifier: "verifier",
        challenge: "challenge",
        nonce: "nonce-123",
        authMode: .authCodePKCE,
        redirectUri: "omsclientswiftdemo://auth/callback",
        issuer: "https://issuer.example",
        provider: nil,
        providerLabel: nil,
        authorizationScope: "proj_1",
        walletType: .ethereum,
        walletSelection: nil,
        sessionLifetimeSeconds: nil,
        signerCredentialId: "0xcredential",
        signerKeyType: .ecdsaP256Sha256
    )

    do {
        try OIDCRedirectAuth.validateState("not-base64", pending: pending)
        #expect(Bool(false))
    } catch let error as OIDCRedirectAuthError {
        #expect(error == .invalidState)
    } catch {
        #expect(Bool(false))
    }
}

func fakeOidcIdToken(exp: Int64 = 1_910_000_100) throws -> String {
    try fakeOidcIdToken(payload: [
        "iss": "https://accounts.google.com",
        "aud": "demo-web-client-id",
        "sub": "google-sub-123",
        "email": "user@example.com",
        "exp": exp
    ])
}

func fakeOidcIdToken(payload: [String: Any]) throws -> String {
    let header = try base64UrlEncodeJSONObject([
        "alg": "none",
        "typ": "JWT"
    ])
    let body = try base64UrlEncodeJSONObject(payload)
    return [header, body, "test-signature"].joined(separator: ".")
}

func expectedOidcHandleHash(_ idToken: String) -> String {
    let digest = SHA256.hash(data: Data(idToken.utf8))
    return base64UrlEncode(Data(digest))
}

private func base64UrlEncodeJSONObject(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return base64UrlEncode(data)
}

private func base64UrlEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
