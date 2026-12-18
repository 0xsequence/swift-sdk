# OMS Wallet SDK demo

SwiftUI demo app for the `OMSWallet` package. Open `oms-wallet-demo.xcodeproj` and run the
`oms-wallet-demo` scheme on an iOS Simulator or device. The app uses the sandbox publishable key in
`ContentView.swift`; Google and Apple redirects return to `omsclientswiftdemo://auth/callback`.

## Sign in

The sign-in screen offers email (one-time code), Google ID token, Google redirect, Apple, and
**Continue as guest** (`signInAsGuest`). A guest signs in with a key kept on the device; signing
out and in as a guest again reaches the same wallet.

## Accounts tab

Every wallet screen (Ethereum, Solana, Tron) has an **Accounts** tab for the active wallet:

| Control | SDK call | Notes |
|---|---|---|
| Linked accounts list, refresh button | `listAccounts()` | The signed-in identity is marked **You**. |
| **Unlink** on a row | `unlinkAccount(identity:)` | Shown for every account except the signed-in one. Hidden for guests, who cannot unlink. |
| **Send code**, then **Link email** | `startEmailLink(email:)`, `completeEmailLink(code:)` | For a guest the panel reads **Upgrade with email**: the email takes over every wallet the guest owns and becomes the session's identity. |
| **Link Google account** / **Upgrade with Google** | `startOIDCRedirectLink(provider:omsRelayReturnURI:)`, `handleOIDCRedirectLinkCallback(_:)` | Opens the Google redirect; the app's URL handler passes the callback to the link handler when it is not a sign-in callback. |
| **Delete guest account** | `deleteGuestAccount()` | Shown only for a guest; asks for confirmation, then signs out and deletes the guest key. |

Linking needs a sign-in less than 10 minutes old. When WaaS refuses with `stepUpRequired`, the tab
shows "Linking needs a sign-in less than 10 minutes old. Sign out, sign in again, then link."
instead of the error window. A guest signs in again by itself, so a guest link does not hit this.
