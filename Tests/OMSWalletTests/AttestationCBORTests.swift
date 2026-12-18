import Foundation
import Testing
@testable import OMSWallet

@Test func TestAttestationCBOREncodesCoseSignatureStructureDeterministically() throws {
    let encoded = try AttestationCBOR.encode(.array([
        .textString("Signature1"),
        .byteString(Data([1, 2, 3])),
        .byteString(Data()),
        .byteString(Data([4, 5]))
    ]))

    let hex = encoded.map { String(format: "%02x", $0) }.joined()
    #expect(hex == "846a5369676e6174757265314301020340420405")
}

@Test func TestAttestationCBORDecodesRequiredNitroValueShapes() throws {
    let encoded = try AttestationCBOR.encode(.tagged(18, .map([
        (.textString("digest"), .textString("SHA384")),
        (.textString("timestamp"), .unsigned(1_800_000_000_000)),
        (.textString("pcrs"), .map([(.unsigned(0), .byteString(Data(repeating: 0xaa, count: 48)))])),
        (.textString("optional"), .null)
    ])))
    let decoded = try AttestationCBOR.decode(encoded)

    guard case .tagged(18, let payload) = decoded else {
        Issue.record("Expected tagged attestation payload")
        return
    }
    guard case .textString("SHA384")? = payload.value(forTextKey: "digest"),
          case .unsigned(1_800_000_000_000)? = payload.value(forTextKey: "timestamp"),
          case .map(let pcrs)? = payload.value(forTextKey: "pcrs"),
          case .byteString(let pcr0)? = pcrs.first?.1 else {
        Issue.record("Expected decoded attestation fields")
        return
    }
    #expect(pcr0 == Data(repeating: 0xaa, count: 48))
}

@Test func TestAttestationVerifierAcceptsRealNitroDocument() throws {
    let fixtureURL = try #require(
        Bundle.module.url(forResource: "attestation", withExtension: "json", subdirectory: "Fixtures")
    )
    let fixture = try JSONDecoder().decode(
        RealAttestationFixture.self,
        from: Data(contentsOf: fixtureURL)
    )
    let dateFormatter = ISO8601DateFormatter()
    dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let now = try #require(dateFormatter.date(from: fixture.now))

    try AttestationVerifier.verify(
        encodedDocument: fixture.encodedDocument.trimmingCharacters(in: .whitespacesAndNewlines),
        method: fixture.method,
        path: fixture.path,
        requestSignature: "",
        requestBody: fixture.requestBody,
        responseBody: fixture.responseBody,
        nonce: fixture.nonce,
        trustedPcr0s: Set([fixture.pcr0]),
        now: now
    )
}

@Test func TestAttestationCBORRejectsMalformedOrUnboundedInput() {
    let invalidInputs = [
        Data([0x00, 0x00]),
        Data([0x9f, 0xff]),
        Data([0xbf, 0x61, 0x61, 0x01]),
        Data([0xa2, 0x61, 0x61, 0x01, 0x61, 0x61, 0x02]),
        Data(repeating: 0x81, count: 17) + Data([0x00]),
        Data([0x5a, 0xff, 0xff, 0xff, 0xff]),
        Data([0x61, 0xff]),
        Data([0xf9, 0x00, 0x00])
    ]

    for input in invalidInputs {
        #expect(throws: AttestationCBOR.CodingError.self) {
            _ = try AttestationCBOR.decode(input)
        }
    }
}

private struct RealAttestationFixture: Decodable {
    let encodedDocument: String
    let method: String
    let path: String
    let requestBody: String
    let responseBody: String
    let nonce: String
    let pcr0: String
    let now: String
}

// MARK: - Known answer: a Sequence/2 attestation captured from dev WaaS

/// One `CommitVerifier` exchange with dev WaaS v1.3.0 (debug enclave, all-zero PCR0), as the SDK
/// sent and received it. Shared with the Kotlin SDK.
private struct Sequence2Fixture: Decodable {
    let path: String
    let nonce: String
    let signature: String
    let requestBody: String
    let responseBody: String
    let document: String
    let now: String
}

private func sequence2Fixture() throws -> Sequence2Fixture {
    let url = try #require(
        Bundle.module.url(forResource: "attestation-sequence2-dev", withExtension: "json", subdirectory: "Fixtures")
    )
    return try JSONDecoder().decode(Sequence2Fixture.self, from: Data(contentsOf: url))
}

private func verifySequence2(
    _ fixture: Sequence2Fixture,
    path: String? = nil,
    signature: String? = nil,
    requestBody: String? = nil,
    responseBody: String? = nil
) throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    try AttestationVerifier.verify(
        encodedDocument: fixture.document,
        method: "POST",
        path: path ?? fixture.path,
        requestSignature: signature ?? fixture.signature,
        requestBody: requestBody ?? fixture.requestBody,
        responseBody: responseBody ?? fixture.responseBody,
        nonce: fixture.nonce,
        trustedPcr0s: [String(repeating: "0", count: 96)],
        minimumUserDataVersion: AttestedSignedWaasTransport.minimumUserDataVersion,
        now: try #require(formatter.date(from: fixture.now))
    )
}

/// `value` with its byte at `index` replaced by another printable ASCII byte.
private func changingOneByte(_ value: String, at index: Int) -> String {
    var bytes = Array(value.utf8)
    bytes[index] = bytes[index] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
    return String(decoding: bytes, as: UTF8.self)
}

@Test func TestAttestationVerifierAcceptsCapturedSequence2Document() throws {
    try verifySequence2(try sequence2Fixture())
}

@Test func TestAttestationVerifierRejectsCapturedSequence2DocumentWithOneByteChanged() throws {
    let fixture = try sequence2Fixture()
    let cases: [(String, () throws -> Void)] = [
        ("signature", { try verifySequence2(fixture, signature: changingOneByte(fixture.signature, at: fixture.signature.utf8.count - 3)) }),
        ("request body", { try verifySequence2(fixture, requestBody: changingOneByte(fixture.requestBody, at: 5)) }),
        ("response body", { try verifySequence2(fixture, responseBody: changingOneByte(fixture.responseBody, at: 5)) }),
        ("path", { try verifySequence2(fixture, path: changingOneByte(fixture.path, at: fixture.path.utf8.count - 1)) })
    ]
    for (name, body) in cases {
        do {
            try body()
            Issue.record("A changed \(name) was accepted")
        } catch let error as OMSWalletError {
            #expect(error.code == .attestationVerificationFailed, "\(name)")
            #expect(error.errorDescription == "WaaS attestation is not bound to the request and response", "\(name)")
        }
    }
}
