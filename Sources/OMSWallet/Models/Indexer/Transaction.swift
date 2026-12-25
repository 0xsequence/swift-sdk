public struct TransactionTransfer: Codable, Sendable {
    public let transferType: String
    public let contractAddress: String
    public let contractType: String
    public let from: String
    public let to: String
    public let tokenIds: [String]?
    public let amounts: [String]
    public let logIndex: Int
    public let amountsUSD: [String]?
    public let pricesUSD: [String]?
    public let contractInfo: TokenContractInfo?
    public let tokenMetadata: [String: TokenMetadata]?

    public init(
        transferType: String,
        contractAddress: String,
        contractType: String,
        from: String,
        to: String,
        tokenIds: [String]? = nil,
        amounts: [String],
        logIndex: Int,
        amountsUSD: [String]? = nil,
        pricesUSD: [String]? = nil,
        contractInfo: TokenContractInfo? = nil,
        tokenMetadata: [String: TokenMetadata]? = nil
    ) {
        self.transferType = transferType
        self.contractAddress = contractAddress
        self.contractType = contractType
        self.from = from
        self.to = to
        self.tokenIds = tokenIds
        self.amounts = amounts
        self.logIndex = logIndex
        self.amountsUSD = amountsUSD
        self.pricesUSD = pricesUSD
        self.contractInfo = contractInfo
        self.tokenMetadata = tokenMetadata
    }
}

public struct Transaction: Codable, Sendable {
    public let txnHash: String
    public let blockNumber: Int64
    public let blockHash: String
    public let chainId: Int64
    public let metaTxnId: String?
    public let transfers: [TransactionTransfer]
    public let timestamp: String

    public init(
        txnHash: String,
        blockNumber: Int64,
        blockHash: String,
        chainId: Int64,
        metaTxnId: String? = nil,
        transfers: [TransactionTransfer] = [],
        timestamp: String
    ) {
        self.txnHash = txnHash
        self.blockNumber = blockNumber
        self.blockHash = blockHash
        self.chainId = chainId
        self.metaTxnId = metaTxnId
        self.transfers = transfers
        self.timestamp = timestamp
    }

    enum CodingKeys: String, CodingKey {
        case txnHash, blockNumber, blockHash, chainId
        case metaTxnId = "metaTxnID"
        case transfers, timestamp
    }
}
