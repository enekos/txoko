import Foundation

/// ULID: 48-bit ms timestamp + 80 random bits, Crockford base32, 26 chars.
/// Used for client-generated message ids (`cid`) — sortable and collision-free.
public enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func generate(now: Date = Date()) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let ms = UInt64(now.timeIntervalSince1970 * 1000)
        for i in 0..<6 { bytes[i] = UInt8((ms >> (8 * UInt64(5 - i))) & 0xFF) }
        for i in 6..<16 { bytes[i] = UInt8.random(in: 0...255) }
        // 16 bytes = 128 bits → 26 base32 chars (2 leading bits of the first char are 0-padded).
        var out = [Character](repeating: "0", count: 26)
        var acc: UInt64 = 0
        var accBits = 0
        var idx = 25
        for b in bytes.reversed() {
            acc |= UInt64(b) << UInt64(accBits)
            accBits += 8
            while accBits >= 5 {
                out[idx] = alphabet[Int(acc & 0x1F)]
                acc >>= 5
                accBits -= 5
                idx -= 1
            }
        }
        if idx >= 0 { out[idx] = alphabet[Int(acc & 0x1F)] }
        return String(out)
    }
}
