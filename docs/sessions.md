# Sessions

## The client

`OMSWallet` is the root object for the SDK. Create a single instance at app startup and keep it alive for the session. It constructs the SDK sub-clients and restores any saved secure session automatically (see [Restore and sign out](#restore-and-sign-out)).

Creating `OMSWallet` again for the same project and environment returns the same `wallet` and `indexer`: one session, active wallet, expiry timer, and set of session change observers per project in the process, so a second instance (for example from a recreated SwiftUI view) cannot drift from the first or restore the session twice. A publishable key with another key ID for the same project, such as a rotated key, keeps the session and is sent with later requests. A key for another project or environment is a separate session.

Wallet API requests are sent one at a time per signing credential, in the order they are made. The wallet API only accepts a request whose nonce is above the last one it accepted for that credential, so concurrent calls would otherwise be rejected when they arrive out of order. Each signed call waits for the earlier ones of its credential, within its 30-second deadline, which also covers signing and the response: the call returns by then even if signing has not finished, and a request whose signing finishes later is never sent; a new sign-in's requests use a new key and do not wait for the previous credential's. A request still waiting when its session ends is not sent: the call throws `sessionExpired` or `sessionMissing`.

`OMSWallet` is the only public composition root. Access `WalletClient` and
`IndexerClient` through `omsWallet.wallet` and `omsWallet.indexer`; their
initialization and endpoint environment are SDK-managed.

| Property | Type | Description |
|---|---|---|
| `wallet` | `WalletClient` | Authentication, session, signing, access management, and transaction helpers. |
| `indexer` | `IndexerClient` | Token balance and on-chain query helpers. |

## Session state

`activeWallet` is a `Wallet`, the same type `listWallets()` returns, or `nil` when signed out.
`session` holds the expiry and auth metadata and is non-`nil` exactly when `activeWallet` is. Its
`expiresAt` is the current expiry as an ISO-8601 timestamp from the wallet API: the wallet service extends
it with use up to the requested session lifetime, and the SDK refreshes it.

## Lifetime and expiry

Pass `sessionLifetimeSeconds` to `startEmailAuth` when you need a shorter email
session (a hard limit). The default is `WalletClient.defaultSessionLifetimeSeconds` (180 days, the maximum), and
custom values must be from 1 through `WalletClient.maxSessionLifetimeSeconds` (15,552,000 seconds,
180 days). The SDK validates the value before sending
the one-time code. The lifetime is a ceiling: the wallet API ends an idle session sooner and extends
the expiry while the session is used.

The SDK refreshes `session.expiresAt` from the wallet API after restoring a session and, while the
session is in use, after a successful wallet call when the last refresh is at least six hours old
(so at most once every six hours). An idle session ends about 10 days after its last use, and never
after the requested lifetime. When the local expiry passes, the SDK ends a session whose lifetime
has run out without asking the wallet API; otherwise it reads the current expiry, and a session the
wallet service has extended continues. A restored session whose stored expiry has passed is handled the same
way: unless its lifetime has run out, it is restored and the read after the restore decides whether
it continues. The read counts as use, so on iOS it runs once the app is active (right away when it
already is): a background launch does not extend an idle session. When a read
cannot reach the wallet API, the SDK keeps the session and retries the read while the app is active,
at most 15 minutes apart, until it succeeds. With an accurate device clock and an app running in the
foreground, an ended session is noticed at its expiry; the timer cannot fire while the app is
suspended, and a wallet call on a locally expired session always checks with the wallet API first
(or, once the lifetime has run out, ends the session without a request). When the wallet API rejects a request signed
with the session's credential because that credential expired or is gone (`KeyExpired` 7203
or `KeyNotFound` 7202), or answers the SDK's expiry check with `Unauthorized` (7207, the credential
was revoked), the SDK ends the session exactly as on local expiry: it notifies session-expired
observers with `.expired` once and throws `.sessionExpired`. A wallet call that the wallet service answers with `Unauthorized`
(7207) itself fails with `.requestFailed`; the SDK then checks the credential with `GetCredential`
in the background, which ends the session as above only if the credential was revoked. If the device is offline when the expiry passes, the session is kept and
rechecked later; operations meanwhile throw the network error. A [guest session](sign-in.md#guest-mode)
signs in again with its device key instead, and ends this way only if that sign-in fails. Refresh requests never overlap your own wallet calls, so request
nonces stay in order; a request the wallet API rejects for a stale nonce (`PreconditionFailed`
7206) is signed again with a fresh nonce and resent, at most twice. `createWallet`, `claimWallet` and
wallet import are not resent: they throw `.walletOutcomeUnconfirmed`, as they and
`authorizeRemoteAccess` do whenever a request may have reached the wallet service without a
definite answer.

## Keep your UI in sync

`addSessionChangeObserver` calls your observer on the main actor after every change of
`activeWallet` or `session`: a sign-in, a restore after unlock, a wallet switch, an expiry update,
a sign-out, or an expiry. Add the observer first, then read `activeWallet` and `session`, so no
change is missed. Observers run shortly after the change, never during the call that made it, so
`activeWallet` and `session` are always the current state. Keep the observation: delivery stops
when it is cancelled or released.

```swift
@MainActor @Observable
final class SessionStore {
    private(set) var wallet: Wallet?
    private(set) var session: OMSWalletSession?
    private(set) var expired: OMSWalletExpiredSession?
    private var observation: OMSWalletSessionChangeObservation?

    init(wallet client: WalletClient) {
        observation = client.addSessionChangeObserver { [weak self] change in
            self?.apply(change)
        }
        wallet = client.activeWallet
        session = client.session
    }

    private func apply(_ change: OMSWalletSessionChangeEvent) {
        wallet = change.activeWallet
        session = change.session
        if case .expired(let expiredSession) = change {
            // Prefill reauthentication. `wallet` is nil when it expired during a pending manual
            // wallet selection.
            expired = expiredSession
        } else if change.activeWallet != nil {
            expired = nil
        }
    }
}
```

| Change | Meaning |
| --- | --- |
| `.signedIn` | A sign-in made a wallet active |
| `.restored` | A saved session became active after the client was created, for example once the device was unlocked after a launch while it was locked; treat it like `.signedIn`, without a welcome |
| `.walletChanged` | Another wallet of the same sign-in became active |
| `.expiryUpdated` | `session.expiresAt` moved; safe to ignore unless you show it |
| `.signedOut` | There is no session any more and it did not expire: `signOut()`, a new sign-in started while signed in, or another process sharing the keychain signing in. Not necessarily the user's choice; don't navigate away from a sign-in in progress |
| `.expired` | The session expired, or the wallet API no longer accepts it |

An observer added while signed out first receives the last `.expired` change, if a session expired
since the last sign-in or sign-out, for example while the app was not running. Each new observer
receives it, so keep one app-level store.

Sharing a session between an app and its app extensions is not supported. A sign-in or sign-out in
another process sharing the keychain is noticed at this process's next wallet call, which reports
`.signedOut` (or `.expired` when that session's own expiry ended it). A sign-out keeps a guest's
key, so a guest session notices it only at its next wallet switch or expiry update.

Prefer streams? Wrap the observer:

```swift
extension WalletClient {
    var sessionChanges: AsyncStream<OMSWalletSessionChangeEvent> {
        AsyncStream { continuation in
            let observation = addSessionChangeObserver { continuation.yield($0) }
            continuation.onTermination = { _ in observation.cancel() }
        }
    }
}
```

## Restore and sign out

Only completed wallet session metadata is restored automatically, including the active wallet (ID, type, address, reference, and key origin), expiry, and auth metadata such as email or OIDC issuer/provider details when available. The SDK checks the cached session expiry before restoring a session, then asks the wallet API for the current expiry in the background. When the app launches in the background while the device is locked, the keychain cannot be read yet; the SDK restores the session once the device is unlocked (or when the app next reads `activeWallet` or `session`) instead of treating it as signed out. A session whose cached expiry has passed may still be active on the wallet API (requests after the last expiry read can extend it there), so it is restored and that read decides, unless its requested lifetime has run out: then it is not activated (the wallet API is not asked). Invalid session metadata is cleared; expired session metadata remains in storage as a reauth hint until `signOut()` or a new auth flow clears or replaces it.

To end the session:

```swift
try omsWallet.wallet.signOut()
```
