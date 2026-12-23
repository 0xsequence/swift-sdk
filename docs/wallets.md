# Wallets and signing

## Sign and verify messages

```swift
let signature = try await omsWallet.wallet.signMessage(
    network: .amoy,
    message: "hello from OMS Wallet"
)

// Omit `walletAddress` to verify against the active wallet, or pass any address to verify
// without a session.
let isValid = try await omsWallet.wallet.isValidMessageSignature(
    network: .amoy,
    message: "hello from OMS Wallet",
    signature: signature
)
```

`signMessage` refuses a message that starts with `OMS Wallet reserved message:`, as text or hex
encoded, with `.validationError`.

Every `isValid…Signature` method takes an optional `walletAddress`. With an address it needs no
session and ignores the active wallet. Without one it uses the active wallet's address: it throws
`.sessionMissing` when signed out and `.validationError` when the active wallet belongs to another
chain family (for example an Ethereum wallet passed to `isValidSolanaMessageSignature`).

For a selected Solana wallet, use the Solana-specific message methods; off-chain messages do not
require a cluster:

```swift
let signature = try await omsWallet.wallet.signSolanaMessage(message: "hello from Solana")
let valid = try await omsWallet.wallet.isValidSolanaMessageSignature(
    message: "hello from Solana",
    signature: signature
)
```

## Sign typed data

```swift
let typedData: JSONValue = .object([
    "domain": .object([
        "name": .string("Example"),
        "version": .string("1"),
        "chainId": .integer(80002)
    ]),
    "message": .object([
        "contents": .string("hello from OMS Wallet")
    ]),
    "primaryType": .string("Message"),
    "types": .object([
        "Message": .array([
            .object([
                "name": .string("contents"),
                "type": .string("string")
            ])
        ])
    ])
])

let signature = try await omsWallet.wallet.signTypedData(
    network: .amoy,
    typedData: typedData
)

let typedDataValid = try await omsWallet.wallet.isValidTypedDataSignature(
    network: .amoy,
    typedData: typedData,
    signature: signature
)
```

Integers in `typedData` are signed exactly. A `uint256` above `UInt64.max` must be a decimal
`.string`: a `.number` of 2^53 or more may already be rounded, so the SDK rejects it with
`validationError`. This includes a larger integer decoded from JSON text into `JSONValue`. If you
have the typed data as JSON text, pass `.string(text)` instead of decoding it.

## Tron wallets

Tron wallets are EOAs and always execute in native mode, so the Tron methods take no `mode`
parameter. Create one with `createWallet(walletType: .tron)`, sign in with `walletType: .tron`, or
import a secp256k1 private key with `.tron(_:)`. Tron addresses are Base58Check strings (`T…`).
Supported networks are `TronNetwork.mainnet` and `TronNetwork.nile`. TRC-10 tokens are not
supported.

```swift
let created = try await omsWallet.wallet.createWallet(walletType: .tron)

let signature = try await omsWallet.wallet.signTronMessage(message: "some message to sign")
let isValid = try await omsWallet.wallet.isValidTronMessageSignature(
    walletAddress: created.wallet.address,
    message: "some message to sign",
    signature: signature
)
```

`signTronTypedData(typedData:)` and `isValidTronTypedDataSignature(walletAddress:typedData:signature:)`
sign and verify TIP-712 typed data, whose address values may be Base58Check.

## Import a wallet

Wallet import verifies AWS Nitro enclave attestations against measurements managed by each OMS
environment. Development uses Nitro debug mode, whose all-zero PCR0 does not identify a specific
enclave image; use only disposable test keys there. Staging and Production accept only the release
measurements shipped by the SDK.

```swift
let omsWallet = try OMSWallet(publishableKey: "your-publishable-key")

let imported = try await omsWallet.wallet.importWallet(
    privateKey: .ethereum("0x..."),
    reference: "Imported wallet"
)
print(imported.wallet.keyOrigin == .imported)
```

On iOS 26 and macOS 26 or later, `importWallet` seals the key with post-quantum HPKE X-Wing
(`mlkem768-x25519-sha256-aes256gcm`, CryptoKit). Earlier OS versions, which have no X-Wing in
CryptoKit, use P-256 (`p256-sha256-aes256gcm`). The suite depends only on the OS, never on a server
answer.

Ethereum and Tron imports (both secp256k1) accept a 32-byte raw scalar or 64 hexadecimal digits,
optionally prefixed with `0x`, through `.ethereum`/`.ethereumBytes` or `.tron`/`.tronBytes`. Solana imports accept a 32-byte seed or 64-byte keypair as raw bytes, or the base58 encoding
of either. The SDK does not persist plaintext imported keys. For
caller-managed HPKE flows, use `getWalletImportRecipientKey(cipherSuite:)` and then
`importEncryptedWallet(walletType:keyMaterial:reference:)`; both responses remain attestation
verified. The recipient `publicKey` is base64 SPKI DER for P-256 and the base64 raw key for X-Wing.
Seal in HPKE base mode with empty info and aad, and pass `encapsulatedKey` (for P-256 the
uncompressed point) and `ciphertext` as base64.

## Get a wallet ID token

```swift
let idToken = try await omsWallet.wallet.getIdToken()

let scopedIdToken = try await omsWallet.wallet.getIdToken(
    ttlSeconds: 3_600,
    customClaims: [
        "role": .string("member"),
        "features": .array([.string("trading")])
    ]
)
```
