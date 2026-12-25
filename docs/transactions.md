# Transactions

A transaction that failed on chain is returned with status `.failed`, not thrown. For errors, see
[Errors](error-contracts.md).

Transactions can move real funds on mainnet. Start on a testnet such as Polygon
Amoy, fund the wallet from a faucet, and use a small value before switching to a
production network.

`sendTransaction` and `callContract` use a prepare/execute flow internally:

1. **Prepare** - the wallet service calculates fee options for the transaction.
2. **Select fee** - the SDK picks the default fee option, or your `FeeOptionSelector` picks one.
3. **Execute** - the transaction is submitted.
4. **Poll** - by default, the SDK polls for about 60 seconds and returns when it sees a terminal status, a transaction hash, or the polling deadline.

By default, the SDK uses the first required fee option, or no fee option when the
transaction is sponsored. Transaction mode defaults to `.relayer`; pass
`.native` when you want native mode.

## First testnet transaction

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.sendTransaction(
    network: .amoy,
    to: "0x1111111111111111111111111111111111111111",
    value: value
)
print("Transaction ID:", txResult.txnId)
print("Transaction status:", txResult.status)
print("Transaction hash:", txResult.txnHash ?? "pending")
print("Status resolution:", txResult.statusResolution)
```

`statusResolution` is `.resolved` when polling observes a terminal status or
transaction hash, `.timedOut` when the polling deadline expires first, and
`.notRequested` when `waitForStatus` is `false`.

## Full parameters

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.sendTransaction(
    network: .amoy,
    request: SendTransactionRequest(
        to: "0x1111111111111111111111111111111111111111",
        value: value,
        data: nil,
        mode: .relayer
    )
)
```

The active wallet cannot call itself: `sendTransaction` with `data` to its own address, and a
contract call or token transfer whose contract is its own address, throw `.validationError` before
any request. A plain transfer to itself is sent.

## Call a smart contract

```swift
let amount = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.callContract(
    network: .amoy,
    contractAddress: "0x3333333333333333333333333333333333333333",
    method: "transfer",
    args: [
        AbiArg(type: "address", value: .string("0x1111111111111111111111111111111111111111")),
        AbiArg(type: "uint256", value: .string(amount)),
    ]
)
```

Pass the bare function name, such as `"transfer"`, not a signature such as
`"transfer(address,uint256)"`. The wallet service builds the signature from the argument types, and
the SDK rejects any other value with `.validationError` before sending a request.

The SDK checks the [EIP-55](https://eips.ethereum.org/EIPS/eip-55) checksum of every EVM address
that receives funds, is called or is granted access: the `sendTransaction` recipient, the
`callContract` `contractAddress` and `address` arguments (also inside arrays, including an array
passed as JSON text, and tuples), and the token, recipient, contract and `address` parameter
constraint values of `authorizeRemoteAccess` grants. A mixed-case address with a wrong
checksum throws `.validationError` before any request. All-lowercase and all-uppercase addresses
carry no checksum and are accepted.

## Status polling

To return immediately after execute without status polling, pass
`waitForStatus: false`. You can then call `getTransactionStatus` with the
returned `txnId`. The immediate response has `statusResolution == .notRequested`.

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.sendTransaction(
    network: .amoy,
    to: "0x1111111111111111111111111111111111111111",
    value: value,
    waitForStatus: false
)

let status = try await omsWallet.wallet.getTransactionStatus(txnId: txResult.txnId)
```

## Store the transaction ID before sending

Every send and contract call takes `onPrepared`. It is awaited with the `txnId` once the wallet
service has prepared the transaction and before anything is submitted. If it throws, nothing is sent
and the call throws `.validationError` with that error as `underlyingError`; `CancellationError`
passes through.

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.sendTransaction(
    network: .amoy,
    to: "0x1111111111111111111111111111111111111111",
    value: value,
    onPrepared: { txnId in
        UserDefaults.standard.set(txnId, forKey: "pendingTransaction")
    }
)
```

## Solana transfers

For a selected Solana wallet, amounts are smallest units (lamports for SOL and base units for SPL
tokens):

```swift
let result = try await omsWallet.wallet.sendSolanaTransfer(
    network: .devnet,
    asset: "SOL",
    to: "solana-recipient-address",
    amount: "1000000"
)
```

## Polling options and fees

To tune polling, pass `statusPolling`:

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.sendTransaction(
    network: .amoy,
    to: "0x1111111111111111111111111111111111111111",
    value: value,
    statusPolling: TransactionStatusPollingOptions(
        timeoutMs: 30_000,
        intervalMs: 1_000
    )
)
```

Provide `selectFeeOption` on `sendTransaction` or `callContract` to choose
from the returned fee options:

```swift
let value = try parseUnits(value: "0.001", decimals: 18)
let txResult = try await omsWallet.wallet.sendTransaction(
    network: .amoy,
    to: "0x1111111111111111111111111111111111111111",
    value: value,
    selectFeeOption: .custom { options in
        if options.isEmpty {
            // Present the sponsored transaction for confirmation here.
            return nil
        }
        guard let selected = options.first else { return nil }
        return selected.selection
    }
)
```

Custom selectors receive `FeeOptionWithBalance` values. For Ethereum fees, `balance`
contains the matching `TokenBalance` when available. For Ethereum, Solana, and Tron fees,
`available` is formatted with the token decimals (`nil` when they are unknown),
`availableRaw` is the raw integer balance, and `decimals` is the token decimal count used for
formatting. This lets
`.firstAvailable` select the first affordable option on any network family. Unsponsored
transactions require the selector to return a fee selection. Sponsored transactions
invoke the selector with an empty array; return `nil` after acknowledging the free fee,
or throw to stop execution. `.firstAvailable` returns `nil` for that empty array and
continues execution as before. An error the selector throws stops the call with
`.validationError`, with that error as `underlyingError`; `CancellationError` passes through.

## Tron transactions

See [Tron wallets](wallets.md#tron-wallets) for wallet creation, address format and supported
networks.

```swift
let recipient = "<recipient T… address>" // Base58Check address that receives the funds

// TRX transfer. Values are in sun (1 TRX = 1,000,000 sun).
let trxTransfer = try await omsWallet.wallet.sendTronTransaction(
    network: .nile,
    to: recipient,
    value: try parseUnits(value: "1", decimals: 6)
)

// TRC-20 transfer. The wallet service ABI-encodes the call; address arguments accept `T…`.
let trc20Transfer = try await omsWallet.wallet.callTronContract(
    network: .nile,
    contractAddress: "TXYZopYRdj2D9XRtbG411XZZ3kM5VkAeBf",
    method: "transfer",
    args: [
        AbiArg(type: "address", value: .string(recipient)),
        AbiArg(type: "uint256", value: .string("1000000")),
    ]
)
```

Omitting `data` from `sendTronTransaction`, or passing an empty string, sends a plain TRX transfer.
Any other `data`, even `"0x"`, makes the transaction a contract call: `"0x"` calls the recipient
contract's payable fallback.

Tron transactions report `.pending` with a `txnHash` until the block is solidified (about a
minute), so status polling returns as soon as the hash is available.

Pass `maxBurn` (sun, decimal) to `sendTronTransaction` or `callTronContract` to cap the TRX the
transaction may burn for energy and bandwidth. The wallet service quotes the worst-case burn within the cap, or
refuses at prepare when the transaction can burn more: the call throws `.requestFailed`
(`OMS_REQUEST_FAILED`, `status == 400`, `upstreamError.code == "7200"`), and nothing
is sent. The SDK also checks the quote: one
that does not carry `maxBurn`, or carries one above the cap, throws `.invalidResponse` and nothing
is sent.

Every Tron account gets a daily free bandwidth allowance (600 points, about two TRX transfers), so
prepared Tron transactions are often sponsored even without a relayer. When the allowance is spent,
the wallet service quotes the TRX to burn as a single native fee option, which a fee selector receives like any
other fee option.

## Unit formatting

Use the top-level helpers to convert between display amounts and base-unit integer strings without floating-point precision loss. Fractional precision beyond `decimals` is rounded to the nearest base unit.

```swift
let usdcRaw = try parseUnits(value: "12.34", decimals: 6)
// "12340000"

let rounded = try parseUnits(value: "1.235", decimals: 2)
// "124"

let usdcDisplay = try formatUnits(value: usdcRaw, decimals: 6)
// "12.34"
```
