# Public Error Contracts

This document is the audit surface for Swift SDK error behavior. It records which
public runtime surfaces can fail, which structured `OMSWalletError` shape apps
should see, what recovery decision the error supports, whether `upstreamError`
should be present, and which tests own the contract.

## Terms

- `code` is the stable app-facing compatibility field. Branch on
  `OMSWalletErrorCode` raw values for durable app behavior.
- `operation` identifies the public SDK operation that failed. Use
  `operation.rawValue` for logs and analytics.
- `retryable` is nullable. When it is non-nil, it describes the failed SDK
  operation, not the whole user intent. For example, retryable transaction
  status polling means retry status lookup; it does not mean blindly resend the
  original transaction write.
- `upstreamError` is normalized diagnostic detail from a remote OMS service
  response, malformed remote response, or transport failure. Use it for logging
  and service-specific troubleshooting, not primary app branching.
  `upstreamError.service` is `.waas` or `.indexer` (raw values `"waas"` and
  `"indexer"`). `upstreamError.code` is a string; numeric WebRPC codes are
  stringified (e.g. `"7313"`). `upstreamError.cause` is the reason the service
  gave for the error, when it gave one, such as why a request was invalid. It is
  set only from the service's response, never from the SDK's own transport
  failures.
- `underlyingError` is Swift-local diagnostic context. It is present when the
  SDK wraps a lower-level Swift error such as an internal transaction-flow error, HTTP transport
  failures, `URLError`, generated service-client failures, or a decoding error. For wallet API
  calls, transport failures (a `URLError`, including the SDK's request timeout) reach the SDK
  wrapped in the generated client's `WebRPCTransportError`, which keeps only their description, so
  `underlyingError` is that transport error, not the `URLError`.
  It can be absent for deliberate local SDK errors such as missing session and
  stale wallet selection. Do not serialize or depend on `underlyingError` for
  cross-SDK behavior.
- `OMS_TRANSACTION_EXECUTION_UNCONFIRMED` means transaction preparation
  succeeded and produced a `txnId`, but the execute request failed before the
  SDK could confirm whether the transaction was submitted. Do not blindly resend
  the write.
- `OMS_TRANSACTION_STATUS_LOOKUP_FAILED` means the transaction was submitted,
  but post-submit status polling failed. Retry by checking transaction status
  with the returned `txnId`.

## Handling errors

Public methods throw `OMSWalletError` with `code`, `operation`, `status`, `retryable` and `txnId`.
Branch on `code`. When the service explains an error,
`upstreamError.cause` holds its reason behind a generic message such as
`"The request was invalid"`, for example
`"wallet is not activated on chain: it must receive TRX or a token before it can send"`.

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
do {
    let txResult = try await omsWallet.wallet.sendTransaction(
        network: .amoy,
        to: "0x1111111111111111111111111111111111111111",
        value: value
    )
    if txResult.status == .pending {
        print("Submitted:", txResult.txnId)
    } else {
        print("Sent:", txResult.txnHash ?? "no hash")
    }
} catch let error as OMSWalletError {
    switch error.code {
    case .sessionMissing, .sessionExpired:
        print("Sign in again")
    case .httpError where error.retryable == true:
        print("Retry:", error.localizedDescription)
    case .transactionExecutionUnconfirmed:
        print("Execution unconfirmed:", error.txnId ?? "unknown")
    case .transactionStatusLookupFailed:
        print("Transaction status lookup failed:", error.txnId ?? "unknown")
    case .guardUnavailable:
        print("Guard unreachable, retry later")
    case .guardRejected:
        print("Guard refused:", error.localizedDescription)
    default:
        print("OMS Wallet error:", error.localizedDescription, error.upstreamError as Any)
    }
}
```

## Error codes

| Code | Meaning | Was anything sent? | What to do |
|---|---|---|---|
| `OMS_HTTP_ERROR` (`.httpError`) | The service answered with an HTTP error. | Reads and auth: no effect. Writes: see the send codes. | Retry if `retryable`. HTTP 401: check the publishable key. |
| `OMS_INVALID_RESPONSE` (`.invalidResponse`) | A response could not be read or did not have the expected shape. | The request was sent. | Check the current state before repeating a write. |
| `OMS_REQUEST_FAILED` (`.requestFailed`) | The request failed or was refused; the message has the reason. | It may have reached the service. | Fix what the message names, or retry if `retryable`. |
| `OMS_AUTH_COMMITMENT_CONSUMED` (`.authCommitmentConsumed`) | The sign-in code or redirect was already used. | Yes. | Start the sign-in again. |
| `OMS_SESSION_MISSING` (`.sessionMissing`) | No session, wallet or pending sign-in, or it changed during the call. | No. | Sign in, or start the email sign-in or link first. |
| `OMS_SESSION_EXPIRED` (`.sessionExpired`) | The session ended. | No. | Sign in again. |
| `OMS_WALLET_SELECTION_STALE` (`.walletSelectionStale`) | The pending wallet selection was replaced. | No. | Use the current selection, or sign in again. |
| `OMS_WALLET_SELECTION_UNAVAILABLE` (`.walletSelectionUnavailable`) | The wallet is not one of the offered options. | No. | Pick an offered wallet. |
| `OMS_WALLET_SELECTION_IN_FLIGHT` (`.walletSelectionInFlight`) | A selection is already being processed. | No. | Wait for it to finish. |
| `OMS_TRANSACTION_EXECUTION_UNCONFIRMED` (`.transactionExecutionUnconfirmed`) | The send could not be confirmed. | It may have been. | Do not send again; call `getTransactionStatus(txnId:)`. |
| `OMS_TRANSACTION_STATUS_LOOKUP_FAILED` (`.transactionStatusLookupFailed`) | Sent, but the status could not be read. | Yes. | Call `getTransactionStatus(txnId:)`. |
| `OMS_VALIDATION_ERROR` (`.validationError`) | An argument or setting is not valid. | No. | Correct what the message names. |
| `OMS_STORAGE_ERROR` (`.storageError`) | The keychain could not be read or written. | Usually not. | Retry once the keychain can be used, for example after unlocking the device. |
| `OMS_ATTESTATION_VERIFICATION_FAILED` (`.attestationVerificationFailed`) | The response could not be proven to come from the wallet service. | It may have reached the service. | Do not trust the result. With an HTTP status in the message, fix that first. With a clock difference in the message, check the device's date and time. |
| `OMS_WALLET_ADDRESS_ALREADY_IMPORTED` (`.walletAddressAlreadyImported`) | The imported address already has a wallet. | Yes; nothing was created. | Use the existing wallet. |
| `OMS_WALLET_OUTCOME_UNCONFIRMED` (`.walletOutcomeUnconfirmed`) | A wallet may have been created, claimed or imported, or remote access authorized. | It may have reached the service. | Call `listWallets()` (after a sign-in call, sign in again) or `listAccess()` before trying again. |
| `OMS_STEP_UP_REQUIRED` (`.stepUpRequired`) | Linking or unlinking needs a recent sign-in. | Yes; nothing changed. | Sign in again, then retry. |
| `OMS_GUARD_REJECTED` (`.guardRejected`) | The guard co-signer refused. | Nothing was signed or sent. | Change the request. |
| `OMS_GUARD_UNAVAILABLE` (`.guardUnavailable`) | The guard co-signer could not be reached. | Nothing was signed or sent. | Retry later. |
| `OMS_GUEST_WALLET_UNREACHABLE` (`.guestWalletUnreachable`) | The saved guest wallet can no longer be reached. | No. | Offer account sign-in; `deleteGuestAccount()` starts a new guest. |
| `OMS_FEE_OPTION_NOT_SELECTED` (`.feeOptionNotSelected`) | No fee option was chosen, or `.firstAvailable` found none covered by the wallet's balance. | No. | Fund the wallet or choose an offered option, then send again. If the wallet has funds, its balance may have been unavailable: try again. |
| `OMS_CODE_INCORRECT` (`.codeIncorrect`) | The emailed code is wrong. | Yes; nothing changed. | Enter the code again. |
| `OMS_CODE_EXPIRED` (`.codeExpired`) | The emailed code can no longer be used. | Yes; nothing changed. | Call `startEmailAuth(email:)` or `startEmailLink(email:)` again. |
| `OMS_SIGN_IN_CANCELLED` (`.signInCancelled`) | The user cancelled at the sign-in provider. | No sign-in or link was made. | Offer sign-in again. |

Insufficient funds has no code of its own. It shows up as `feeOptionNotSelected` when no fee option
can be paid, or as a failed send whose `upstreamError.cause` says why (a simulation failure, service
code `7314`, among them).

## Maintenance Approach

- Update this matrix, `Tests/OMSWalletTests/PublicErrorContractsTests.swift`,
  the generated `API.md` (`scripts/generate-api.sh`), and `README.md` together
  when a public SDK method gains, removes, or intentionally changes an error
  contract.
- Keep backend and upstream mapping tests representative rather than exhaustive
  per method. Cover each transport or response family through real public calls
  instead of duplicating the same assertions for every method.
- Public runtime methods should own runtime error contract coverage. Use internal
  test fixtures only when the normalized field shape itself is the unit under test.
- Keychain, signer, and storage classes are internal platform boundaries in this
  SDK. Cover their failures in focused tests unless a failure is intentionally
  normalized through a documented public `OMSWalletError`.
- Serialized contract changes are not automatically regressions. Decide whether
  the new error shape is the intended public contract: if correct, update the
  assertion and related docs; if accidental, fix the implementation.
- Treat message changes as user-visible API changes, even when `code` and
  recovery behavior are unchanged.

## SDK Matrix

Wallet service errors carry their reason in the message (`<generic>: <cause>`), with what to check added for
HTTP 401. `getBalances` and `getTransactionHistory` refuse a `walletAddress` that is not `0x` and 40
hex digits with `.validationError` before any request, as the EVM signature checks do. A provider
`access_denied` or `user_cancelled_authorize` callback is `.signInCancelled`.

| Public surface | Failure family | User-facing error | Recovery meaning | `upstreamError` | Covering test |
|---|---|---|---|---|---|
| `omsWallet.wallet.startEmailAuth`, representative WaaS methods | WaaS transport failure | `OMSWalletError`, `.requestFailed`, operation-specific, `retryable == true` for transport failures | Retry the same read/auth request when appropriate | Present | `PublicErrorContractsTests.swift` |
| Requests signed with the session credential (wallet calls, `Execute`, the expiry refresh, wallet import) | The request takes more than 30 seconds in all: waiting for its turn behind the SDK's other requests of the same credential, signing, and the response, resends included. The call returns at the deadline even when the signer is still running (signing runs off the Swift concurrency pool, so a blocking signer cannot delay it); a request whose signing finishes later is never sent. Cancelling the calling task answers it at once with `CancellationError`, and a request not yet sent is then never sent. `URLSession`'s own timeout only limits the time between received bytes | `.requestFailed`, `retryable == true`, `upstreamError.name == "WebrpcRequestFailed"`; `underlyingError` is the generated client's transport error describing `URLError.timedOut` (not the `URLError` itself); the request is cancelled. A request counts as possibly sent only once its HTTP request is about to start, after signing. For `Execute`, the rows below apply: one that timed out while waiting or being signed was never sent, one that was sent stays `.transactionExecutionUnconfirmed` | Retry; for `Execute`, only when it was not sent | Present (`WebrpcRequestFailed`) | `SignedRequestDeadlineTests.swift` |
| `startEmailAuth`, `signInWithOidcIdToken` | A sign-out or newer sign-in came before the answer | `.sessionMissing`, or the attempt's own request error; the newer session or sign-out is left as it is, and no sign-in is pending from this attempt | Nothing to do; continue with the newer state | Absent | `SupersededSignInTests.swift` |
| Email, ID token, redirect and guest sign-in | Another process sharing the keychain replaces the signing key while `CompleteAuth` is in flight | `.sessionMissing` with the method's operation; no session is stored and the newer key is kept | Sign in again | Absent | `SupersededSignInTests.swift` |
| Requests signed with the session credential | The session ends (sign-out, a new sign-in, expiry, a server rejection, or another process replacing the key) while the request waits for its turn or is signed | `.sessionExpired` when it expired or WaaS rejected it, otherwise `.sessionMissing`, with the method's operation; the request is not sent and no key is created for it. `Execute` keeps its "Active wallet session changed" error | Sign in again if needed; nothing was sent | Absent | `SignedRequestDeadlineTests.swift` |
| Wallet switch, account link, guest renewal and the expiry refresh | Another process sharing the keychain deleted or replaced the stored session | The session ends with a `.signedOut` change; nothing is written and a guest is not signed in again. A wallet switch throws `.sessionMissing` | Sign in again | Absent | `WaasV130Tests.swift` |
| `omsWallet.wallet.completeEmailAuth` | WaaS domain error | SDK-specific code such as `.authCommitmentConsumed` | Follow the SDK code; for consumed commitments, restart auth | Present | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.*`, representative WaaS methods | WaaS HTTP error | `OMSWalletError`, `.httpError`, `status`, `retryable == true` for 5xx | Use SDK code/status for branching; log upstream detail | Present | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.completeEmailAuth` and `PendingWalletSelection` actions | Local auth/session/selection state | `.sessionMissing`, `.walletSelectionStale`, `.walletSelectionUnavailable`, or `.walletSelectionInFlight` (`OMS_WALLET_SELECTION_IN_FLIGHT`) | Fix local flow state or restart auth; no remote diagnostics are expected | Absent | `PublicErrorContractsTests.swift` |
| `OMSWallet(publishableKey:attestationPolicy:)` | `.council` or `.both` where this SDK version ships too few trusted third party keys (every environment today), or another `attestationPolicy` than an existing `OMSWallet` for the same project and environment | Thrown `OMSWalletError` with `.validationError`; never falls back to `.pinned` | Use `.pinned`, or the same policy as the existing instance | Absent | `AttestationEndorsementTests.swift` |
| OIDC redirect and ID-token auth methods | Local OIDC config or validated callback failure | Thrown `OMSWalletError` with `.sessionMissing` or `.validationError` | Fix redirect config or restart OIDC flow | Absent | `PublicErrorContractsTests.swift` |
| `handleOIDCRedirectCallback` | URL or state does not match the pending redirect | `.notOIDCRedirectCallback` result | Ignore the unrelated callback; the pending redirect remains available | Absent | `MockWalletTests.swift` |
| `omsWallet.wallet.startOIDCRedirectAuth`, `handleOIDCRedirectCallback` | Local OIDC redirect-state persistence or restore failure | Thrown `OMSWalletError` with `.storageError` | Retry OIDC auth after resolving the local storage issue | Absent | `PublicErrorContractsTests.swift` |
| Protected wallet methods: `getIdToken`, signing and transaction methods, wallet import, `getTransactionStatus`, access authorization/usage/listing/revocation | Missing or expired local session | `.sessionMissing` or `.sessionExpired` | Authenticate again or recover local session. A locally expired session is first refreshed with `GetCredential`; no other request is made. A locally expired guest session signs in again with the guest key instead. A server that extended the session lets the method continue. A session whose keychain key another process removed or replaced ends without a request: `.sessionExpired` (and an `.expired` change) when its stored record is still its own or its expiry passed, `.sessionMissing` (and `.signedOut`) when another sign-in replaced it | Absent | `PublicErrorContractsTests.swift`, `CredentialExpiryRefreshTests.swift`, `SharedWalletTests.swift` |
| `omsWallet.wallet.claimWallet`, `PendingWalletSelection.claimAndSelectWallet`, and automatic wallet selection when it claims a claimable wallet | WaaS rejects the claim with `AccountNotFound` (code `7301`, HTTP 404): the wallet is not allocated to the caller's verified email, was already claimed, or the caller has no verified email | `.requestFailed`, `status == 404`, `retryable == false`, operation `.walletClaimWallet` or `.pendingWalletSelectionClaimAndSelectWallet` (or the sign-in method's operation during automatic selection). Both keep the pending selection or current session and active wallet; `claimAndSelectWallet` rejects an ID outside the selection's `claimableWallets` locally with `.walletSelectionUnavailable`. Automatic selection fails sign-in and ends the session, as a failed wallet creation does, without creating a wallet instead | Refresh the claimable wallets by signing in again, or use another wallet | Present (`name == "AccountNotFound"`, `code == "7301"`) | `ClaimableWalletTests.swift` |
| Protected wallet methods above, and `useWallet`, `claimWallet`, `createWallet`, `listWallets` with an active wallet | WaaS answers a request signed with the active session's credential with not found (`KeyNotFound`, code `7202`) or expired (`KeyExpired`, code `7203`) | `.sessionExpired` with the method's operation; the session ends and session change observers receive `.expired` once. This includes a rejected `Execute`: WaaS rejects the credential before the handler runs, so nothing was sent and the error is `.sessionExpired` without `txnId`, not `.transactionExecutionUnconfirmed`. Status polling after a submitted transaction keeps `.transactionStatusLookupFailed` with its `txnId` (and the session still ends). Sign-in flows and unsigned public calls (`inspectRemoteCredential`, `isValid*`) are not mapped: their `7202` refers to another credential and stays `.requestFailed`. A guest session is not ended: the SDK signs in again with the guest key in the background, the call throws WaaS's `.requestFailed` once that finished, and a retry uses the new credential. The guest session ends as above only when that sign-in fails (for example, the guest key is gone) | Authenticate again (a guest: retry) | Absent | `PublicErrorContractsTests.swift` |
| Protected wallet methods above | WaaS answers a wallet call with `Unauthorized` (code `7207`, HTTP 401), which is not specific to the credential (for example, no access to that wallet) | `.requestFailed` with the method's operation, `status == 401`, `retryable == false`. The SDK then starts a background `GetCredential` (joining one in flight): a revoked credential ends the session as in the next row, otherwise the session is kept and its expiry refreshed | Follow the upstream detail; do not treat it as session expiry | Present (`name == "Unauthorized"`, `code == "7207"`) | `PublicErrorContractsTests.swift` |
| Protected wallet methods above, the session expiry timer, the background expiry refresh, and session restore | WaaS answers the SDK's expiry refresh (`GetCredential`) with `Unauthorized` (code `7207`). `GetCredential` involves no wallet, so this means the credential was revoked. Only the WaaS code counts: the API gateway's `Unauthorized` with code `1000` keeps the session as any other refresh failure does | As for `7202`/`7203` above: `.sessionExpired` with the method's operation when an operation triggered the refresh; the session ends, its signing key is removed, and session change observers receive `.expired` once | Authenticate again | Absent | `CredentialExpiryRefreshTests.swift` |
| Every method that signs with the session credential, except `createWallet`, `claimWallet` and wallet import (`authorizeRemoteAccess` reports a last rejection as `.walletOutcomeUnconfirmed`) | WaaS rejects the request's nonce (`PreconditionFailed`, code `7206`, HTTP 412). The SDK sends its own signed requests one at a time per signing credential, so they reach WaaS in nonce order; a rejection means another process (such as an app extension sharing the keychain) signed with the same credential in between | The SDK signs the request again with a fresh nonce and resends it, at most 2 times. WaaS rejects a stale nonce in its credential middleware before any method runs, so a resent `Execute` cannot submit twice. A third rejection surfaces as `.requestFailed`, `status == 412`, `retryable == true`, also for a first `Execute`, because nothing was submitted | Retry the call | Present (`name == "PreconditionFailed"`, `code == "7206"`) | `PublicErrorContractsTests.swift`, `WaasRequestSigningTests.swift`, `TestConcurrentSignedRequestsGoOutOneAtATimeWithoutNonceRejections` |
| `omsWallet.wallet.createWallet`, `claimWallet`, `importWallet`, `importEncryptedWallet`, the wallet a sign-in creates or claims, and `authorizeRemoteAccess` | The request may have reached WaaS and no refusal proves it had no effect: timeout, lost connection, HTTP 5xx, unreadable or unattested answer, or `PreconditionFailed` (`7206`), which can follow a stored wallet | `.walletOutcomeUnconfirmed` (`OMS_WALLET_OUTCOME_UNCONFIRMED`) with the method's operation, the upstream `status`, `retryable == false`, `underlyingError` the original error; creating, claiming and importing are not resent on `7206`. With no connection made (offline, host not found, connection refused) or a WaaS refusal, the ordinary request error instead | Call `listWallets()`, or sign in again if it happened during sign-in, and use the wallet if it is there. For access, call `listAccess()` and revoke the entry you do not recognise before authorizing again | Present when WaaS answered | `WaasV130Tests.swift` |
| Protected wallet methods above | The expiry refresh for a locally expired session fails with a transport or other non-credential error | The refresh's error, normally `.requestFailed` with `retryable == true`; the session is kept | Retry when the wallet API is reachable | Present | `CredentialExpiryRefreshTests.swift` |
| `signTypedData`, `signTronTypedData`, `isValidTypedDataSignature`, `isValidTronTypedDataSignature` | `typedData` holds a `.number` of 2^53 or more (or infinity or NaN), which may have been rounded | `.validationError`; nothing is sent | Pass the integer as a decimal `.string`, `.integer` or `.unsignedInteger`, or the whole typed data as a `.string` of its JSON text | Absent | `SignatureVerificationTests.swift` |
| `isValidMessageSignature`, `isValidTypedDataSignature`, `isValidSolanaMessageSignature`, `isValidTronMessageSignature`, `isValidTronTypedDataSignature` called without `walletAddress` | No active wallet, or the active wallet belongs to another chain family | `.sessionMissing` (or `.sessionExpired`), or `.validationError` | Sign in with a wallet of the method's family, or pass `walletAddress`; with an address no session is required. A locally expired session is first refreshed with `GetCredential`; no other request is made | Absent | `SignatureVerificationTests.swift` |
| `isValidMessageSignature`, `isValidTypedDataSignature`, `isValidSolanaMessageSignature`, `isValidTronMessageSignature`, `isValidTronTypedDataSignature` called with an empty or whitespace-only `walletAddress` | Blank address; it does not fall back to the active wallet | `.validationError` ("walletAddress must not be empty") | Pass a wallet address, or omit `walletAddress` to use the active wallet. No remote request was made | Absent | `SignatureVerificationTests.swift` |
| Wallet signing, transactions, import, and owner access methods | SDK-local validation, wallet-family mismatch (checked against the active wallet's stored type), non-bare contract `method` name, a reserved message, a contract call by the active wallet to itself, or no fee options offered | `.validationError`; `.feeOptionNotSelected` when the selector returns none | Correct parameters, select the required wallet family, or fix local fee selection; do not retry as an upstream outage | Absent | `PublicErrorContractsTests.swift`, `WalletImportTests.swift`, `MockWalletTests.swift`, `TronWalletTests.swift` |
| Wallet auth, selection, creation, import, and `listWallets` methods | Successful WaaS response with an Ethereum wallet address that is not `0x` plus 40 hex digits (any of these methods), an unreadable credential `expiresAt`, or a wallet to activate with an unknown network family or key origin (auth, selection, creation, and import only) | `.invalidResponse` | Treat the payload as unusable; the wallet is not activated | Absent | `ActiveWalletSessionTests.swift` |
| `omsWallet.wallet.importWallet`, `importEncryptedWallet` | Address already imported (WaaS `AddressAlreadyImported`, code `7313`) | `.walletAddressAlreadyImported` (`OMS_WALLET_ADDRESS_ALREADY_IMPORTED`), `status == 409`, `retryable == false`; the active wallet is unchanged | Select the existing wallet or use a different key | Present | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.signInAsGuest` | The saved guest wallet IDs cannot be read from the keychain | `.storageError`, before any request; the guest key and saved IDs are kept | Retry once the keychain can be read | Absent | `WaasV130Tests.swift` |
| `omsWallet.wallet.startEmailAuth`, `completeEmailAuth`, `signInWithOidcIdToken`, `startOIDCRedirectAuth`, `handleOIDCRedirectCallback`, `signInAsGuest`, and the account-linking methods | The `CommitVerifier`, `CompleteAuth`, `LinkAccount` or `LinkAndSwitchAccount` attestation is missing, stale, malformed, untrusted, does not match the request (including its `OMS-Wallet-Signature` header) and response, or uses user data older than `Sequence/2`; under `.council` or `.both`, the `X-Attestation-Endorsement` header is missing, malformed, names no release of the environment, or is not signed by enough trusted third parties | `.attestationVerificationFailed` with the sign-in operation; a failed `CommitVerifier` ends the flow before the SDK submits any code or token, and pending email auth is cleared | Retry only after confirming the SDK's managed PCR0 trust policy and WaaS environment | Absent | `WalletImportTests.swift`, `AttestationEndorsementTests.swift` |
| `listWallets`, `useWallet`, `createWallet`, `claimWallet`, and the wallet a sign-in selects, creates or claims | The `ListWallets`, `UseWallet`, `CreateWallet` or `ClaimWallet` attestation fails as for sign-in | `.attestationVerificationFailed` with the method's operation; the wallet is not listed or selected | Do not trust the answer; retry only after confirming the SDK's managed PCR0 trust policy | Absent | `WaasV130Tests.swift` |
| `omsWallet.wallet.getWalletImportRecipientKey`, `importWallet`, `importEncryptedWallet` | Recipient-key attestation is missing, stale, malformed, untrusted, or does not match the request (including its `OMS-Wallet-Signature` header) and response, or uses user data older than `Sequence/2`; under `.council` or `.both`, the endorsement fails as for sign-in | `.attestationVerificationFailed` with the wallet-import operation | Do not encrypt or submit key material; retry only after confirming the SDK's managed PCR0 trust policy and WaaS environment | Absent | `WalletImportTests.swift`, `AttestationEndorsementTests.swift` |
| `omsWallet.wallet.isValidMessageSignature`, `isValidSolanaMessageSignature`, `isValidTypedDataSignature`, `isValidTronMessageSignature`, `isValidTronTypedDataSignature` | WaaS validation backend failure | `.httpError`, `.requestFailed`, or `.invalidResponse` with the validation operation | Retry based on SDK code/status; log upstream detail | Present | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.sendTransaction`, `sendSolanaTransfer`, `sendTronTransaction`, `callContract`, `callTronContract` | The session or active wallet changed (wallet switch, sign-out, new sign-in) while the transaction was being prepared, its fee option was being selected, or `Execute` was waiting for its turn | `.sessionMissing` ("Active wallet session changed") with the method's operation, no `txnId` | Nothing was submitted; send again with the wallet you mean to use | Absent | `MockWalletTests.swift` |
| `omsWallet.wallet.sendTransaction`, `sendSolanaTransfer`, `sendTronTransaction`, `callContract`, `callTronContract` | Execute request fails after prepare | `.transactionExecutionUnconfirmed`, `operation == .walletExecute`, `retryable == false`, `txnId`, after the SDK sent Execute again with the same `txnId` up to three times (after 1, 2 and 4 seconds). It resends only after no answer, a 5xx, or `TransactionBroadcastFailed` (`7311`), and stops on any other WaaS answer, or when the session or active wallet changed; WaaS runs a `txnId` at most once | Do not blindly resend the write; preserve `txnId` and upstream detail for diagnostics | Present when execute crossed a transport/upstream boundary | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.sendTransaction`, `sendSolanaTransfer`, `sendTronTransaction`, `callContract`, `callTronContract` | The Execute request failed before it was sent: signing it failed (for example, the keychain could not read the key), or it timed out while waiting for its turn or being signed | `.requestFailed` with the method's operation, `retryable == true`, no `txnId` | Nothing reached the wallet API; retry or fix the cause | Present (`WebrpcRequestFailed`) | `SignedRequestDeadlineTests.swift` |
| `omsWallet.wallet.sendTransaction`, `callContract` (EVM only; WaaS never returns `7314` for Solana or Tron) | WaaS answers Execute with `TransactionSimulationFailed` (code `7314`): the relayer refused to dispatch a reverting transaction, so WaaS closed it as failed and never sent it | `.requestFailed` with the method's operation, `status == 400`, `retryable == false`, no `txnId` | Fix the transaction (it would revert); nothing was submitted | Present (`TransactionSimulationFailed`, `7314`) | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.sendTransaction`, `sendSolanaTransfer`, `sendTronTransaction`, `callContract`, `callTronContract` | WaaS refuses the first Execute before submitting anything: `InvalidRequest` (`7200`), `InvalidSignature` (`7201`), `UsageLimitExceeded` (`7205`), `Unauthorized` (`7207`), `TransactionNotFound` (`7308`), `InvalidFeeOption` (`7310`), `GuardRejected` (`7315`) or `GuardUnavailable` (`7316`), which WaaS v1.3.0 returns only before it claims or broadcasts the transaction (`TransactionExpired` stays unconfirmed: it can mean an earlier Execute claimed it). `PreconditionFailed` (`7206`) is covered above; `7202`/`7203` end the session | `.requestFailed` (`.guardRejected` / `.guardUnavailable` for `7315` / `7316`) with the method's operation, the upstream `status`, no `txnId`. A `7207` also starts the background `GetCredential` described above | Nothing was submitted; follow the upstream detail | Present | `PublicErrorContractsTests.swift`, `TronWalletTests.swift` |
| `omsWallet.wallet.sendTransaction`, `sendSolanaTransfer`, `sendTronTransaction`, `callContract`, `callTronContract` | Submitted transaction status polling fails | `.transactionStatusLookupFailed`, `operation == .walletTransactionStatus`, `retryable == true`, `txnId` | Retry status lookup, not the original write | Present when polling crossed a transport/upstream boundary | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.getTransactionStatus` | Direct status lookup backend failure | `.httpError`, `.requestFailed`, or `.invalidResponse` with `operation == .walletGetTransactionStatus` | Retry status lookup or surface backend status to the user | Present | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet` methods that prepare or sign on a wallet with a guard co-signer | The guard refuses the request (`GuardRejected`, `7315`, HTTP 403) or cannot be reached (`GuardUnavailable`, `7316`, HTTP 503) | `.guardRejected` (`retryable == false`) or `.guardUnavailable` (`retryable == true`); a first `Execute` refused this way carries no `txnId`. A resend refused this way stays `.transactionExecutionUnconfirmed` with the `txnId`, since the earlier send may have landed | Nothing was signed or submitted by the refused request. Retry `7316` later; `7315` needs the cause resolved first | Present | `WaasV130Tests.swift` |
| `startEmailLink`, `completeEmailLink`, `linkOidcIdToken`, `startOIDCRedirectLink`, `handleOIDCRedirectLinkCallback`, `unlinkAccount` | The sign-in is more than 10 minutes old (`StepUpRequired`, `7209`) | `.stepUpRequired`, `retryable == false`; the session stays active. A guest is signed in again with its key, and its wallets listed again, when a link starts and right before the upgrade | Nothing was linked or unlinked; sign in again, then retry within 10 minutes. `StepUpRequired` uses up no code attempt | Present | `WaasV130Tests.swift` |
| `completeEmailAuth`, `completeEmailLink` | Emailed code refused | `.codeIncorrect` (`AnswerIncorrect`) or `.codeExpired` (`ChallengeExpired`, `TooManyAttempts`); the pending attempt is kept. `.authCommitmentConsumed` and `.attestationVerificationFailed` end the attempt | Enter the code again, or start the link again | Present | `WaasV130Tests.swift` |
| `omsWallet.wallet.signInAsGuest` | WaaS answers `UseWallet` of the wallet saved for the wallet type with `WalletNotFound` (`7300`) or `AccountNotFound` (`7301`): the wallet is gone, or the guest key no longer owns it | `.guestWalletUnreachable` (`OMS_GUEST_WALLET_UNREACHABLE`), `underlyingError` the `UseWallet` error; no session, and no wallet was created | Sign in with the linked account, or call `deleteGuestAccount()` and sign in as a new guest | Absent (on `underlyingError`) | `WaasV130Tests.swift` |
| `omsWallet.wallet.signInAsGuest` | `UseWallet` of the saved wallet fails any other way (transport failure, timeout, 5xx, another WaaS error) | The request error (`.requestFailed` or `.httpError`, `retryable` as for any request); no session, no wallet created, the guest key and saved wallet IDs stay | Retry `signInAsGuest`; it reaches the same wallet | Present when WaaS answered | `WaasV130Tests.swift` |
| `startEmailLink`, `completeEmailLink`, `linkOidcIdToken`, `startOIDCRedirectLink`, `handleOIDCRedirectLinkCallback`, in a guest session | Binding a wallet the guest owns to the new guest sign-in fails other than with `WalletNotFound` (`7300`) or `AccountNotFound` (`7301`), which leave that wallet out | The request error; `LinkAndSwitchAccount` is not sent, the session stays the guest session, the guest key and saved wallet IDs stay | Retry the link; it covers every wallet the guest owns | Present when WaaS answered | `WaasV130Tests.swift` |
| `startEmailLink`, `linkOidcIdToken`, `startOIDCRedirectLink`, and the sign-in again inside a link completion, in a guest session | WaaS answers `UseWallet` of the active wallet with `WalletNotFound` (`7300`) or `AccountNotFound` (`7301`): the guest key no longer owns it, for example because an account does | `.guestWalletUnreachable`, `underlyingError` the `UseWallet` error; the session stays the guest session | Offer account sign-in first; `deleteGuestAccount()` starts a new guest | Absent (on `underlyingError`) | `WaasV130Tests.swift` |
| `completeEmailLink`, `linkOidcIdToken`, `handleOIDCRedirectLinkCallback` in a guest session | No proven answer to the upgrade: transport failure, timeout, 5xx, `CommitmentConsumed` or failed attestation | The SDK asks WaaS whose key it is and returns normally if the upgrade went through. Otherwise the original error, and the session stays the guest session. After `.attestationVerificationFailed` it asks only when the link is tried again | Retry the link: it finishes an upgrade that went through | Present when WaaS answered | `WaasV130Tests.swift` |
| `completeEmailLink`, `linkOidcIdToken`, `handleOIDCRedirectLinkCallback` in a guest session | The upgrade went through but `UseWallet` of the active wallet fails, after resends for a retryable failure | The request error; the session is the linked account's and observers receive `.signedIn` | Call `useWallet` with the active wallet's ID; do not link again | Present when WaaS answered | `WaasV130Tests.swift` |
| `completeEmailLink`, `handleOIDCRedirectLinkCallback` in an account session | The active wallet is not the one the link was started for | `.sessionMissing` with the method's operation; `LinkAccount` is not sent | Select that wallet again, or start a new link | Absent | `WaasV130Tests.swift` |
| `omsWallet.wallet.revokeAccess` without `sessionId` in a guest session | Revoking the guest key's own binding would lose the guest wallet | `.validationError`; no request is made | Use `signOut()` to keep the guest, or `deleteGuestAccount()` to discard it | Absent | `WaasV130Tests.swift` |
| `omsWallet.wallet.signOut` | The signing key or saved session cannot be removed from the keychain | `.storageError`; the session stays active and still expires on time | Call `signOut()` again | Absent | `MockWalletTests.swift` |
| `sendTronTransaction`, `callTronContract` with `maxBurn` | `maxBurn` is not a positive decimal; WaaS refuses at prepare because the transaction can burn more than the cap (`InvalidRequest`, `7200`, HTTP 400, cause "maxBurn is below what the transaction can burn on chain"); or the quote does not carry `maxBurn`, or carries one above the cap | `.validationError`; `.requestFailed` with `status == 400` for the WaaS refusal; `.invalidResponse` for the quote. Nothing was sent | Raise the cap or retry later | Absent for `.validationError` and `.invalidResponse`; present for the WaaS refusal (`name == "InvalidRequest"`, `code == "7200"`) | `TronWalletTests.swift` |
| `omsWallet.wallet.sendTransaction`, `callContract`, `authorizeRemoteAccess` | A mixed-case EVM recipient, contract, `address` argument, or grant token or `address` parameter constraint value has a wrong EIP-55 checksum | `.validationError` with the method's operation, naming the field (`to`, `contractAddress`, `args[1]`, `grants[0].token`, `grants[0].params[0].value`); no request is made | Copy the address again from its source | Absent | `AddressChecksumTests.swift` |
| `omsWallet.indexer.getBalances`, `getTransactionHistory` | Some networks fail to answer | No error: the call succeeds and lists them in `errors` | Treat their balances or transactions as unknown; retry | Absent | `IndexerTests.swift` |
| `omsWallet.wallet.authorizeRemoteAccess` | The wallet already has the maximum number of active remote sessions (WaaS `SessionCapExceeded`, code `7208`, HTTP 409; 100 sessions per wallet by default) | `.requestFailed`, `operation == .walletAuthorizeRemoteAccess`, `status == 409`, `retryable == false`; the session is kept | Revoke an existing remote session with `revokeAccess(credentialId:sessionId:)`, then authorize again | Present (`name == "SessionCapExceeded"`, `code == "7208"`) | `PublicErrorContractsTests.swift` |
| `omsWallet.wallet.inspectRemoteCredential`, `authorizeRemoteAccess`, `getRemoteAccessSession`, `getRemoteAccessSessionUsage`, access listing and revocation | WaaS owner-access backend failure | `.httpError`, `.requestFailed`, or `.invalidResponse` with access operation | Retry based on SDK code/status; log upstream detail | Present | `PublicErrorContractsTests.swift`, `MockWalletTests.swift` |
| `omsWallet.indexer.getBalances`, `getTransactionHistory`, `getSolanaBalances`, `getTronBalances` | IndexerGateway backend, transport, malformed JSON, or malformed payload | `.httpError`, `.requestFailed`, or `.invalidResponse` with indexer operation | Retry based on SDK code/status; log upstream detail | Present for remote/transport response failures | `PublicErrorContractsTests.swift`, `IndexerTests.swift` (including `TestGetTronBalancesRejectsInvalidResponses` and `TestGetTronBalancesSurfacesGatewayRequestErrors`) |
| `omsWallet.indexer.getBalances`, `getTransactionHistory`, `getSolanaBalances`, `getTronBalances` | IndexerGateway non-JSON HTTP body | `.httpError` with sanitized message | Do not expose raw upstream HTML/text bodies; log normalized detail | Present, sanitized | `PublicErrorContractsTests.swift` |
| `omsWallet.indexer.getBalances`, `getTransactionHistory`, `getSolanaBalances`, `getTronBalances` | The request takes more than 30 seconds in all, including a response that keeps arriving slowly | `.requestFailed`, `retryable == true`, with indexer operation; the request is cancelled | Retry | Present | `IndexerTests.swift` (`TestHttpRequestTimeoutCoversTheWholeCall`) |
| Normalized `OMSWalletError` values | Error field contract | Stable public fields on SDK-produced errors | Branch on `code`; use the remaining fields for recovery and diagnostics | As normalized by the SDK | `PublicErrorContractsTests.swift` |
