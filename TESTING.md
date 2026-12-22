# TESTING.md

How testing works in this repo. `AGENTS.md` points here so agents know how to verify changes.

## Frameworks & tools

- **Swift Testing** — the native Swift testing framework (`import Testing`). Uses `@Test` for test
  functions and `#expect` for assertions.
- No external test dependencies; tests are part of the `"OMSWalletTests"` target in `Package.swift`.

## Unit tests

- **Scope:** Tests for individual SDK components with mocked transport, Keychain, and indexer
  dependencies. No live network calls or real Keychain access.
- **Location:** `Tests/OMSWalletTests/`
- **Run:** `swift test`

Test files are organized one per area, for example `MockWalletTests.swift` for wallet auth and
session logic and `PublicErrorContractsTests.swift` for public error contracts.

`FakeWaas.swift` is an in-memory WaaS that enforces the server rules the SDK depends on (email
answer hashing, device sign-in, wallet ownership and bindings, link and unlink rules, step-up,
expired and revoked credentials). Prefer it, through `makeFakeWaasClient()` (defined in
`WaasV130Tests.swift`), for flows that span several requests, and assert outcomes rather than
request transcripts; `WaasV130Tests.swift` uses it for guest mode and linked accounts. `MockWaasTransport` with queued responses remains the tool
for single-request and error-shape tests.

## Device tests

- **Scope:** Behavior that needs a physical iOS device, such as Secure Enclave session keys (they
  sign, and the private key cannot be exported, right after creation and after a reload). The
  package's tests are tool-hosted, which Xcode cannot run on a device, so these live in an Xcode
  project with a small host app that links the local package.
- **Location:** `Tests/DeviceTests/` (`OMSWalletDeviceTests.xcodeproj`)
- **Run:** on an unlocked device, with a development team that can sign for it:

  ```bash
  xcodebuild test -project Tests/DeviceTests/OMSWalletDeviceTests.xcodeproj \
    -scheme OMSWalletDeviceTests -destination 'platform=iOS,id=<device UDID>' \
    -allowProvisioningUpdates DEVELOPMENT_TEAM=<team ID>
  ```

  In the Simulator they only check that software keys are used. `scripts/verify.sh` builds them.
  The project targets iOS 17, which Swift Testing needs; the SDK itself still supports iOS 15.

## Public error contract tests

`PublicErrorContractsTests.swift` is the centralized owner for app-facing SDK
error behavior. It serializes `OMSWalletError` into stable public fields:
`code`, `operation`, `message`, `status`, nullable `retryable`, `txnId`, and
`upstreamError`.

When a public SDK method gains, removes, or intentionally changes error
behavior, update the test, [docs/error-contracts.md](docs/error-contracts.md),
the generated `API.md` (`scripts/generate-api.sh`), and user-facing examples in
`README.md` and `docs/` together. Keep the tests representative by covering each
backend/transport/local failure family through real public methods rather than duplicating the same assertion for every method.

## Integration tests

There is currently no separate integration test suite. All tests in `Tests/OMSWalletTests/` are
unit-style with mocked dependencies. If integration tests (live network, real Keychain) are added,
place them in `Tests/OMSWalletIntegrationTests/` and document prerequisites here.

## Conventions

- Test function names use the `Test...` style matching existing tests (e.g. `TestWalletCompleteEmailAuthUsesSessionLifetimeFromStart`).
- Every bugfix should include a regression test that reproduces the failure before the fix.
- Fixtures must be deterministic — no timestamps, random data, or live service calls.
- Use mocked transport, Keychain, and indexer stubs rather than live services to keep the suite
  fast and reliable in CI.
- Split tests into separate files by category (e.g. authentication, indexer, signing).

## Execution summary

| Goal | Command |
|---|---|
| Run all tests | `swift test` |
| Build without running tests | `swift build` |
| Check public API baseline, compile probes, and generated-type boundaries | `scripts/check-public-api-does-not-expose-generated-waas.sh` |
| Run tests matching a filter | `swift test --filter <TestNamePattern>` |
| Verbose output | `swift test --verbose` |
| Build SDK demo app | `xcodebuild -project Examples/sdk-demo/oms-wallet-demo.xcodeproj -scheme oms-wallet-demo -destination "generic/platform=iOS Simulator" build` |
| Build Trails Actions demo app | `xcodebuild -project Examples/trails-actions/trails-actions.xcodeproj -scheme trails-actions -destination "generic/platform=iOS Simulator" build` |

When an intentional public API change has been reviewed, regenerate the checked-in
symbol/interface baseline with
`UPDATE_PUBLIC_API_BASELINE=1 scripts/check-public-api-does-not-expose-generated-waas.sh`.
