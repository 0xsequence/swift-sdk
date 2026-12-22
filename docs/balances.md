# Balances and networks

## Token balances

```swift
guard let activeWallet = omsWallet.wallet.activeWallet, activeWallet.type == .ethereum else { return }
let walletAddress = activeWallet.address

let result = try await omsWallet.indexer.getBalances(
    GetBalancesParams(
        walletAddress: walletAddress,
        networks: [.polygon, .base, .arbitrum],
        includeMetadata: true,
        page: TokenBalancesPageRequest(page: 0, pageSize: 100)
    )
)

for balance in result.balances {
    print(balance.contractAddress, balance.balance)
    print(balance.contractInfo?.symbol ?? "", balance.contractInfo?.decimals ?? 0)
}
for error in result.errors {
    print(error.chainId, error.reason)
}
```

`getBalances` and `getTransactionHistory` still succeed when a network fails to answer, and list it
in `errors`. The balances or transactions of such a network are missing from the result, not zero.

Query native SOL and fungible token balances through the Solana indexer gateway:

```swift
let result = try await omsWallet.indexer.getSolanaBalances(
    GetSolanaBalancesParams(
        walletAddress: "solana-wallet-address",
        networks: [.mainnet, .devnet]
    )
)
for balance in result.balances {
    print(balance)
}
```

```swift
let nativeBalances = try await omsWallet.indexer.getBalances(
    GetBalancesParams(
        walletAddress: walletAddress,
        networks: [.polygon, .base, .arbitrum],
        includeMetadata: false
    )
)

let balance = nativeBalances.nativeBalances.first { $0.chainId == Int64(Network.polygon.id) }
print(balance?.balance ?? "0")
```

## Transaction history

```swift
guard let activeWallet = omsWallet.wallet.activeWallet, activeWallet.type == .ethereum else { return }
let walletAddress = activeWallet.address

let history = try await omsWallet.indexer.getTransactionHistory(
    GetTransactionHistoryParams(
        walletAddress: walletAddress,
        networks: [.amoy],
        includeMetadata: true
    )
)

for transaction in history.transactions {
    print(transaction.txnHash, transaction.timestamp)
}
```

## Tron balances

Use `getTronBalances` for TRX and TRC-20 balances. Omit `networks` to query both Tron Mainnet and
Nile, or pass either network explicitly. Results have the same structure as `getSolanaBalances`:
precision-safe raw and formatted balance strings, with TRC-20 entries identified by
`tokenStandard` and `contractAddress` where Solana token entries use `tokenProgram` and
`mintAddress`. `TronBalance` and `SolanaBalance` expose the fields shared by both cases (`network`,
`accountAddress`, `symbol`, `decimals`, `balance`, `formattedBalance`, and so on) directly, so you
only need to switch for the token-specific fields. Pass `contractAddresses` or `excludedContractAddresses` to filter tokens.
Individual network failures are reported in `errors` without discarding balances returned by the
other requested network.

```swift
let balances = try await omsWallet.indexer.getTronBalances(
    GetTronBalancesParams(walletAddress: created.wallet.address, networks: [.nile])
)

for balance in balances.balances {
    switch balance {
    case .native(let trx):
        print(trx.network, trx.symbol, trx.formattedBalance)
    case .fungibleToken(let token):
        print(token.network, token.contractAddress, token.symbol, token.formattedBalance)
    }
}
```

## Supported networks

Use `Network.supportedNetworks`, `Network.findById(_:)`, and
`Network.findByName(_:)` to bind numeric chain IDs and network names to SDK
networks. `findByName(_:)` matches the indexer value in the table below, ignoring case and
surrounding whitespace.

```swift
let networks = Network.supportedNetworks
let polygon = Network.findById(137)
let amoy = Network.findById(80002)
let base = Network.findByName("base")
let katana = Network.findByName("katana")
```

| Chain ID | Network | Swift case | Indexer value | Native token |
|---|---|---|---|---|
| `1` | Ethereum | `.mainnet` | `mainnet` | `ETH` |
| `11155111` | Sepolia | `.sepolia` | `sepolia` | `ETH` |
| `137` | Polygon | `.polygon` | `polygon` | `POL` |
| `80002` | Polygon Amoy | `.amoy` | `amoy` | `POL` |
| `42161` | Arbitrum | `.arbitrum` | `arbitrum` | `ETH` |
| `421614` | Arbitrum Sepolia | `.arbitrumSepolia` | `arbitrum-sepolia` | `ETH` |
| `10` | Optimism | `.optimism` | `optimism` | `ETH` |
| `11155420` | Optimism Sepolia | `.optimismSepolia` | `optimism-sepolia` | `ETH` |
| `8453` | Base | `.base` | `base` | `ETH` |
| `84532` | Base Sepolia | `.baseSepolia` | `base-sepolia` | `ETH` |
| `56` | BSC | `.bsc` | `bsc` | `BNB` |
| `97` | BSC Testnet | `.bscTestnet` | `bsc-testnet` | `BNB` |
| `42170` | Arbitrum Nova | `.arbitrumNova` | `arbitrum-nova` | `ETH` |
| `43114` | Avalanche | `.avalanche` | `avalanche` | `AVAX` |
| `43113` | Avalanche Testnet | `.avalancheTestnet` | `avalanche-testnet` | `AVAX` |
| `747474` | Katana | `.katana` | `katana` | `ETH` |

Solana uses the separate `SolanaNetwork` type, not `Network`:

| Swift case | Raw value |
|---|---|
| `SolanaNetwork.devnet` | `solana:devnet` |
| `SolanaNetwork.mainnet` | `solana:mainnet` |

`SolanaNetwork.mainnet` is distinct from `Network.mainnet`, which is Ethereum mainnet.

Tron uses the separate `TronNetwork` type:

| Swift case | Raw value |
|---|---|
| `TronNetwork.mainnet` | `tron:mainnet` |
| `TronNetwork.nile` | `tron:nile` |
