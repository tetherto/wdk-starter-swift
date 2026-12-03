import Foundation

/// A first check of a recipient before a send is submitted.
///
/// It looks at the form only. The wallets in the worklet check the rest when they build the
/// transaction: the EIP-55 checksum, the Bech32 or Base58 checksum, and the Bitcoin network.
/// The form matters on its own for Sepolia, where text that is not an address is taken for
/// an ENS name and looked up.
enum RecipientAddress {
    static func hasValidFormat(_ address: String, on network: Network) -> Bool {
        let pattern: String
        switch network {
        case .eth:
            pattern = "^0x[0-9a-fA-F]{40}$"
        case .btc:
            // Testnet: Bech32 and Bech32m (tb1...), or Base58 (m..., n..., 2...).
            pattern = "^(tb1[02-9ac-hj-np-z]{11,71}|TB1[02-9AC-HJ-NP-Z]{11,71}|[mn2][1-9A-HJ-NP-Za-km-z]{25,34})$"
        }
        return address.range(of: pattern, options: .regularExpression) != nil
    }
}
