# AGENTS.md

Instructions for coding agents. `CLAUDE.md` imports this file. It holds only what applies across the repo: rules about
one feature belong beside its code, as a comment or a test.

Swift 6 package for OMS Wallet (module `OMSWallet`, iOS 15+ and macOS 12+). It handles credentials and money movement, so
ask before making a public API, security or release trade-off that the request does not settle. Otherwise state the
assumption and carry on.

## Where things are

| Path | What |
|---|---|
| `Sources/OMSWallet/` | The SDK. `Clients/` holds `WalletClient`, split by responsibility, and `IndexerClient`; `Signer/` the Keychain and Secure Enclave signing |
| `Sources/OMSWallet/Generated/waas.gen.swift` | Generated WaaS client |
| `Tests/OMSWalletTests/` | Swift Testing tests |
| `Tests/DeviceTests/` | Tests that need a physical iOS device |
| `Examples/` | Demo apps |
| `docs/`, `API.md` | Error contract and guides; the generated API reference |

## Commands

| Task | Command |
|---|---|
| Matching tests | `swift test --filter <pattern>` |
| All tests | `swift test` |
| Public API baseline and generated-type leaks | `scripts/check-public-api-does-not-expose-generated-waas.sh` |
| Regenerate `API.md` | `scripts/generate-api.sh` |
| Everything CI runs, demo apps and device-test build included (slow) | `scripts/verify.sh` |

Run the smallest check that covers the change, then `swift test`. For demo app changes, build that Xcode project for
an iOS Simulator; `scripts/verify.sh` has the commands. Secure Enclave behaviour can only be tested on a device, so say
so if you couldn't. For docs-only edits, check claims against the source; no build needed.

## Rules

- **Generated client.** Never hand-edit `waas.gen.swift`. It is an unmodified copy of
  `proto/clients/waas.gen.swift` from `0xsequence/waas`; to update it, copy that file at the target commit.
- **Public API.** Never expose generated WaaS types. After an intended change, run `scripts/generate-api.sh` and
  `UPDATE_PUBLIC_API_BASELINE=1 scripts/check-public-api-does-not-expose-generated-waas.sh`. Keep to the existing
  style: `async throws` methods, explicit public models, and `@available` where a surface needs it.
- **If you can't run a generator,** leave its output unchanged and name the command to run. Don't imitate the output by hand: this
  covers `API.md` and the public API baseline.
- **Private keys** are non-extractable. Never add a path that exports one or stores key material with the session.
- **Token amounts** never use floating point. Use `parseUnits` and `formatUnits`.
- **Errors.** `code` and `operation` are public contract. When error behaviour changes, update
  `PublicErrorContractsTests.swift` and `docs/error-contracts.md` together.
- **Regression tests** are required for behaviour changes in auth, signing, sessions, stored data, transactions,
  attestation and unit formatting.
- **Publishable keys** in the demos are public identifiers, not secrets. Never commit signing keys or provisioning
  credentials.

## Conventions

- Commit messages and PR titles follow Conventional Commits.
- Keep the diff to what was asked. Leave unrelated Xcode project changes alone.

## Also update

| When this changes… | Also update… |
|---|---|
| Public API or behaviour | `API.md` and the baseline (both generated), and `README.md` or the matching guide in `docs/` |
| A breaking change | `MIGRATION.md` |
| Swift version or platform targets | `Package.swift`, `ci.yml`, `README.md`. This also raises the React Native SDK's minimum: check `compatibility-tests/expo-min` in `0xPolygon/oms-wallet-react-native-sdk` before releasing |
| Test commands | `TESTING.md` |
