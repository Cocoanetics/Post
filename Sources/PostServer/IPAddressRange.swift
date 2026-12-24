#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// An IP address or a CIDR range of them, as a `trustedProxies` entry gives it:
/// `127.0.0.1`, `::1`, `10.0.0.0/8` or `fd00::/8`.
///
/// Addresses are compared as 16 bytes, with IPv4 mapped into IPv6 (`::ffff:a.b.c.d`), so the
/// IPv4 peer of an IPv6 listener, which the socket reports as `::ffff:127.0.0.1`, is in
/// `127.0.0.1`.
public struct IPAddressRange: Sendable, Equatable, CustomStringConvertible {
    /// The range's first address.
    private let network: [UInt8]
    /// How many leading bits of `network` an address must share, counted in IPv6.
    private let prefixLength: Int
    /// The entry as written.
    public let description: String

    /// Parses an address or a CIDR range; nil for anything else.
    public init?(_ text: String) {
        let entry = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = entry.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let address = Self.parse(String(first)) else {
            return nil
        }
        let maximum = address.isIPv4 ? 32 : 128
        var length = maximum
        if parts.count == 2 {
            guard let value = Int(parts[1]), (0...maximum).contains(value) else {
                return nil
            }
            length = value
        }
        prefixLength = address.isIPv4 ? 96 + length : length
        network = Self.masked(address.bytes, prefixLength: prefixLength)
        description = entry
    }

    /// Whether `address`, an IP address as a socket reports it, is in this range.
    public func contains(_ address: String) -> Bool {
        guard let parsed = Self.parse(address) else {
            return false
        }
        return Self.masked(parsed.bytes, prefixLength: prefixLength) == network
    }

    /// The 16 bytes of an IPv4 or IPv6 address, IPv4 mapped into IPv6; `isIPv4` for a
    /// dotted-quad. Brackets (`[::1]`) and a zone (`fe80::1%en0`) are ignored.
    static func parse(_ text: String) -> (bytes: [UInt8], isIPv4: Bool)? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        if let zone = value.firstIndex(of: "%") {
            value = String(value[..<zone])
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, value, &ipv4) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4) { Array($0) }
            return ([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] + bytes, true)
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, value, &ipv6) == 1 {
            return (withUnsafeBytes(of: &ipv6) { Array($0) }, false)
        }
        return nil
    }

    private static func masked(_ bytes: [UInt8], prefixLength: Int) -> [UInt8] {
        bytes.indices.map { index in
            let bits = max(0, min(8, prefixLength - index * 8))
            let mask = bits == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
            return bytes[index] & mask
        }
    }
}
