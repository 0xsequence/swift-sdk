import Foundation
import Testing
@testable import OMSWallet

private let ethereumAddress = "0x1111111111111111111111111111111111111111"
private let solanaAddress = "3gFktQX6vki5M2DzN8Y1ESPUJ4fJ8o6hVQWf8vYvPypD"
private let tronAddress = "TNPeeaaFB7K9cmo4uQpcU32zGK8G1NYqeL"
private let typedData: JSONValue = .object(["primaryType": .string("Mail")])

enum SignatureVerificationMethod: CaseIterable, CustomTestStringConvertible {
    case evmMessage
    case evmTypedData
    case solanaMessage
    case tronMessage
    case tronTypedData

    var testDescription: String { "\(self)" }

    var walletType: WalletType {
        switch self {
        case .evmMessage, .evmTypedData: .ethereum
        case .solanaMessage: .solana
        case .tronMessage, .tronTypedData: .tron
        }
    }

    var address: String {
        switch walletType {
        case .ethereum: ethereumAddress
        case .solana: solanaAddress
        default: tronAddress
        }
    }

    var operation: OMSWalletOperation {
        switch self {
        case .evmMessage: .walletIsValidMessageSignature
        case .evmTypedData: .walletIsValidTypedDataSignature
        case .solanaMessage: .walletIsValidSolanaMessageSignature
        case .tronMessage: .walletIsValidTronMessageSignature
        case .tronTypedData: .walletIsValidTronTypedDataSignature
        }
    }

    var isTypedData: Bool {
        self == .evmTypedData || self == .tronTypedData
    }

    var path: String {
        isTypedData
            ? WaasPublicAPI.IsValidTypedDataSignature.urlPath
            : WaasPublicAPI.IsValidMessageSignature.urlPath
    }

    func enqueueValidResponse(_ transport: MockWaasTransport) throws {
        try enqueueResponse(transport, isValid: true)
    }

    func enqueueResponse(_ transport: MockWaasTransport, isValid: Bool) throws {
        if isTypedData {
            try transport.enqueue(IsValidTypedDataSignatureResponse(isValid: isValid), for: path)
        } else {
            try transport.enqueue(IsValidMessageSignatureResponse(isValid: isValid), for: path)
        }
    }

    func call(_ client: WalletClient, walletAddress: String?) async throws -> Bool {
        switch self {
        case .evmMessage:
            try await client.isValidMessageSignature(
                network: .polygon,
                walletAddress: walletAddress,
                message: "hello",
                signature: "0xsig"
            )
        case .evmTypedData:
            try await client.isValidTypedDataSignature(
                network: .polygon,
                walletAddress: walletAddress,
                typedData: typedData,
                signature: "0xsig"
            )
        case .solanaMessage:
            try await client.isValidSolanaMessageSignature(
                walletAddress: walletAddress,
                message: "hello",
                signature: "0xsig"
            )
        case .tronMessage:
            try await client.isValidTronMessageSignature(
                walletAddress: walletAddress,
                message: "hello",
                signature: "0xsig"
            )
        case .tronTypedData:
            try await client.isValidTronTypedDataSignature(
                walletAddress: walletAddress,
                typedData: typedData,
                signature: "0xsig"
            )
        }
    }

    func expectedBody(walletAddress: String) -> NSDictionary {
        var body: [String: Any] = ["walletAddress": walletAddress, "signature": "0xsig"]
        switch self {
        case .evmMessage, .evmTypedData:
            body["network"] = "137"
            body["networkFamily"] = "evm"
        case .solanaMessage:
            body["networkFamily"] = "solana"
        case .tronMessage, .tronTypedData:
            body["networkFamily"] = "tron"
        }
        if isTypedData {
            body["typedData"] = #"{"primaryType":"Mail"}"#
        } else {
            body["message"] = "hello"
        }
        return body as NSDictionary
    }
}

private func activate(_ fixture: MockWalletClientFixture, type: WalletType, address: String) throws {
    try seedSession(fixture, wallet: Wallet(id: "wallet-active", type: type, address: address, keyOrigin: .enclave))
}

@Test(arguments: SignatureVerificationMethod.allCases, [true, false])
func TestSignatureVerificationWithAddressWorksWhileSignedOut(
    _ method: SignatureVerificationMethod,
    expectedIsValid: Bool
) async throws {
    let fixture = makeMockWalletClient()
    try method.enqueueResponse(fixture.transport, isValid: expectedIsValid)

    let isValid = try await method.call(fixture.client, walletAddress: method.address)

    let body = try fixture.transport.requestObject(for: method.path)
    #expect(isValid == expectedIsValid)
    #expect(body == method.expectedBody(walletAddress: method.address))
}

@Test(arguments: SignatureVerificationMethod.allCases)
func TestSignatureVerificationWithAddressIgnoresActiveWalletType(_ method: SignatureVerificationMethod) async throws {
    let fixture = makeMockWalletClient()
    let otherType: WalletType = method.walletType == .solana ? .tron : .solana
    try activate(fixture, type: otherType, address: otherType == .solana ? solanaAddress : tronAddress)
    try method.enqueueValidResponse(fixture.transport)

    _ = try await method.call(fixture.client, walletAddress: method.address)

    let body = try fixture.transport.requestObject(for: method.path)
    #expect(body == method.expectedBody(walletAddress: method.address))
}

@Test(arguments: SignatureVerificationMethod.allCases)
func TestSignatureVerificationWithoutAddressUsesActiveWalletAddress(_ method: SignatureVerificationMethod) async throws {
    let fixture = makeMockWalletClient()
    try activate(fixture, type: method.walletType, address: method.address)
    try method.enqueueValidResponse(fixture.transport)

    let isValid = try await method.call(fixture.client, walletAddress: nil)

    let body = try fixture.transport.requestObject(for: method.path)
    #expect(isValid)
    #expect(body == method.expectedBody(walletAddress: method.address))
}

@Test(arguments: SignatureVerificationMethod.allCases)
func TestSignatureVerificationWithoutAddressRequiresSession(_ method: SignatureVerificationMethod) async throws {
    let fixture = makeMockWalletClient()

    do {
        _ = try await method.call(fixture.client, walletAddress: nil)
        Issue.record("Expected a missing-session error")
    } catch let error as OMSWalletError {
        #expect(error.code == .sessionMissing)
        #expect(error.operation == method.operation)
    }
    #expect(fixture.transport.requestCount(for: method.path) == 0)
}

@Test(arguments: SignatureVerificationMethod.allCases)
func TestSignatureVerificationWithoutAddressRejectsMismatchedActiveWallet(
    _ method: SignatureVerificationMethod
) async throws {
    let fixture = makeMockWalletClient()
    let otherType: WalletType = method.walletType == .ethereum ? .solana : .ethereum
    try activate(fixture, type: otherType, address: otherType == .ethereum ? ethereumAddress : solanaAddress)

    do {
        _ = try await method.call(fixture.client, walletAddress: nil)
        Issue.record("Expected a validation error")
    } catch let error as OMSWalletError {
        #expect(error.code == .validationError)
        #expect(error.operation == method.operation)
    }
    #expect(fixture.transport.requestCount(for: method.path) == 0)
}

@Test(arguments: SignatureVerificationMethod.allCases, ["", "  "])
func TestSignatureVerificationRejectsBlankAddress(
    _ method: SignatureVerificationMethod,
    walletAddress: String
) async throws {
    let fixture = makeMockWalletClient()
    try activate(fixture, type: method.walletType, address: method.address)
    try method.enqueueValidResponse(fixture.transport)

    do {
        _ = try await method.call(fixture.client, walletAddress: walletAddress)
        Issue.record("Expected a validation error")
    } catch let error as OMSWalletError {
        #expect(error.code == .validationError)
        #expect(error.operation == method.operation)
        #expect(error.localizedDescription == "walletAddress must not be empty")
    }
    #expect(fixture.transport.requestCount(for: method.path) == 0)
}

/// Signs and verifies `typedData` on both typed-data families and returns the four `typedData`
/// values sent.
private func sendTypedData(_ typedData: JSONValue) async throws -> [Any] {
    var sent: [Any] = []
    for (type, address) in [(WalletType.ethereum, ethereumAddress), (WalletType.tron, tronAddress)] {
        let fixture = makeMockWalletClient()
        try activate(fixture, type: type, address: address)
        try fixture.transport.enqueue(SignTypedDataResponse(signature: "0xsig"), for: WaasAPI.SignTypedData.urlPath)
        try fixture.transport.enqueue(
            IsValidTypedDataSignatureResponse(isValid: true),
            for: WaasPublicAPI.IsValidTypedDataSignature.urlPath
        )
        if type == .ethereum {
            _ = try await fixture.client.signTypedData(network: .polygon, typedData: typedData)
            _ = try await fixture.client.isValidTypedDataSignature(network: .polygon, typedData: typedData, signature: "0xsig")
        } else {
            _ = try await fixture.client.signTronTypedData(typedData: typedData)
            _ = try await fixture.client.isValidTronTypedDataSignature(typedData: typedData, signature: "0xsig")
        }
        for path in [WaasAPI.SignTypedData.urlPath, WaasPublicAPI.IsValidTypedDataSignature.urlPath] {
            sent.append(try #require(try fixture.transport.requestObject(for: path)["typedData"]))
        }
    }
    return sent
}

@Test func TestTypedDataIsSentAsAJSONStringWithExactIntegers() async throws {
    let sent = try await sendTypedData(.object(["message": .array([
        .integer(9_007_199_254_740_993),
        .integer(Int64.min),
        .unsignedInteger(UInt64.max),
        .string("115792089237316195423570985008687907853269984665640564039457584007913129639935"),
        .number(1.5)
    ])]))

    let expected = #"{"message":[9007199254740993,-9223372036854775808,18446744073709551615,"115792089237316195423570985008687907853269984665640564039457584007913129639935",1.5]}"#
    #expect(sent.map { $0 as? String } == Array(repeating: expected, count: 4))
}

@Test func TestTypedDataGivenAsAJSONStringIsNotEncodedAgain() async throws {
    let text = #"{"primaryType":"Mail","message":{"amount":100000000000000000000000000001}}"#

    let sent = try await sendTypedData(.string(text))

    #expect(sent.map { $0 as? String } == Array(repeating: text, count: 4))
}

@Test(arguments: [
    "1e30",
    "18446744073709551616",
    "-9223372036854775809",
    "115792089237316195423570985008687907853269984665640564039457584007913129639935"
])
func TestTypedDataWithANumberThatMayHaveBeenRoundedIsNotSent(literal: String) async throws {
    let decoded = try JSONDecoder().decode(
        JSONValue.self,
        from: Data(#"{"message":{"amount":[\#(literal)]}}"#.utf8)
    )
    let fixture = makeMockWalletClient()
    try activate(fixture, type: .ethereum, address: ethereumAddress)

    for typedData in [decoded, .object(["amount": .number(1e20)]), .number(.infinity)] {
        do {
            _ = try await fixture.client.signTypedData(network: .polygon, typedData: typedData)
            Issue.record("Expected a validation error for \(typedData)")
        } catch let error as OMSWalletError {
            #expect(error.code == .validationError)
            #expect(error.operation == .walletSignTypedData)
        }
    }
    #expect(fixture.transport.totalRequestCount == 0)
}
