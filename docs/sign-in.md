# Sign-in

OMS Wallet supports email-based OTP, OIDC ID-token auth, OIDC redirect auth, X (OAuth 2.0) redirect auth,
and [guest sign-in](#guest-mode). The SDK requires wallet service v1.3.0 or later.

## Email sign-in

The email flow has two steps:

1. **`startEmailAuth(email:sessionLifetimeSeconds:)`** validates the requested session lifetime and sends a one-time code to the user's inbox.
2. **`completeEmailAuth(code:walletSelection:walletType:)`** verifies the code using the session lifetime chosen when the flow started. In the default `.automatic` mode it selects the first matching wallet, claims a [claimable wallet](#claimable-wallets) of the requested type, or creates one. The active wallet and signer metadata are saved to the device keychain. For session state,
   lifetime, expiry and sign-out, see [Sessions](sessions.md).

```swift
try await omsWallet.wallet.startEmailAuth(email: "user@example.com")

// Present your OTP entry UI.
let result = try await omsWallet.wallet.completeEmailAuth(code: "123456")

if let wallet = result.wallet {
    print(wallet.address)
}
if let activeWallet = omsWallet.wallet.activeWallet,
   let session = omsWallet.wallet.session {
    print(activeWallet.type, activeWallet.address)
    print(session.expiresAt)
    print(session.auth.email ?? "unknown")
} else {
    print("signed out")
}
```

## Manual wallet selection

To opt out of automatic activation and drive wallet selection yourself:

```swift
let result = try await omsWallet.wallet.completeEmailAuth(
    code: "123456",
    walletSelection: .manual
)

if case .walletSelection(let pendingSelection) = result {
    // Show pendingSelection.wallets in your app UI.
    try await pendingSelection.selectWallet(walletId: "wallet-id")
    // or:
    // try await pendingSelection.createAndSelectWallet()
    // or claim a preallocated wallet (see Claimable Wallets below):
    // try await pendingSelection.claimAndSelectWallet(walletId: "claimable-wallet-id")
}
```

`PendingWalletSelection` values are single-use. They become invalid after a
wallet is selected or created, after sign-out, or after another auth completion.
Using an invalidated pending selection throws `OMSWalletError` with
`code == .walletSelectionStale`.

### Claimable wallets

A project can preallocate a receive-only wallet for a user's email address before the user signs
in. Sign-in lists the wallets still waiting to be claimed separately from the user's own wallets:
`CompleteAuthResult.claimableWallets` (also the `claimableWallets` value of `.walletSelected`)
and `PendingWalletSelection.claimableWallets`, which lists the claimable wallets of the pending
`walletType`. Only sign-in reports claimable wallets; `listWallets()` never includes them.

Automatic wallet selection (email OTP, OIDC ID token, and OIDC redirect) picks a wallet of the
requested `walletType` in this order:

1. the first wallet the user owns,
2. otherwise a claimable wallet, which the SDK claims and activates,
3. otherwise a new wallet.

If the claim fails, sign-in fails; the SDK does not create a wallet instead. After automatic
selection, `claimableWallets` lists only the wallets it did not claim.

To claim a wallet yourself during a manual selection, call
`pendingSelection.claimAndSelectWallet(walletId:)`. Like `selectWallet(walletId:)`, it completes
the selection, and it accepts only IDs in that selection's `claimableWallets`; any other ID throws
`.walletSelectionUnavailable` without a request. With an active session, call
`omsWallet.wallet.claimWallet(walletId:)` to switch to the claimed wallet. Claiming grants the
current credential access to the wallet and saves it as the active wallet:

```swift
let result = try await omsWallet.wallet.completeEmailAuth(
    code: "123456",
    walletSelection: .manual
)

if case .walletSelection(let pendingSelection) = result,
   let claimable = pendingSelection.claimableWallets.first {
    try await pendingSelection.claimAndSelectWallet(walletId: claimable.id)
}
```

A wallet that was not preallocated for the user's verified email, or was already claimed, fails
with `.requestFailed`; `upstreamError?.name` is `"AccountNotFound"`.

## OIDC ID token

For native iOS sign-in, prefer an OIDC ID-token flow when the provider SDK can
supply a token. For example, pass a Google Sign-In ID token to OMS with the
issuer and audience used to mint it. An ID token works once: get a fresh one for each sign-in or
link attempt.

```swift
let result = try await omsWallet.wallet.signInWithOidcIdToken(
    idToken: googleIdToken,
    issuer: "https://accounts.google.com",
    audience: "YOUR_WEB_CLIENT_ID"
)

if let wallet = result.wallet {
    print(wallet.address)
}
```

Use `walletSelection: .manual` when the app should present its own wallet
picker. Pass `provider` and `providerLabel` for custom ID-token providers when
those labels should be stored in `omsWallet.wallet.session?.auth`.

## OIDC redirect

For OIDC authorization-code redirect flows, start the redirect, open the
returned URL with your browser UI, then safely handle incoming app links.
Google and Apple use fixed SDK-owned relay provider values:

```swift
let started = try await omsWallet.wallet.startOIDCRedirectAuth(
    provider: OMSRelayOIDCProviders.google,
    omsRelayReturnURI: "yourapp://auth/callback",
    walletSelection: .manual
)

// Open started.authorizationURL.

do {
    let result = try await omsWallet.wallet.handleOIDCRedirectCallback(
        callbackURLString
    )
    switch result {
    case .completed(.walletSelected(let wallet, let wallets, let claimableWallets, let credential)):
        print(wallet.address, wallets.count, claimableWallets.count, credential.credentialId)
    case .completed(.walletSelection(let pendingSelection)):
        // Show pendingSelection.wallets in your app UI.
        try await pendingSelection.selectWallet(walletId: "wallet-id")
    case .notOIDCRedirectCallback, .noPendingAuth:
        break
    }
} catch let error as OMSWalletError {
    print(error.code, error.localizedDescription)
}
```

`OMSRelayOIDCProviders.google` uses the fixed SDK default Google client ID, `openid email
profile` scopes, Google offline/consent authorization parameters, and PKCE
auth-code mode. `OMSRelayOIDCProviders.apple` uses the fixed SDK default Apple Services ID,
`openid email` scopes, `response_mode=form_post`, and PKCE auth-code mode. These
values contain no caller-editable client ID or provider configuration.
`startOIDCRedirectAuth(provider:omsRelayReturnURI:...)` derives the OMS relay URL
from the publishable-key environment and stores `omsRelayReturnURI` in the OAuth
state so the relay can return to your app callback. Apple `form_post` works
through that relay before returning to your app callback.

To use Google or Apple without the SDK relay, configure that provider as a custom
`CustomOIDCProviderConfiguration` with `providerRedirectURI`; custom providers do
not accept `omsRelayReturnURI`.

| Flow | Provider config | App return URL | Provider OAuth callback |
|---|---|---|---|
| SDK default Google/Apple | `OMSRelayOIDCProviders.google` / `.apple` | `omsRelayReturnURI` | OMS relay callback derived from the wallet API base URL as `/auth/waas/callback/{google|apple}` |
| Custom OIDC provider | `CustomOIDCProviderConfiguration` | `providerRedirectURI` | `providerRedirectURI` |
| Google/Apple without SDK relay | Custom configuration for Google or Apple | `providerRedirectURI` | `providerRedirectURI` |

For custom providers, create `CustomOIDCProviderConfiguration` with a required
`providerRedirectURI` and call `startOIDCRedirectAuth(provider:...)`. The SDK
sends `providerRedirectURI` as OAuth `redirect_uri`
and expects the callback URL to match that same URI.

```swift
let acmeProvider = CustomOIDCProviderConfiguration(
    issuer: "https://login.acme.example",
    clientID: "acme-client-id",
    authorizationURL: "https://login.acme.example/oauth/authorize",
    providerRedirectURI: "yourapp://auth/callback",
    provider: "acme",
    providerLabel: "Acme",
    scopes: ["openid", "email"]
)

let started = try await omsWallet.wallet.startOIDCRedirectAuth(provider: acmeProvider)
```

Pass `walletSelection` or `sessionLifetimeSeconds` to `startOIDCRedirectAuth`
to store completion preferences with the pending redirect state. Values passed
to `handleOIDCRedirectCallback` override pending values; otherwise the SDK uses
automatic wallet selection and `WalletClient.defaultSessionLifetimeSeconds`
(180 days, the maximum). Custom session
lifetime values must be from 1 through 15,552,000 seconds (180 days). Provider
configs can use `.authCode` to omit PKCE parameters or `.authCodePKCE` for PKCE.
Providers with omitted or empty `scopes` omit the OAuth `scope` authorization
parameter.

The SDK demo app in `Examples/sdk-demo` ([controls](../Examples/sdk-demo/README.md)) includes separate buttons for Google
ID-token auth and Google redirect auth. The ID-token button uses
GoogleSignIn-iOS to mint an ID token for the configured web client ID, then
passes that token to `signInWithOidcIdToken`. To run that path, configure a
Google iOS OAuth client for the demo bundle ID
`technology.polygon.omswallet.demo`, add its reversed client ID as an app URL
scheme, and set `GIDServerClientID` to the web client ID that OMS accepts as the
ID-token audience.

On iOS, prefer `signInWithOidcIdToken` over defining a custom Google or Apple
redirect configuration when the native provider SDK can supply an ID token.
Use custom redirect auth for caller-owned or browser-only provider flows.

## Sign in with X

`CustomOIDCProviderConfiguration.x(clientID:providerRedirectURI:)` configures it: register
`providerRedirectURI` as your X app's callback URL and configure the app's client ID and secret for
your project. X expires the authorization code 30 seconds after the redirect, so pass the callback
to `handleOIDCRedirectCallback` as soon as it arrives. The session auth is
`.oauth2(OMSWalletOAuth2SessionAuth)`; X reports an email only for accounts with a confirmed one.

```swift
let started = try await omsWallet.wallet.startOIDCRedirectAuth(
    provider: .x(clientID: "your-x-client-id", providerRedirectURI: "myapp://auth/x")
)
```

## Guest mode

`signInAsGuest(walletType:)` signs in without an account, with a key kept on the device. The first
guest sign-in creates the guest wallet; later sign-ins with the same key reach the same wallet. The
guest key and wallet IDs survive `signOut()` of a guest session, and the session signs in again with
the key in the background when its credential ends. If that sign-in fails, for example while
offline, the session expires like any other and the key stays.

```swift
let guest = try await omsWallet.wallet.signInAsGuest()
print(guest.wallet.address, omsWallet.wallet.session?.auth.isGuest == true)

// Later: discard the guest key and wallet IDs.
try omsWallet.wallet.deleteGuestAccount()
```

Linking an account while signed in as a guest upgrades the guest: the account takes over every
wallet the guest owns (including wallets the guest created or imported) and becomes the session's
identity. Creating, claiming or importing a wallet waits while a link is under way. If any of those wallets cannot be reached for a reason other than the wallet service answering
that it is gone or no longer the guest's (7300, 7301), the link is not sent: the call throws the request
error, and the guest session, key and wallet IDs stay, so retry the link. If the connection drops
while the upgrade completes, the SDK checks whether it went through and finishes it, or does so when
the link is tried again. If only selecting the wallet fails, the link call throws but the session is
already the account's: call `useWallet` with the active wallet's ID. After an upgrade on this
device, the guest's saved wallet IDs are deleted and the key goes when the upgraded session ends;
the next `signInAsGuest` starts a new guest.

A guest cannot revoke its own access (`revokeAccess(credentialId:)` without a `sessionId` throws
`.validationError`), since that would lose the guest wallet. When the wallet service answers that the guest wallet
saved on the device is gone or no longer owned by the guest key (7300 or 7301), `signInAsGuest`, and
linking from a guest session, throw `.guestWalletUnreachable`. An account may own that wallet
already, so offer account sign-in first; `deleteGuestAccount()` starts a new guest. The SDK never
creates a replacement wallet. Any other failure reaching that wallet throws its request error and
keeps the key and wallet IDs; retry the call.

## Link accounts

Link another email or OIDC/X identity to the active wallet. Every linked identity has full owner
rights on the wallet. Linking needs a sign-in less than 10 minutes old; otherwise the wallet service answers
`.stepUpRequired`: sign in again, then link (a guest signs in again by itself). Finish a link with
the wallet it was started for active, or the call throws `.sessionMissing`.

```swift
try await omsWallet.wallet.startEmailLink(email: "second@example.com")
try await omsWallet.wallet.completeEmailLink(code: "123456")

try await omsWallet.wallet.linkOidcIdToken(idToken: idToken, issuer: issuer, audience: audience)

let link = try await omsWallet.wallet.startOIDCRedirectLink(
    provider: .x(clientID: "your-x-client-id", providerRedirectURI: "myapp://auth/x")
)
// Open link.authorizationURL; on the callback:
let linked = try await omsWallet.wallet.handleOIDCRedirectLinkCallback(callbackURL)

let accounts = try await omsWallet.wallet.listAccounts()
if let other = accounts.first(where: { !$0.isCaller }) {
    try await omsWallet.wallet.unlinkAccount(identity: other.identity)
}
```

`handleOIDCRedirectCallback` ignores a link redirect, and `handleOIDCRedirectLinkCallback` returns
`false` for any URL that is not the pending link's callback. The signed-in identity cannot unlink
itself, and a guest cannot unlink anyone; sign-ins of an unlinked identity already under way keep
their access until they end.
