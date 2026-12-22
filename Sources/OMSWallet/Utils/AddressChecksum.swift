import Foundation

/// Refuses an EVM address whose mixed-case letters do not match its EIP-55 checksum. A value in one
/// letter case, or that is not 40 hex digits with or without `0x`, passes.
func requireAddressChecksum(_ value: String, field: String) throws {
    var digits = value[...]
    if digits.hasPrefix("0x") || digits.hasPrefix("0X") {
        digits = digits.dropFirst(2)
    }
    let characters = Array(digits)
    guard characters.count == 40,
          characters.allSatisfy({ $0.isASCII && $0.isHexDigit }),
          characters.contains(where: \.isLowercase),
          characters.contains(where: \.isUppercase) else {
        return
    }
    let hash = Keccak256.keccak256Bytes(Array(digits.lowercased().utf8))
    let matches = characters.enumerated().allSatisfy { index, character in
        let nibble = index.isMultiple(of: 2) ? hash[index / 2] >> 4 : hash[index / 2] & 0x0f
        return !character.isLetter || character.isUppercase == (nibble >= 8)
    }
    guard matches else {
        throw OMSWalletError(
            code: .validationError,
            message: "\(field) is not a valid address: the checksum of \(value) does not match. "
                + "Copy the address again from its source."
        )
    }
}

/// Refuses a wallet address that is not `0x` and 40 hex digits. The checksum is not checked.
func requireEvmWalletAddress(_ value: String) throws {
    guard isEthereumAddressValue(value) else {
        throw OMSWalletError(code: .validationError, message: "walletAddress is not a valid EVM address: \(value)")
    }
}

/// Applies `requireAddressChecksum` to every `address` in a contract call argument, inside arrays
/// and tuples too. An address array may also be JSON text; text that does not parse is left to WaaS.
func requireAddressChecksums(type: String, value: JSONValue, field: String) throws {
    if type.hasSuffix("]"), let bracket = type.lastIndex(of: "[") {
        var list = value
        if type.hasPrefix("address["), case .string(let text) = value,
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) {
            list = parsed
        }
        guard case .array(let elements) = list else { return }
        let elementType = String(type[..<bracket])
        for element in elements {
            try requireAddressChecksums(type: elementType, value: element, field: field)
        }
    } else if type == "address", case .string(let address) = value {
        try requireAddressChecksum(address, field: field)
    } else if type == "tuple", case .array(let components) = value {
        for case .object(let component) in components {
            guard case .string(let componentType) = component["type"],
                  let componentValue = component["value"] else { continue }
            try requireAddressChecksums(type: componentType, value: componentValue, field: field)
        }
    }
}
