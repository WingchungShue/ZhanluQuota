import Foundation

// MARK: - SM3（国密哈希 GB/T 32905-2016，纯 Swift，零依赖）
// 与 Python hashlib('sm3') / gmssl.sm3 全长度对拍通过（0/1/3/55/56/63/64/65/100/200/1000）。
// 关键点：IV=7380166F...；P0=x^rotl(x,9)^rotl(x,17)；e 轮更新 = P0(TT2)；TT1 用 w1[j]。

enum SM3 {
    static func hashHex(_ message: String) -> String {
        hash(Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func hash(_ data: Data) -> [UInt8] {
        var v: [UInt32] = [0x7380166F, 0x4914B2B9, 0x172442D7, 0xDA8A0600,
                           0xA96F30BC, 0x163138AA, 0xE38DEE4D, 0xB0FB0E4E]
        var m = [UInt8](data)
        let bitLen = UInt64(data.count) * 8
        m.append(0x80)
        while m.count % 64 != 56 { m.append(0x00) }
        for shift in stride(from: 56, through: 0, by: -8) {
            m.append(UInt8((bitLen >> UInt64(shift)) & 0xff))
        }
        for start in stride(from: 0, to: m.count, by: 64) {
            compress(&v, Array(m[start..<start+64]))
        }
        var out = [UInt8]()
        for w in v {
            out += [UInt8((w >> 24) & 0xff), UInt8((w >> 16) & 0xff),
                    UInt8((w >> 8) & 0xff), UInt8(w & 0xff)]
        }
        return out
    }

    private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
    /// P0：X ^ (X<<<9) ^ (X<<<17)
    private static func p0(_ x: UInt32) -> UInt32 { x ^ rotl(x, 9) ^ rotl(x, 17) }
    /// P1：X ^ (X<<<15) ^ (X<<<23)
    private static func p1(_ x: UInt32) -> UInt32 { x ^ rotl(x, 15) ^ rotl(x, 23) }

    private static func compress(_ v: inout [UInt32], _ b: [UInt8]) {
        var w = [UInt32](repeating: 0, count: 68)
        for i in 0..<16 {
            w[i] = UInt32(b[i*4]) << 24 | UInt32(b[i*4+1]) << 16
                 | UInt32(b[i*4+2]) << 8 | UInt32(b[i*4+3])
        }
        for j in 16..<68 {
            w[j] = p1(w[j-16] ^ w[j-9] ^ rotl(w[j-3], 15))
                 ^ rotl(w[j-13], 7) ^ w[j-6]
        }
        let w1 = (0..<64).map { w[$0] ^ w[$0+4] }

        var a = v[0], bb = v[1], c = v[2], d = v[3]
        var e = v[4], f = v[5], g = v[6], h = v[7]
        for j in 0..<64 {
            let t: UInt32 = j < 16 ? 0x79cc4519 : 0x7a879d8a
            let ss1 = rotl(rotl(a, 12) &+ e &+ rotl(t, UInt32(j % 32)), 7)
            let ss2 = ss1 ^ rotl(a, 12)
            let ff: UInt32 = j < 16 ? (a ^ bb ^ c) : ((a & bb) | (a & c) | (bb & c))
            let gg: UInt32 = j < 16 ? (e ^ f ^ g) : ((e & f) | (~e & g))
            let tt1 = ff &+ d &+ ss2 &+ w1[j]
            let tt2 = gg &+ h &+ ss1 &+ w[j]
            d = c
            c = rotl(bb, 9)
            bb = a
            a = tt1
            h = g
            g = rotl(f, 19)
            f = e
            e = p0(tt2)          // 注意：e = P0(TT2)，不是 ss1+gg+h
        }
        let tmp = [a, bb, c, d, e, f, g, h]
        for i in 0..<8 { v[i] ^= tmp[i] }
    }
}

// MARK: - SM2 签名（GB/T 32918，sm2p256v1，无 ASN.1，输出 r||s 128 hex）
// 与 PC gmssl `CryptSM2.sign(digest, asn1=False)` 输出兼容：
// PC 端已做「手写签名 → gmssl 官方验签通过」的对拍。

enum SM2 {
    // 曲线常数（与 gmssl default_ecc_table 逐字一致）
    static let p  = U256(hex: "FFFFFFFEFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF00000000FFFFFFFFFFFFFFFF")
    static let a  = U256(hex: "FFFFFFFEFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF00000000FFFFFFFFFFFFFFFC")
    static let b  = U256(hex: "28E9FA9E9D9F5E344D5A9E4BCF6509A7F39789F515AB8F92DDBCBD414D940E93")
    static let n  = U256(hex: "FFFFFFFEFFFFFFFFFFFFFFFFFFFFFFFF7203DF6B21C6052B53BBF40939D54123")
    static let gx = U256(hex: "32C4AE2C1F1981195F9904466A39C9948FE30BBFF2660BE1715A4589334C74C7")
    static let gy = U256(hex: "BC3736A2F4F6779C59BDCEE36B692153D0A9877CC62A474002DF32E52139F0A0")

    struct Point { var x: U256; var y: U256; var inf: Bool
        static let inf = Point(x: U256.zero, y: U256.zero, inf: true) }

    /// 私钥 hex（64）+ 摘要 hex（64）→ 签名 128 hex
    static func sign(privateKeyHex: String, digestHex: String) throws -> String {
        guard privateKeyHex.count == 64, digestHex.count == 64 else {
            throw SmsError.crypto("SM2 私钥/摘要必须 64 hex")
        }
        let d = U256(hex: privateKeyHex)
        let e = U256(hex: digestHex)
        let g = Point(x: gx, y: gy, inf: false)
        for _ in 0..<100 {
            var kHex = ""
            for _ in 0..<8 { kHex += String(format: "%08x", UInt32.random(in: 0...UInt32.max)) }
            let k = U256(hex: kHex)
            if k.isZero || !(k < n) { continue }
            let kg = scalarMul(g, k)
            var r = e.modAdd(kg.x, modulus: n)
            if r.isZero { continue }
            // gmssl 特有 S 公式（非标准 SM2！）：S = ((d+1)^-1 * (k+R) - R) mod n
            let d1 = (d + U256.one).modInversePrime(n)
            let s = (k + r).modMul(d1, modulus: n).modSub(r, modulus: n)
            if s.isZero { continue }
            return r.hexString + s.hexString
        }
        throw SmsError.crypto("SM2 签名失败（重试耗尽）")
    }

    // MARK: 椭圆点运算（仿射坐标；SM2 的 a = p-3，倍点公式化为 λ = (3x² + a)/2y）
    private static func pointAdd(_ p1: Point, _ p2: Point) -> Point {
        if p1.inf { return p2 }
        if p2.inf { return p1 }
        if p1.x == p2.x {
            let y2 = p1.y.modAdd(p1.y, modulus: p)
            if y2.isZero { return .inf }
            // (3x² + a)：a = p-3 → 3x²+a ≡ 3x²-3 ≡ 3(x²-1)，直接用 a 常数
            let num = U256.three.modMul(p1.x, modulus: p).modMul(p1.x, modulus: p)
                .modAdd(a, modulus: p)
            let lam = num.modMul(y2.modInversePrime(p), modulus: p)
            return thirdPoint(p1, lam: lam)
        }
        let num = p2.y.modSub(p1.y, modulus: p)
        let den = p2.x.modSub(p1.x, modulus: p)
        return thirdPoint(p1, lam: num.modMul(den.modInversePrime(p), modulus: p), otherX: p2.x)
    }

    /// 点加/倍点的结果点：x3 = λ² - x1 - x2；y3 = λ(x1-x3) - y1（标准公式，不取反）
    /// 一般加法：x2 = p2.x；倍点：x2 = p1.x。调用方已算好 λ，这里按 p1/p2 入参。
    private static func thirdPoint(_ p1: Point, lam: U256, otherX: U256? = nil) -> Point {
        let lam2 = lam.modMul(lam, modulus: p)
        let x2 = otherX ?? p1.x
        let x3 = lam2.modSub(p1.x, modulus: p).modSub(x2, modulus: p)
        let y3 = lam.modMul(p1.x.modSub(x3, modulus: p), modulus: p)
            .modSub(p1.y, modulus: p)
        return Point(x: x3, y: y3, inf: false)
    }

    private static func scalarMul(_ point: Point, _ k: U256) -> Point {
        var result = Point.inf
        var addend = point
        var m = k
        while !m.isZero {
            if m.limb[0] & 1 == 1 { result = pointAdd(result, addend) }
            addend = pointAdd(addend, addend)
            m = m.shr1()
        }
        return result
    }
}

// MARK: - U256：256-bit 无符号大数（8 × UInt32 小端 limbs，零依赖）
// 仅提供 SM2 需要的运算；所有值约定 0 ≤ x < p（模场景）。
// 加法用 UInt64 中转进位（精确到 bit 256），溢出场景由 modAdd 补 2^256-m 归约。

struct U256: Comparable, Equatable {
    var limb: [UInt32]   // little-endian，恒为 8 个

    static let zero = U256()
    init() { limb = [UInt32](repeating: 0, count: 8) }
    init(_ limbs: [UInt32]) {
        var l = limbs
        while l.count < 8 { l.append(0) }
        limb = Array(l.prefix(8))
    }
    init(hex: String) {
        let s = hex.lowercased()
        let padded = String(repeating: "0", count: max(0, 64 - s.count)) + s
        limb = (0..<8).map { i in
            let start = padded.index(padded.startIndex, offsetBy: 64 - 8*(i+1))
            let end = padded.index(padded.startIndex, offsetBy: 64 - 8*i)
            return UInt32(padded[start..<end], radix: 16) ?? 0
        }
    }

    var hexString: String {
        (0..<8).reversed().map { String(format: "%08x", limb[$0]) }.joined()
    }
    var isZero: Bool { limb.allSatisfy { $0 == 0 } }

    static func == (l: U256, r: U256) -> Bool { l.limb == r.limb }
    static func < (l: U256, r: U256) -> Bool {
        for i in stride(from: 7, through: 0, by: -1) where l.limb[i] != r.limb[i] {
            return l.limb[i] < r.limb[i]
        }
        return false
    }
    static let one = U256([1, 0, 0, 0, 0, 0, 0, 0])
    static let three = U256([3, 0, 0, 0, 0, 0, 0, 0])

    /// 加法（模 2^256 截断）
    static func + (l: U256, r: U256) -> U256 {
        var out = [UInt32](repeating: 0, count: 8)
        var carry: UInt64 = 0
        for i in 0..<8 {
            let s = UInt64(l.limb[i]) + UInt64(r.limb[i]) + carry
            out[i] = UInt32(s & 0xffff_ffff)
            carry = s >> 32
        }
        return U256(out)
    }

    /// 加法是否溢出 2^256
    static func addOverflow(_ l: U256, _ r: U256) -> Bool {
        var carry: UInt64 = 0
        for i in 0..<8 {
            let s = UInt64(l.limb[i]) + UInt64(r.limb[i]) + carry
            carry = s >> 32
        }
        return carry != 0
    }

    /// 减法（要求 l ≥ r）
    static func - (l: U256, r: U256) -> U256 {
        var out = [UInt32](repeating: 0, count: 8)
        var borrow: UInt64 = 0
        for i in 0..<8 {
            let d = UInt64(l.limb[i]) &+ 0xffff_ffff + 1 - UInt64(r.limb[i]) - borrow
            out[i] = UInt32(d & 0xffff_ffff)
            borrow = d >> 32 == 0 ? 1 : 0
        }
        return U256(out)
    }

    /// self + y mod m（self,y < m；和 < 2m。溢 2^256 时补加 2^256-m 等价减 m）
    func modAdd(_ y: U256, modulus m: U256) -> U256 {
        let overflow = U256.addOverflow(self, y)
        let raw = self + y
        if overflow { return (raw + U256.negOf(m)).modReduceOnce(m) }
        return raw.modReduceOnce(m)
    }

    /// (self - y) mod m（self,y < m）
    func modSub(_ y: U256, modulus m: U256) -> U256 {
        if self >= y { return self - y }
        return m - (y - self)
    }

    /// 若 ≥ m 减一次
    func modReduceOnce(_ m: U256) -> U256 {
        if !(self < m) { return self - m }
        return self
    }

    /// 2^256 - m：按位取反 + 1
    static func negOf(_ m: U256) -> U256 {
        var out = [UInt32](repeating: 0, count: 8)
        var carry: UInt64 = 1
        for i in 0..<8 {
            let v = UInt64(~m.limb[i]) + carry
            out[i] = UInt32(v & 0xffff_ffff)
            carry = v >> 32
        }
        return U256(out)
    }

    /// 模乘（double-and-add 逐位扫描；SM2 签名单次点乘 ~256 轮 × 每轮若干 modMul，
    /// PC 端 Python 等价实现毫秒级，Swift 更快，无需优化）
    func modMul(_ y: U256, modulus m: U256) -> U256 {
        var result = U256.zero
        var base = self
        var x = y
        while !x.isZero {
            if x.limb[0] & 1 == 1 { result = result.modAdd(base, modulus: m) }
            base = base.modAdd(base, modulus: m)
            x = x.shr1()
        }
        return result
    }

    /// 模逆：费马小定理 a^(m-2)（m 素数；SM2 p/n 均素）
    func modInversePrime(_ m: U256) -> U256 {
        var result = U256.one
        var base = self
        var e = m - U256.one - U256.one
        while !e.isZero {
            if e.limb[0] & 1 == 1 { result = result.modMul(base, modulus: m) }
            base = base.modMul(base, modulus: m)
            e = e.shr1()
        }
        return result
    }

    func shr1() -> U256 {
        var out = [UInt32](repeating: 0, count: 8)
        for i in 0..<8 {
            let hi: UInt32 = i < 7 ? (limb[i+1] & 1) << 31 : 0
            out[i] = (limb[i] >> 1) | hi
        }
        return U256(out)
    }
}
