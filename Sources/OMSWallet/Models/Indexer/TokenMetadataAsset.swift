public struct TokenMetadataAsset: Codable, Sendable {
    public let id: Int64?
    public let collectionId: Int64?
    public let tokenId: String?
    public let url: String?
    public let metadataField: String?
    public let name: String?
    public let filesize: Int64?
    public let mimeType: String?
    public let width: Int?
    public let height: Int?
    public let updatedAt: String?

    public init(
        id: Int64? = nil,
        collectionId: Int64? = nil,
        tokenId: String? = nil,
        url: String? = nil,
        metadataField: String? = nil,
        name: String? = nil,
        filesize: Int64? = nil,
        mimeType: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.collectionId = collectionId
        self.tokenId = tokenId
        self.url = url
        self.metadataField = metadataField
        self.name = name
        self.filesize = filesize
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.updatedAt = updatedAt
    }
}
