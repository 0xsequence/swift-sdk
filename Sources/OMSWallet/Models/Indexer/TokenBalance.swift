public struct NativeTokenBalance: Codable, Sendable {
    public let contractType: String = "NATIVE"
    public let accountAddress: String
    public let name: String
    public let symbol: String
    public let balance: String
    public let chainId: Int64
    public let balanceUSD: String?
    public let priceUSD: String?
    public let priceUpdatedAt: String?

    public init(
        accountAddress: String,
        name: String,
        symbol: String,
        balance: String,
        chainId: Int64,
        balanceUSD: String? = nil,
        priceUSD: String? = nil,
        priceUpdatedAt: String? = nil
    ) {
        self.accountAddress = accountAddress
        self.name = name
        self.symbol = symbol
        self.balance = balance
        self.chainId = chainId
        self.balanceUSD = balanceUSD
        self.priceUSD = priceUSD
        self.priceUpdatedAt = priceUpdatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case accountAddress, name, symbol, balance, chainId, balanceUSD, priceUSD, priceUpdatedAt
    }
}

public struct ContractTokenBalance: Codable, Sendable {
    public let contractType: String
    public let contractAddress: String
    public let accountAddress: String
    public let tokenId: String
    public let balance: String
    public let blockHash: String
    public let blockNumber: Int64
    public let chainId: Int64
    public let balanceUSD: String?
    public let priceUSD: String?
    public let priceUpdatedAt: String?
    public let uniqueCollectibles: String?
    public let isSummary: Bool?
    public let contractInfo: TokenContractInfo?
    public let tokenMetadata: TokenMetadata?

    public init(
        contractType: String,
        contractAddress: String,
        accountAddress: String,
        tokenId: String,
        balance: String,
        blockHash: String,
        blockNumber: Int64,
        chainId: Int64,
        balanceUSD: String? = nil,
        priceUSD: String? = nil,
        priceUpdatedAt: String? = nil,
        uniqueCollectibles: String? = nil,
        isSummary: Bool? = nil,
        contractInfo: TokenContractInfo? = nil,
        tokenMetadata: TokenMetadata? = nil
    ) {
        self.contractType = contractType
        self.contractAddress = contractAddress
        self.accountAddress = accountAddress
        self.tokenId = tokenId
        self.balance = balance
        self.blockHash = blockHash
        self.blockNumber = blockNumber
        self.chainId = chainId
        self.balanceUSD = balanceUSD
        self.priceUSD = priceUSD
        self.priceUpdatedAt = priceUpdatedAt
        self.uniqueCollectibles = uniqueCollectibles
        self.isSummary = isSummary
        self.contractInfo = contractInfo
        self.tokenMetadata = tokenMetadata
    }

    private enum CodingKeys: String, CodingKey {
        case contractType, contractAddress, accountAddress
        case tokenId = "tokenID"
        case balance, balanceUSD, priceUSD, priceUpdatedAt, blockHash, blockNumber, chainId
        case uniqueCollectibles, isSummary, contractInfo, tokenMetadata
    }
}

public enum TokenBalance: Sendable {
    case native(NativeTokenBalance)
    case contract(ContractTokenBalance)

    public var contractType: String {
        switch self {
        case .native(let balance): balance.contractType
        case .contract(let balance): balance.contractType
        }
    }

    public var accountAddress: String {
        switch self {
        case .native(let balance): balance.accountAddress
        case .contract(let balance): balance.accountAddress
        }
    }

    public var balance: String {
        switch self {
        case .native(let balance): balance.balance
        case .contract(let balance): balance.balance
        }
    }

    public var chainId: Int64 {
        switch self {
        case .native(let balance): balance.chainId
        case .contract(let balance): balance.chainId
        }
    }

    public var balanceUSD: String? {
        switch self {
        case .native(let balance): balance.balanceUSD
        case .contract(let balance): balance.balanceUSD
        }
    }

    public var priceUSD: String? {
        switch self {
        case .native(let balance): balance.priceUSD
        case .contract(let balance): balance.priceUSD
        }
    }

    public var priceUpdatedAt: String? {
        switch self {
        case .native(let balance): balance.priceUpdatedAt
        case .contract(let balance): balance.priceUpdatedAt
        }
    }
}
