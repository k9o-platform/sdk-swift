import Foundation

// The checks an Ed25519 public key and signature must pass before CryptoKit is asked to verify.
//
// CryptoKit accepts a public key of small order, and under such a key one signature can verify for any message (with the
// identity point as the key, the signature R = identity, S = 0 verifies for every message). So the rule is ours, written
// here in plain Swift, and it is the same rule the other SDKs apply. K9OGate and K9OCore do not depend on each other, so
// each carries this file; a test in each package fails when the two copies differ.
//
// Only public values are handled, so nothing here needs to run in constant time.

/// Why a public key or a signature is refused before the verification equation is evaluated.
enum Ed25519Refusal: String, CaseIterable, Sendable {
    /// The signature is not 64 bytes.
    case signatureLength = "SIGNATURE_LENGTH"
    /// The key is not 32 bytes.
    case keyLength = "KEY_LENGTH"
    /// The key is not the canonical encoding of a point on the curve.
    case keyEncoding = "KEY_ENCODING"
    /// The key is a point whose order divides 8.
    case keySmallOrder = "KEY_SMALL_ORDER"
    /// The first half of the signature (R) is not the canonical encoding of a point on the curve.
    case rEncoding = "R_ENCODING"
    /// The second half of the signature (S) is not below the group order.
    case sRange = "S_RANGE"
}

/// The first check that `key` or `signature` (both raw bytes) fails, or nil when CryptoKit may be asked to verify.
func ed25519Refusal(_ key: Data, _ signature: Data) -> Ed25519Refusal? {
    let key = [UInt8](key), signature = [UInt8](signature)
    if signature.count != 64 { return .signatureLength }
    if key.count != 32 { return .keyLength }
    guard let point = Ed25519Point(encoding: key) else { return .keyEncoding }
    if point.isSmallOrder { return .keySmallOrder }
    if Ed25519Point(encoding: Array(signature.prefix(32))) == nil { return .rEncoding }
    if !ed25519IsBelowGroupOrder(Array(signature.dropFirst(32))) { return .sRange }
    return nil
}

/// L = 2^252 + 27742317777372353535851937790883648493, the order of the base point, as 32 little-endian bytes.
let ed25519GroupOrder: [UInt8] = [
    0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
]

/// True when the 32 little-endian bytes `s` are a number below L. The most significant byte that differs decides.
func ed25519IsBelowGroupOrder(_ s: [UInt8]) -> Bool {
    guard s.count == 32 else { return false }
    for i in stride(from: 31, through: 0, by: -1) where s[i] != ed25519GroupOrder[i] {
        return s[i] < ed25519GroupOrder[i]
    }
    return false // equal to L
}

/// A number modulo p = 2^255 - 19, as eight 32-bit limbs, least significant first. Always the reduced value (below p), so
/// two equal numbers have equal limbs.
struct Ed25519Field: Equatable {
    private(set) var limbs: [UInt32]

    static let zero = Ed25519Field(small: 0)
    static let one = Ed25519Field(small: 1)
    /// The curve constant d = -121665/121666.
    static let d = Ed25519Field(reduced: [
        0x135978a3, 0x75eb4dca, 0x4141d8ab, 0x00700a4d, 0x7779e898, 0x8cc74079, 0x2b6ffe73, 0x52036cee,
    ])
    /// A square root of -1.
    static let sqrtMinusOne = Ed25519Field(reduced: [
        0x4a0ea0b0, 0xc4ee1b27, 0xad2fe478, 0x2f431806, 0x3dfbd7a7, 0x2b4d0099, 0x4fc1df0b, 0x2b832480,
    ])

    private init(reduced limbs: [UInt32]) { self.limbs = limbs }

    private init(small: UInt32) { limbs = [small, 0, 0, 0, 0, 0, 0, 0] }

    /// The number the 32 little-endian bytes encode, or nil when there are not 32 bytes or the number is not below p.
    init?(canonical bytes: [UInt8]) {
        guard bytes.count == 32 else { return nil }
        let raw = (0..<8).map { i in
            UInt32(bytes[4 * i]) | UInt32(bytes[4 * i + 1]) << 8 | UInt32(bytes[4 * i + 2]) << 16 | UInt32(bytes[4 * i + 3]) << 24
        }
        guard raw[7] >> 31 == 0, Self.subtractingPOnce(raw) == raw else { return nil }
        limbs = raw
    }

    var isZero: Bool { limbs.allSatisfy { $0 == 0 } }

    /// `v` when it is below p, else `v - p`. `v` must be below 2p. Adding 19 carries into bit 255 exactly when `v >= p`.
    private static func subtractingPOnce(_ v: [UInt32]) -> [UInt32] {
        var plus19 = v
        var carry: UInt64 = 19
        for i in 0..<8 {
            carry += UInt64(v[i])
            plus19[i] = UInt32(truncatingIfNeeded: carry)
            carry >>= 32
        }
        guard plus19[7] >> 31 == 1 else { return v }
        plus19[7] &= 0x7fff_ffff
        return plus19
    }

    static func + (a: Ed25519Field, b: Ed25519Field) -> Ed25519Field {
        var sum = a.limbs
        var carry: UInt64 = 0
        for i in 0..<8 {
            carry += UInt64(a.limbs[i]) + UInt64(b.limbs[i])
            sum[i] = UInt32(truncatingIfNeeded: carry)
            carry >>= 32
        }
        return Ed25519Field(reduced: subtractingPOnce(sum)) // a + b < 2p < 2^256, so no carry is left
    }

    static prefix func - (a: Ed25519Field) -> Ed25519Field {
        if a.isZero { return a }
        // p - a, limb by limb.
        var out = a.limbs
        var borrow: Int64 = 0
        for i in 0..<8 {
            let limb: Int64 = i == 0 ? 0xffff_ffed : (i == 7 ? 0x7fff_ffff : 0xffff_ffff)
            let t = limb - Int64(a.limbs[i]) + borrow
            out[i] = UInt32(truncatingIfNeeded: t)
            borrow = t >> 32 // 0 or -1
        }
        return Ed25519Field(reduced: out)
    }

    static func - (a: Ed25519Field, b: Ed25519Field) -> Ed25519Field { a + (-b) }

    static func * (a: Ed25519Field, b: Ed25519Field) -> Ed25519Field {
        // The 512-bit product. Each step is at most (2^32 - 1)^2 + 2 (2^32 - 1) = 2^64 - 1, so it never overflows.
        var product = [UInt32](repeating: 0, count: 16)
        for i in 0..<8 {
            var carry: UInt64 = 0
            for j in 0..<8 {
                carry += UInt64(a.limbs[i]) * UInt64(b.limbs[j]) + UInt64(product[i + j])
                product[i + j] = UInt32(truncatingIfNeeded: carry)
                carry >>= 32
            }
            product[i + 8] = UInt32(truncatingIfNeeded: carry)
        }
        // 2^256 = 38 (mod p): fold the upper half onto the lower one.
        var out = [UInt32](repeating: 0, count: 8)
        var carry: UInt64 = 0
        for i in 0..<8 {
            carry += UInt64(product[i]) + 38 * UInt64(product[i + 8])
            out[i] = UInt32(truncatingIfNeeded: carry)
            carry >>= 32
        }
        // 2^255 = 19 (mod p): fold everything from bit 255 up. What is left is below 2^255 + 2000, so below 2p.
        carry = 19 * (carry << 1 | UInt64(out[7] >> 31))
        out[7] &= 0x7fff_ffff
        for i in 0..<8 {
            carry += UInt64(out[i])
            out[i] = UInt32(truncatingIfNeeded: carry)
            carry >>= 32
        }
        return Ed25519Field(reduced: subtractingPOnce(out))
    }

    /// This number to the power (p - 5) / 8 = 2^252 - 3, whose 252 bits are all ones but bit 1.
    func raisedToPMinus5Over8() -> Ed25519Field {
        var out = Ed25519Field.one
        for bit in stride(from: 251, through: 0, by: -1) {
            out = out * out
            if bit != 1 { out = out * self }
        }
        return out
    }
}

/// A point on the curve -x^2 + y^2 = 1 + d x^2 y^2, in projective coordinates (x = X/Z, y = Y/Z).
struct Ed25519Point {
    private let x: Ed25519Field
    private let y: Ed25519Field
    private let z: Ed25519Field

    private init(x: Ed25519Field, y: Ed25519Field, z: Ed25519Field) {
        self.x = x
        self.y = y
        self.z = z
    }

    /// Decodes a point (RFC 8032, section 5.1.3): 255 bits of y, then the low bit of x. Nil when there are not 32 bytes,
    /// y is not below p, no x fits that y, or x is zero and its sign bit is set.
    init?(encoding: [UInt8]) {
        guard encoding.count == 32 else { return nil }
        let sign = encoding[31] >> 7
        var yBytes = encoding
        yBytes[31] &= 0x7f
        guard let y = Ed25519Field(canonical: yBytes) else { return nil }
        // x^2 = u / v. The candidate root is u v^3 (u v^7)^((p - 5) / 8); v is never zero.
        let y2 = y * y
        let u = y2 - .one
        let v = Ed25519Field.d * y2 + .one
        let v3 = v * v * v
        var x = u * v3 * (u * v3 * v3 * v).raisedToPMinus5Over8()
        let check = v * x * x
        if check != u {
            guard check == -u else { return nil } // u / v has no square root
            x = x * .sqrtMinusOne
        }
        if x.isZero && sign == 1 { return nil }
        if UInt8(x.limbs[0] & 1) != sign { x = -x }
        self.init(x: x, y: y, z: .one)
    }

    /// The point added to itself. The curve's addition law is complete, so this holds for every point.
    private func doubled() -> Ed25519Point {
        let x2 = x * x
        let y2 = y * y
        let z2 = z * z
        let xy = (x + y) * (x + y) - x2 - y2 // 2XY
        let f = y2 - x2
        let j = f - (z2 + z2)
        return Ed25519Point(x: xy * j, y: -(f * (x2 + y2)), z: f * j)
    }

    /// True when the order of the point divides 8: three doublings give the identity (0, 1).
    var isSmallOrder: Bool {
        let p = doubled().doubled().doubled()
        return p.x.isZero && p.y == p.z
    }
}
