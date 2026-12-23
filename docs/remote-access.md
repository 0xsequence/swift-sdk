# Access and remote sessions

## List and revoke access

```swift
let grants = try await omsWallet.wallet.listAccess()

// All pages are of one wallet: switching the active wallet in between throws `.sessionMissing`.
for try await page in omsWallet.wallet.listAccessPages(pageSize: 25) {
    print(page.grants)
}

if let grant = grants.first(where: { !$0.credential.isCaller }) {
    switch grant {
    case .direct(let credential):
        try await omsWallet.wallet.revokeAccess(credentialId: credential.credentialId)
    case .remote(let remote):
        try await omsWallet.wallet.revokeAccess(
            credentialId: remote.credential.credentialId,
            sessionId: remote.sessionId
        )
    }
}
```

`WalletCredential.identity` names the identity accountable for a grant: for a direct credential
the identity that obtained it, for a remote session the owner that authorized it (`nil` on older
entries).

## Remote access (smart sessions)

For an owner-approved smart session, inspect the remote credential before showing consent, then
authorize bounded grants: `.nativeTransfer` (optionally limited to recipients), `.erc20Transfer`,
`.contractCall` (one contract function, with optional parameter constraints), and
`.typedDataSign` (one EIP-712 primary type, with domain pins, field constraints and usage windows).
A grant kind this SDK version does not know reads as `.unknown(kind:)`. The returned wallet and session IDs can be shared with the
remote backend; backend credential registration and execution stay outside this SDK surface. The wallet service
caps the requested session expiry at the remote credential's expiry.

The wallet service limits the active remote sessions per wallet (100 by default). Past the limit,
`authorizeRemoteAccess` throws `.requestFailed` with `status == 409`, `retryable == false`, and
`upstreamError?.code == "7208"` (`SessionCapExceeded`). Revoke an existing session with
`revokeAccess(credentialId:sessionId:)`, then authorize again.

```swift
import Foundation

let credentialId = "remote-credential-id"
let metadata = try await omsWallet.wallet.inspectRemoteCredential(credentialId: credentialId)
// Render these returned public fields in your app's consent UI before authorizing access.
print(metadata.appName, metadata.appUrl)

let requestedExpiry = ISO8601DateFormatter().string(
    from: Date().addingTimeInterval(3_600)
)

let session = try await omsWallet.wallet.authorizeRemoteAccess(
    credentialId: credentialId,
    network: .polygon,
    grants: [
        .nativeTransfer(
            to: "0x1111111111111111111111111111111111111111",
            limit: "1000000000000000"
        )
    ],
    expiresAt: requestedExpiry
)

let details = try await omsWallet.wallet.getRemoteAccessSession(sessionId: session.sessionId)
let usage = try await omsWallet.wallet.getRemoteAccessSessionUsage(
    sessionId: session.sessionId,
    network: .polygon
)
// Each SmartSessionGrantUsage has `used` (cumulative amount) and, for a `typedDataSign` grant,
// `uses` (signatures made) and `window` (the current window's index, uses and amount).
try await omsWallet.wallet.revokeAccess(
    credentialId: credentialId,
    sessionId: session.sessionId
)
```
