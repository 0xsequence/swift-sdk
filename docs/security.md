# Security model

Wallet API requests are signed with a P-256 session key using the `ecdsa-p256-sha256` signing algorithm. On an iOS device the key is generated in the Secure Enclave: the private key never leaves it and can only be used to sign while the device is unlocked, and there is no fallback to a software key (sign-in fails with `OMSWalletError` code `.storageError` if the Secure Enclave cannot create it). The iOS Simulator has no Secure Enclave, so there, and on macOS, the key is a non-extractable Keychain key. The key is not serialized into SDK session storage.

Sign-in (`CommitVerifier` and `CompleteAuth`), account linking, wallet import, and listing, selecting, creating and claiming wallets verify the AWS Nitro enclave attestation the wallet service attaches to each response. Its user data, `Sequence/<version>:<base64 SHA-256>`, binds the document to the request and response; version 2 also covers the request's `OMS-Wallet-Signature` header, so a relay that re-signs a request with its own key cannot produce a matching attestation. Every attested call requires version 2: a successful answer without an attestation, or an attestation that is older or does not match, fails with `.attestationVerificationFailed`, and a failed `CommitVerifier` ends sign-in before the SDK submits any code or token. A non-2xx answer without an attestation is an ordinary `.requestFailed` with its HTTP status, and its body is not read.

Wallet service requests do not follow HTTP redirects: a redirect fails the request.

`attestationPolicy` on `OMSWallet` selects what must accept the enclave's measurement (PCR0), for every attested call:

| `attestationPolicy` | Accepts the enclave when |
|---|---|
| `.pinned` (default) | its PCR0 is one of the measurements shipped by the SDK |
| `.council` | enough of the trusted third parties whose public keys ship with the SDK signed that PCR0 for a release: two in Production, one in Staging. The wallet service returns their signatures in the `X-Attestation-Endorsement` response header |
| `.both` | both of the above hold |

Development has no trusted third parties, and this SDK version ships no trusted third party keys for Production or Staging either, so `OMSWallet(publishableKey:attestationPolicy:)` throws `.validationError` for `.council` and `.both`. They never fall back to `.pinned`. `.pinned` does not read the endorsement header. Creating a second `OMSWallet` for the same project and environment with a different `attestationPolicy` also throws `.validationError`, because both would share one wallet.

```swift
let omsWallet = try OMSWallet(publishableKey: "your-publishable-key", attestationPolicy: .pinned)
```

Wallet import has its own attestation and encryption details in [Import a wallet](wallets.md#import-a-wallet).
