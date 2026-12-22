import Foundation
import Testing
@testable import OMSWallet

/// The mixed-case addresses of the EIP-55 specification.
private let checksummedAddresses = [
    "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed",
    "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359",
    "0xdbF03B407c01E7cD3CBea99509d93f8DDDC8C6FB",
    "0xD1220A0cf47c7B9Be7A2E6BA89F429762e7b9aDb"
]
private let goodAddress = checksummedAddresses[0]
/// `goodAddress` with the case of its first letter flipped.
private let badAddress = "0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"

private func checksumMessage(_ field: String) -> String {
    "\(field) is not a valid address: the checksum of \(badAddress) does not match. Copy the address again from its source."
}

@Test func TestEvmAddressChecksum() throws {
    for address in checksummedAddresses {
        let digits = String(address.dropFirst(2))
        for accepted in [
            address,
            digits,
            "0X" + digits,
            "0x" + digits.lowercased(),
            "0x" + digits.uppercased()
        ] {
            #expect(throws: Never.self) { try requireAddressChecksum(accepted, field: "to") }
        }
    }
    // Not 40 hex digits: left to the shape checks.
    for other in ["", "0x", "0xAbC", String(badAddress.dropLast()), badAddress + "0", "0x" + String(repeating: "gG", count: 20)] {
        #expect(throws: Never.self) { try requireAddressChecksum(other, field: "to") }
    }
    for refused in [badAddress, String(badAddress.dropFirst(2))] {
        #expect(throws: OMSWalletError.self) { try requireAddressChecksum(refused, field: "to") }
    }
}

private func expectChecksumRefusal(
    _ field: String,
    operation: OMSWalletOperation,
    _ call: () async throws -> Void
) async {
    do {
        try await call()
        Issue.record("Expected a checksum refusal for \(field)")
    } catch let error as OMSWalletError {
        #expect(error.code == .validationError)
        #expect(error.operation == operation)
        #expect(error.localizedDescription == checksumMessage(field))
    } catch {
        Issue.record("Expected OMSWalletError, got \(error)")
    }
}

@Test func TestSendTransactionRefusesAWrongAddressChecksum() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet(goodAddress))

    await expectChecksumRefusal("to", operation: .walletSendTransaction) {
        _ = try await fixture.client.sendTransaction(network: .amoy, to: badAddress, value: "1")
    }
    await expectChecksumRefusal("to", operation: .walletSendTransaction) {
        _ = try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: badAddress, value: "1")
        )
    }
    #expect(fixture.transport.requestPaths.isEmpty)
}

@Test func TestCallContractRefusesAWrongAddressChecksum() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet(goodAddress))
    func address(_ value: String) -> JSONValue {
        .object(["type": .string("address"), "value": .string(value)])
    }
    let cases: [(args: [AbiArg], field: String)] = [
        ([AbiArg(type: "address", value: .string(badAddress))], "args[0]"),
        (
            [
                AbiArg(type: "uint256", value: .string("1")),
                AbiArg(type: "address[]", value: .array([.string(goodAddress), .string(badAddress)]))
            ],
            "args[1]"
        ),
        ([AbiArg(type: "address[1][]", value: .array([.array([.string(badAddress)])]))], "args[0]"),
        ([AbiArg(type: "address[]", value: .string("[\"\(goodAddress)\",\"\(badAddress)\"]"))], "args[0]"),
        ([AbiArg(type: "address[1][]", value: .string("[[\"\(badAddress)\"]]"))], "args[0]"),
        ([AbiArg(type: "tuple", value: .array([address(badAddress)]))], "args[0]"),
        ([AbiArg(type: "tuple[]", value: .array([.array([address(goodAddress)]), .array([address(badAddress)])]))], "args[0]")
    ]

    await expectChecksumRefusal("contractAddress", operation: .walletCallContract) {
        _ = try await fixture.client.callContract(network: .amoy, contractAddress: badAddress, method: "mint")
    }
    for testCase in cases {
        await expectChecksumRefusal(testCase.field, operation: .walletCallContract) {
            _ = try await fixture.client.callContract(
                network: .amoy,
                contractAddress: goodAddress,
                method: "mint",
                args: testCase.args
            )
        }
    }
    #expect(fixture.transport.requestPaths.isEmpty)
}

@Test func TestAuthorizeRemoteAccessRefusesAWrongAddressChecksum() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet(goodAddress))
    let cases: [(grant: SmartSessionGrant, field: String)] = [
        (.nativeTransfer(to: [goodAddress, badAddress], limit: "1"), "grants[1].to[1]"),
        (.erc20Transfer(token: badAddress, limit: "1"), "grants[1].token"),
        (.erc20Transfer(token: goodAddress, to: badAddress, limit: "1"), "grants[1].to"),
        (.contractCall(to: badAddress, signature: "mint()"), "grants[1].to"),
        (
            .contractCall(
                to: goodAddress,
                signature: "transfer(address to,uint256 amount)",
                params: [
                    ContractCallParamConstraint(name: "amount", type: "uint256", operation: .lte, value: "1"),
                    ContractCallParamConstraint(name: "to", type: "address", operation: .equal, value: badAddress)
                ]
            ),
            "grants[1].params[1].value"
        )
    ]

    for testCase in cases {
        await expectChecksumRefusal(testCase.field, operation: .walletAuthorizeRemoteAccess) {
            _ = try await fixture.client.authorizeRemoteAccess(
                credentialId: "remote-credential",
                network: .polygon,
                grants: [.nativeTransfer(to: goodAddress, limit: "1"), testCase.grant],
                expiresAt: "2099-01-01T00:00:00Z"
            )
        }
    }
    #expect(fixture.transport.requestPaths.isEmpty)
}
