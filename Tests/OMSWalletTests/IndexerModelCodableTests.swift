import Foundation
import Testing
@testable import OMSWallet

/// One indexer model's wire JSON: `required` holds the keys decoding needs, `optional` the keys it
/// may omit. Both are encoded again under the same names.
struct IndexerModelWireCase: Sendable, CustomTestStringConvertible {
    let type: any (Codable & Sendable).Type
    let required: String
    let optional: String
    /// Keys encoding leaves out and decoding ignores.
    var ignored: [String] = []

    var testDescription: String { "\(type)" }
}

private let tokenMetadataRequired = #"""
    "tokenId": "1", "source": "s", "name": "n", "attributes": [{"trait_type": "t"}], "status": "AVAILABLE"
    """#

private let tokenMetadataOptional = #"""
    "chainId": 137, "contractAddress": "0xc", "description": "d", "image": "i", "video": "v",
    "audio": "a", "properties": {"k": "v"}, "image_data": "data", "external_url": "e",
    "background_color": "b", "animation_url": "u", "decimals": 6, "updatedAt": "2026-01-01",
    "assets": [{"id": 1}], "queuedAt": "q", "lastFetched": "f"
    """#

private let indexerModelWireCases: [IndexerModelWireCase] = [
    IndexerModelWireCase(
        type: TokenMetadata.self,
        required: tokenMetadataRequired,
        optional: tokenMetadataOptional
    ),
    IndexerModelWireCase(
        type: TokenMetadataAsset.self,
        required: "",
        optional: #"""
            "id": 1, "collectionId": 2, "tokenId": "3", "url": "u", "metadataField": "image",
            "name": "n", "filesize": 4, "mimeType": "image/png", "width": 5, "height": 6,
            "updatedAt": "2026-01-01"
            """#
    ),
    IndexerModelWireCase(
        type: TransactionTransfer.self,
        required: #"""
            "transferType": "SEND", "contractAddress": "0xc", "contractType": "ERC20", "from": "0xf",
            "to": "0xt", "amounts": ["1"], "logIndex": 2
            """#,
        optional: #"""
            "tokenIds": ["1"], "amountsUSD": ["1.0"], "pricesUSD": ["1.0"],
            "contractInfo": {"chainId": 137, "address": "0xc", "source": "s", "name": "n",
                             "type": "ERC20", "symbol": "S", "logoURI": "l", "deployed": true,
                             "bytecodeHash": "h", "extensions": {}, "updatedAt": "2026-01-01", "status": "AVAILABLE"},
            "tokenMetadata": {"1": {\#(tokenMetadataRequired)}}
            """#
    ),
    IndexerModelWireCase(
        type: Transaction.self,
        required: #"""
            "txnHash": "0xh", "blockNumber": 1, "blockHash": "0xb", "chainId": 137,
            "transfers": [], "timestamp": "2026-01-01"
            """#,
        optional: #""metaTxnID": "m""#
    ),
    IndexerModelWireCase(
        type: NativeTokenBalance.self,
        required: #"""
            "accountAddress": "0xa", "name": "POL", "symbol": "POL", "balance": "1", "chainId": 137
            """#,
        optional: #""balanceUSD": "1", "priceUSD": "2", "priceUpdatedAt": "2026-01-01""#,
        ignored: ["contractType"]
    ),
    IndexerModelWireCase(
        type: ContractTokenBalance.self,
        required: #"""
            "contractType": "ERC20", "contractAddress": "0xc", "accountAddress": "0xa", "tokenID": "1",
            "balance": "2", "blockHash": "0xb", "blockNumber": 3, "chainId": 137
            """#,
        optional: #"""
            "balanceUSD": "1", "priceUSD": "2", "priceUpdatedAt": "2026-01-01",
            "uniqueCollectibles": "1", "isSummary": true,
            "contractInfo": {"chainId": 137, "address": "0xc", "source": "s", "name": "n",
                             "type": "ERC20", "symbol": "S", "logoURI": "l", "deployed": true,
                             "bytecodeHash": "h", "extensions": {}, "updatedAt": "2026-01-01", "status": "AVAILABLE"},
            "tokenMetadata": {\#(tokenMetadataRequired)}
            """#
    )
]

private func jsonObject(_ members: [String]) throws -> NSDictionary {
    let json = "{" + members.filter { !$0.isEmpty }.joined(separator: ",") + "}"
    return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
}

private func roundTrip(_ type: any (Codable & Sendable).Type, _ object: NSDictionary) throws -> NSDictionary {
    let data = try JSONSerialization.data(withJSONObject: object)
    let encoded = try JSONEncoder().encode(try JSONDecoder().decode(type, from: data))
    return try #require(try JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
}

@Test(arguments: indexerModelWireCases)
func TestIndexerModelCodableKeepsItsWireShape(wireCase: IndexerModelWireCase) throws {
    let complete = try jsonObject([wireCase.required, wireCase.optional])
    #expect(try roundTrip(wireCase.type, complete) == complete)

    let minimal = try jsonObject([wireCase.required])
    #expect(try roundTrip(wireCase.type, minimal) == minimal)

    let extra = NSMutableDictionary(dictionary: complete)
    for key in wireCase.ignored {
        extra[key] = "ignored"
    }
    #expect(try roundTrip(wireCase.type, extra) == complete)

    for case let key as String in minimal.allKeys {
        for replacement in [nil, NSNull()] as [NSNull?] {
            let broken = NSMutableDictionary(dictionary: complete)
            broken[key] = replacement
            let error = #expect(throws: DecodingError.self) {
                _ = try roundTrip(wireCase.type, broken)
            }
            #expect(error.map { toOMSWalletError($0, operation: .indexerGetBalances).code } == .invalidResponse)
            switch (error, replacement) {
            case (.keyNotFound(let missing, _), nil):
                #expect(missing.stringValue == key)
            case (.valueNotFound(_, let context), .some):
                #expect(context.codingPath.map(\.stringValue) == [key])
            default:
                Issue.record("Unexpected decoding error for \(key): \(String(describing: error))")
            }
        }
    }
}
