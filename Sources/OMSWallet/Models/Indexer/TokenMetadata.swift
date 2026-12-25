public struct TokenMetadata: Codable, Sendable {
    public let chainId: Int64?
    public let contractAddress: String?
    public let tokenId: String
    public let source: String
    public let name: String
    public let description: String?
    public let image: String?
    public let video: String?
    public let audio: String?
    public let properties: [String: JSONValue]?
    public let attributes: [[String: JSONValue]]
    public let imageData: String?
    public let externalUrl: String?
    public let backgroundColor: String?
    public let animationUrl: String?
    public let decimals: Int?
    public let updatedAt: String?
    public let assets: [TokenMetadataAsset]?
    public let status: String
    public let queuedAt: String?
    public let lastFetched: String?

    public init(
        chainId: Int64? = nil,
        contractAddress: String? = nil,
        tokenId: String,
        source: String,
        name: String,
        description: String? = nil,
        image: String? = nil,
        video: String? = nil,
        audio: String? = nil,
        properties: [String: JSONValue]? = nil,
        attributes: [[String: JSONValue]],
        imageData: String? = nil,
        externalUrl: String? = nil,
        backgroundColor: String? = nil,
        animationUrl: String? = nil,
        decimals: Int? = nil,
        updatedAt: String? = nil,
        assets: [TokenMetadataAsset]? = nil,
        status: String,
        queuedAt: String? = nil,
        lastFetched: String? = nil
    ) {
        self.chainId = chainId
        self.contractAddress = contractAddress
        self.tokenId = tokenId
        self.source = source
        self.name = name
        self.description = description
        self.image = image
        self.video = video
        self.audio = audio
        self.properties = properties
        self.attributes = attributes
        self.imageData = imageData
        self.externalUrl = externalUrl
        self.backgroundColor = backgroundColor
        self.animationUrl = animationUrl
        self.decimals = decimals
        self.updatedAt = updatedAt
        self.assets = assets
        self.status = status
        self.queuedAt = queuedAt
        self.lastFetched = lastFetched
    }

    enum CodingKeys: String, CodingKey {
        case chainId, contractAddress, tokenId, source, name, description, image, video, audio
        case properties, attributes
        case imageData = "image_data"
        case externalUrl = "external_url"
        case backgroundColor = "background_color"
        case animationUrl = "animation_url"
        case decimals, updatedAt, assets, status, queuedAt, lastFetched
    }
}
