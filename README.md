# OMS Wallet Swift SDK

Add non-custodial OMS Wallet sign-in, signing, transactions and balances to iOS and macOS apps.

[API reference](https://docs.polygon.technology/wallets/sdk/swift/api-reference) ·
[API.md](API.md)

## Requirements

- Swift 6.2+
- iOS 15+ or macOS 12+
- An OMS publishable key from the OMS Dashboard. Use a sandbox key for development and testnets.

## Install

In Xcode, choose **File -> Add Package Dependencies** and enter
`https://github.com/0xsequence/swift-sdk.git`. Use the dependency rule
**Up to Next Minor Version** with version `0.4.0`.

In a `Package.swift` manifest:

```swift
dependencies: [
    .package(url: "https://github.com/0xsequence/swift-sdk.git", .upToNextMinor(from: "0.4.0"))
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "OMSWallet", package: "swift-sdk")
        ]
    )
]
```

The SDK is distributed only through Swift Package Manager. It is pre-1.0: minor releases can
contain breaking changes. This README also covers changes that are not released yet, including
guest sign-in. They are listed under
[Unreleased](MIGRATION.md#unreleased-waas-v130) in the migration guide and are not in `0.4.0`.

## Quickstart

Turn on **Email** in the wallet settings of the [OMS Dashboard](https://dashboard.polygon.technology),
then sign in with an emailed code, sign a message and send a transaction:

```swift
import OMSWallet

func quickstart(readCode: () async -> String) async throws {
    let omsWallet = try OMSWallet(publishableKey: "your-publishable-key")

    try await omsWallet.wallet.startEmailAuth(email: "user@example.com")
    // The code the user received by email.
    let result = try await omsWallet.wallet.completeEmailAuth(code: await readCode())
    guard let wallet = result.wallet else { return }
    print("Wallet address:", wallet.address)

    let signature = try await omsWallet.wallet.signMessage(
        network: .amoy,
        message: "hello from OMS Wallet"
    )
    print("Signature:", signature)

    // A zero-value transaction to your own wallet on Polygon Amoy (testnet).
    // If your project does not sponsor gas, fund the wallet with test POL first.
    let transaction = try await omsWallet.wallet.sendTransaction(
        network: .amoy,
        to: wallet.address,
        value: "0"
    )
    print("Status:", transaction.status, transaction.txnHash ?? "no hash yet")
}
```

- A transaction that failed on chain is returned with status `.failed`. It is not thrown, so check
  `status`.
- If the call throws `.transactionExecutionUnconfirmed`, the transaction may have been sent. Do
  not send it again. Call `getTransactionStatus(txnId:)` with the error's `txnId`.

To start without an account, sign in as a guest. The wallet's key stays on the device:

```swift
let guest = try await omsWallet.wallet.signInAsGuest()
print("Wallet address:", guest.wallet.address)
```

Guest sign-in has to be enabled for your project. Otherwise it fails with `.requestFailed` and
`upstreamError?.name` is `"AuthMethodUnavailable"`. To keep a guest's wallets beyond the device,
[link an account](docs/sign-in.md#link-accounts).

Create `OMSWallet` once at app startup. It restores a saved session automatically.

## Project settings

- **Publishable key.** The SDK derives the wallet API and indexer URLs from the key prefix and
  project segment. Choose the environment with the key; there is no endpoint setting.

  | Prefix | API base |
  |---|---|
  | `pk_sdbx_` | `https://sandbox-api.polygon.technology` |
  | `pk_live_` | `https://api.polygon.technology` |

- **Allowed origins.** The SDK sends no `Origin` header. Use a publishable key without allowed
  origins.
- **Sign-in methods.** Turn on Email, Google or Apple in the OMS Dashboard. Guest sign-in has to be
  enabled for your project.
- **OIDC redirects.** Register your return URI, such as `yourapp://auth/callback`, as an app URL
  scheme or universal link.
- **Own sign-in providers.** A Google ID token needs a web client ID that OMS accepts as the
  audience. [Sign in with X](docs/sign-in.md#sign-in-with-x) needs your X app's client ID and secret
  configured for your project.

## What you can do

| Task | Start with | Guide |
|---|---|---|
| Sign in with email, Google, Apple, X or a custom OIDC provider | `signInWithOidcIdToken`, `startOIDCRedirectAuth` | [Sign-in](docs/sign-in.md) |
| Sign in as a guest, or link accounts | `signInAsGuest`, `startEmailLink` | [Guest mode](docs/sign-in.md#guest-mode), [Link accounts](docs/sign-in.md#link-accounts) |
| Choose or claim a wallet yourself | `walletSelection: .manual` | [Manual wallet selection](docs/sign-in.md#manual-wallet-selection) |
| Follow session state and sign out | `addSessionChangeObserver`, `signOut` | [Sessions](docs/sessions.md) |
| Sign messages and typed data | `signMessage`, `signTypedData` | [Wallets and signing](docs/wallets.md) |
| Use Tron wallets or import a private key | `createWallet(walletType:)`, `importWallet` | [Tron wallets](docs/wallets.md#tron-wallets), [Import a wallet](docs/wallets.md#import-a-wallet) |
| Send transactions and call contracts | `sendTransaction`, `callContract` | [Transactions](docs/transactions.md) |
| Read balances and history | `indexer.getBalances`, `indexer.getTransactionHistory` | [Balances and networks](docs/balances.md) |
| Format token amounts | `parseUnits`, `formatUnits` | [Unit formatting](docs/transactions.md#unit-formatting) |
| Manage access and remote sessions | `listAccess`, `authorizeRemoteAccess` | [Access and remote sessions](docs/remote-access.md) |

## Errors

SDK methods throw `OMSWalletError`. Branch on `code`. The
[error table](docs/error-contracts.md#error-codes) says for each code whether anything was sent and
what to do. The three to handle first:

- **Unknown outcome** (`.transactionExecutionUnconfirmed`, `.walletOutcomeUnconfirmed`): do not
  repeat the call. Check `getTransactionStatus(txnId:)`, `listWallets()` (from a sign-in call, sign
  in again) or `listAccess()`.
- **Session ended** (`.sessionExpired`, `.sessionMissing`): sign in again.
- **Wrong key** (`.validationError` when creating `OMSWallet`, or HTTP 401): check the publishable
  key.

## Security

- Wallet API requests are signed with a P-256 session key that is not stored in session storage.
- On an iOS device the key is in the Secure Enclave. The Simulator and macOS use a non-extractable
  Keychain key.
- Sign-in, account linking, wallet import, and listing, selecting, creating and claiming wallets
  verify an AWS Nitro enclave attestation.
- Publishable keys are public identifiers. Never put a secret key (`sk_`) in an app.
- Details: [Security model](docs/security.md). To report a vulnerability, see
  [SECURITY.md](SECURITY.md).

## Examples and links

- [SDK demo](Examples/sdk-demo/README.md): SwiftUI app with email, Google, Apple and guest sign-in.
- [Trails Actions](Examples/trails-actions/README.md): swaps and earn deposits with the Trails API.
- [API reference](API.md)
- [Migration guide](MIGRATION.md)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
