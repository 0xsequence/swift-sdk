import Foundation
import Testing
@testable import OMSWallet

// What the SDK keeps on the device. People signed in with a released version must stay signed in,
// so the key names and the JSON written here must keep reading and writing as they are.

private let goldenEnvironment = OMSWalletEnvironment(
    walletApiUrl: "https://wallet.example.test",
    indexerGatewayUrl: "https://indexer.example.test/v1/IndexerGateway/"
)
/// SHA-256 of the wallet API origin, a zero byte and the project ID `proj_golden`.
private let goldenSuffix = "bd3f88f77b7287cd1c37643143b48ed565a79308ab2ce3133ab2fa7241accf92"

@Test func TestStoredKeyNames() {
    let environment = goldenEnvironment
    let scope = "proj_golden"

    #expect(Constants.credentialsStorageKey(environment: environment, scope: scope)
        == "oms-wallet-credentials-\(goldenSuffix)")
    #expect(Constants.credentialApplicationTag(environment: environment, scope: scope)
        == "oms-wallet-credential-\(goldenSuffix)")
    #expect(Constants.credentialNonceStorageKey(environment: environment, scope: scope)
        == "oms-wallet-credential-nonce-\(goldenSuffix)")
    #expect(Constants.guestCredentialApplicationTag(environment: environment, scope: scope)
        == "oms-wallet-guest-credential-\(goldenSuffix)")
    #expect(Constants.guestCredentialNonceStorageKey(environment: environment, scope: scope)
        == "oms-wallet-guest-credential-nonce-\(goldenSuffix)")
    #expect(Constants.guestStorageKey(environment: environment, scope: scope)
        == "oms-wallet-guest-\(goldenSuffix)")
    #expect(Constants.oidcRedirectAuthStorageKey(environment: environment, scope: scope)
        == "oms-wallet-oidc-redirect-auth-\(goldenSuffix)")
}

private func sessionRecordJSON(auth: String, extra: String = "") -> String {
    """
    {"version":2,"wallet":{"id":"wallet-main","type":"ethereum",\
    "address":"0x1111111111111111111111111111111111111111","reference":"primary","keyOrigin":"enclave"},\
    "signerCredentialId":"0xmock-credential","alg":"ecdsa-p256-sha256",\
    "expiresAt":"2099-01-01T00:00:00Z","auth":\(auth),"expiryCeilingEpochSeconds":4102444800\(extra)}
    """
}

struct StoredSessionCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let json: String
    let auth: OMSWalletSessionAuth
}

private let storedSessionCases = [
    StoredSessionCase(
        testDescription: "email",
        json: sessionRecordJSON(auth: #"{"type":"email","email":"user@example.com"}"#),
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com"))
    ),
    StoredSessionCase(
        testDescription: "oidc",
        json: sessionRecordJSON(
            auth: #"{"type":"oidc","flow":"id-token","issuer":"https://accounts.google.com","#
                + #""provider":"google","providerLabel":"Google","email":"user@example.com"}"#
        ),
        auth: .oidc(OMSWalletOidcSessionAuth(
            flow: .idToken,
            issuer: "https://accounts.google.com",
            provider: "google",
            providerLabel: "Google",
            email: "user@example.com"
        ))
    ),
    StoredSessionCase(
        testDescription: "oauth2",
        json: sessionRecordJSON(auth: #"{"type":"oauth2","issuer":"https://x.com","provider":"x"}"#),
        auth: .oauth2(OMSWalletOAuth2SessionAuth(issuer: "https://x.com", provider: "x"))
    ),
    StoredSessionCase(
        testDescription: "guest",
        json: sessionRecordJSON(auth: #"{"type":"guest"}"#, extra: #","signerSlot":"guest""#),
        auth: .guest
    )
]

private func jsonObject(_ json: String) throws -> NSDictionary {
    try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
}

@Test(arguments: storedSessionCases)
func TestStoredSessionRecordRestoresAndIsWrittenBackUnchanged(_ stored: StoredSessionCase) throws {
    let projectId = "proj_golden"
    let keychain = InMemoryKeychain()
    let key = Constants.credentialsStorageKey(environment: goldenEnvironment, scope: projectId)
    _ = try keychain.set(stored.json, forKey: key)

    let fixture = makeMockWalletClient(
        environment: goldenEnvironment,
        projectId: projectId,
        keychain: keychain,
        runWhenActive: { _ in {} }
    )

    #expect(fixture.client.activeWallet == Wallet(
        id: "wallet-main",
        type: .ethereum,
        address: "0x1111111111111111111111111111111111111111",
        reference: "primary",
        keyOrigin: .enclave
    ))
    #expect(fixture.client.session == OMSWalletSession(expiresAt: "2099-01-01T00:00:00Z", auth: stored.auth))
    let written = try StorableCredentials.from(jsonString: stored.json).jsonString()
    #expect(try jsonObject(written) == jsonObject(stored.json))
}

@Test func TestStoredGuestRecordFormat() throws {
    let json = #"{"version":1,"walletIds":{"ethereum":"wallet-main","solana":"wallet-solana"}}"#
    let record = try WebRPCJSON.makeDecoder().decode(
        WalletCredentialSession.GuestRecord.self,
        from: Data(json.utf8)
    )

    #expect(record.walletIds == ["ethereum": "wallet-main", "solana": "wallet-solana"])
    let written = String(decoding: try WebRPCJSON.makeEncoder().encode(record), as: UTF8.self)
    #expect(try jsonObject(written) == jsonObject(json))
}

@Test(arguments: [
    "",
    #","consumed":true,"identityType":"oauth2","linkWalletIds":["wallet-main"]"#
])
func TestStoredRedirectRecordFormat(_ extra: String) throws {
    let json = """
    {"verifier":"verifier","challenge":"challenge","nonce":"nonce","authMode":"auth-code-pkce",\
    "redirectUri":"omsclientswiftdemo://auth/callback","issuer":"https://issuer.example",\
    "provider":"google","providerLabel":"Google","authorizationScope":"proj_golden",\
    "walletType":"ethereum","walletSelection":"manual","sessionLifetimeSeconds":604800,\
    "signerCredentialId":"0xmock-credential","signerKeyType":"ecdsa-p256-sha256"\(extra)}
    """
    let pending = try PendingOIDCRedirectAuth.from(jsonString: json)

    #expect(try jsonObject(pending.jsonString()) == jsonObject(json))
}
