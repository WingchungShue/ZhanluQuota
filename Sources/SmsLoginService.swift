import Foundation
import CryptoKit
import CommonCrypto

// MARK: - 移动云短信登录服务（对齐 PC zhanlu_toolbox_v2.py §1.55 移动云部分）
// 四步：getAuthCode(RSA-A) → checkCode(AES-ECB 解密) → v1/login(HMAC-SHA1) → get-or-create(SM2)

/// 移动云短信登录的常量与低层密码学（全部对齐 PC 端实现）
enum SmsConstants {
    static let host = "ecloud.10086.cn"
    static let userAgent = "zhanlu/1.7.1"

    // RSA 公钥 A：加密 phone/secret（PKCS1 v1.5）
    static let pubkeyA = """
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAnqiA2qP9BNvKw5DnVnrBVBhd+5gJDVn3mDemCfq/AN1cdaHV57hQo6R1ufp45mOkSwLaJcTE82zFKmgKoEAKwD1SR10rp0xJC7x3yvx2FbpEsiW9TeZlvJdri1BYKUMS8OP8ykjHSJoy0oMaV6e95R2rsu4DEH7JuA9+Bt0sOoLewvHx/fs1e28tH+928uUEKdLug+cv/XTKjLudpLjiSMPZU6EHFqrUhA9zmEasOMmg9Dj0j4sChBooCeCGnh/pYHJaosH5amhlSQ8FnEG0BQBrQbZ+qhRH4LYyqGYN8grDNeSnPj7vPDcwiEm++85i5AngZfEMnGWZg5jYDhO9+QIDAQAB
    """

    // RSA 公钥 B：加密 v1/login 的 authorization
    static let pubkeyB = """
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAhxudxTewPgljUHEZHkusP7m3I+zA4/RGvuUMt6TtII/m4zwUOm/Y31zHBTmkCCt8k5vj9y+AmO0TsGmHooNQuMebakdmEWdcA5h7YAHHFbF2w5LcxIXjib08vgVpA+m3R5xPbLK+vfHe2aAX36b5nHReDNncY5vAl3U4CgIEBGPqyG67vJytRWqP+sfEdw5+m192Rf4SCGyiBzRmjiVlH3zeEBjdbOrkAnzKOVz6AHBl2q7LPLJKIzxjoAyhEp5qnDjHUFo5VZUgFwUOt83A/jbGMyzmjRoxBuvKcs9tBuorZyUwIsZN6E+rtQk2YqMPj4RkDsZ7LRmj6on8sN2rHQIDAQAB
    """

    // SM2 私钥（64 hex）= 浏览器长 sourceid
    static let sm2PrivateKey = "8d6ee90b3c4d299ae5abd655dbc3547c110ae8aeff1de18b0df241f215f90748"
}

// MARK: - 错误
enum SmsError: LocalizedError {
    case http(Int, String)
    case badResponse(String)
    case crypto(String)

    var errorDescription: String? {
        switch self {
        case .http(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .badResponse(let m): return m
        case .crypto(let m): return m
        }
    }
}

// MARK: - 凭证（checkCode 解密产物）
struct SmsCredential {
    var ak: String
    var sk: String
    var license: String
    var email: String
    var organization: String = "未配置"
    var team: String = "未配置"
}

// MARK: - 服务
enum SmsLoginService {

    // MARK: 低层 HTTPS POST（每次新连接，与 PC _mobile_api 一致）
    static func api(_ path: String, body: [String: Any]? = nil,
                    extraHeaders: [String: String] = [:], rawBody: Data? = nil) async throws -> [String: Any] {
        guard let url = URL(string: "https://\(SmsConstants.host)\(path)") else {
            throw SmsError.badResponse("URL 构造失败")
        }
        var req = URLRequest(url: url, timeoutInterval: 30)
        let hasBody = body != nil || rawBody != nil
        req.httpMethod = hasBody ? "POST" : "GET"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(SmsConstants.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("zhanlu_ide", forHTTPHeaderField: "plugin_type")
        req.setValue("1.7.1", forHTTPHeaderField: "plugin_version")
        req.setValue(UUID().uuidString, forHTTPHeaderField: "request")
        req.setValue("*/*", forHTTPHeaderField: "accept")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let rb = rawBody {
            req.httpBody = rb        // PC 同款原始串（含空格），签名与发送逐字节一致
        } else if let b = body {
            req.httpBody = try JSONSerialization.data(withJSONObject: b)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw SmsError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SmsError.badResponse("响应不是 JSON: \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
        }
        return obj
    }

    // MARK: RSA PKCS1 v1.5 加密（SecKey 不支持加密用 PKCS1v1.5，手写 padding + rsaEncryptionRaw）
    static func rsaEncryptPKCS1v15(pubkeyDER: Data, message: Data) throws -> String {
        // 手写 padding：00 02 || PS(非零随机 ≥8字节) || 00 || message，总长 256（RSA-2048）
        let k = 256
        guard message.count <= k - 11 else { throw SmsError.crypto("明文过长") }
        var ps = Data()
        while ps.count < k - message.count - 3 {
            let b = UInt8.random(in: 1...255)   // 非零
            ps.append(b)
        }
        var padded = Data([0x00, 0x02]) + ps + Data([0x00]) + message
        padded.removeFirst(0) // 保持前导 00
        // SecKey 需要 DER 公钥
        var err: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(pubkeyDER as CFData,
                                                [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                 kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary,
                                                &err) else {
            throw SmsError.crypto("公钥解析失败: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        // rsaEncryptionRaw = 不带 padding 的原始 RSA 运算（我们自己 padding 好了）
        guard let encrypted = SecKeyCreateEncryptedData(
            secKey, .rsaEncryptionRaw, padded as CFData, &err) as Data? else {
            throw SmsError.crypto("RSA 加密失败: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return encrypted.base64EncodedString()
    }

    /// PEM/DER base64（无头尾行）→ SecKey 用的 DER Data
    static func derFromBase64(_ b64: String) -> Data {
        let clean = b64.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: "")
        return Data(base64Encoded: clean) ?? Data()
    }

    /// X.509 SPKI → PKCS#1 DER（SecKeyCreateWithData 的 RSA 公钥要求 PKCS#1）
    /// 结构：SEQUENCE { SEQUENCE(alg) BIT STRING { 00 || PKCS#1 } }
    /// 长度字段支持多字节形式（0x82 后跟 2 字节）——首版 bug 就在这
    static func spkiToPKCS1(_ spki: Data) -> Data {
        func parseLen(_ d: Data, _ off: inout Int) -> Int {
            let b = d[off]; off += 1
            if b & 0x80 == 0 { return Int(b) }
            let n = Int(b & 0x7f)
            var v = 0
            for _ in 0..<n { v = (v << 8) | Int(d[off]); off += 1 }
            return v
        }
        var off = 0
        guard spki[off] == 0x30 else { return Data() }   // 外层 SEQUENCE tag
        off += 1
        _ = parseLen(spki, &off)                    // 外层 SEQUENCE 长度
        guard spki[off] == 0x30 else { return Data() }   // alg tag 0x30
        off += 1
        let algLen = parseLen(spki, &off)
        off += algLen                               // 跳过 AlgorithmIdentifier
        guard spki[off] == 0x03 else { return Data() }   // BIT STRING
        off += 1
        let bsLen = parseLen(spki, &off)
        let unused = Int(spki[off]); off += 1       // 未用位数（应为 0）
        guard unused == 0 else { return Data() }
        return spki.subdata(in: off..<off+bsLen-1)  // PKCS#1 SEQUENCE
    }

    // MARK: AES-128-ECB + PKCS7 解密（CommonCrypto）
    static func aesEcbDecrypt(key16: [UInt8], b64: String) throws -> String {
        guard let ct = Data(base64Encoded: b64), !ct.isEmpty else {
            throw SmsError.crypto("AES 密文 base64 无效")
        }
        let dataLen = ct.count
        let outCapacity = dataLen + 16
        var out = Data(count: outCapacity)
        var outLen = 0
        // 注意排他访问：闭包里捕获 out 的指针引用会与外部读写冲突，
        // 先拷贝出长度，闭包内只操作指针
        let status = out.withUnsafeMutableBytes { (ob: UnsafeMutableRawBufferPointer) -> OSStatus in
            ct.withUnsafeBytes { (cb: UnsafeRawBufferPointer) -> OSStatus in
                key16.withUnsafeBufferPointer { kb -> OSStatus in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), kb.baseAddress, 16,
                            nil, cb.baseAddress, dataLen,
                            ob.baseAddress, outCapacity, &outLen)
                }
            }
        }
        guard status == kCCSuccess else { throw SmsError.crypto("AES 解密失败 status=\(status)") }
        var plain = out.prefix(outLen)
        // PKCS7 unpad
        guard let pad = plain.last, (1...16).contains(Int(pad)) else {
            throw SmsError.crypto("PKCS7 padding 无效")
        }
        plain.removeLast(Int(pad))
        guard let s = String(data: plain, encoding: .utf8) else {
            throw SmsError.crypto("解密结果非 UTF-8")
        }
        return s
    }

    // MARK: SHA256 hex（canonical 摘要用）
    static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: HMAC-SHA1 hex（CommonCrypto CCHmac，无 CryptoKit 版本差异）
    static func hmacSha1Hex(key: String, data: String) -> String {
        var mac = [UInt8](repeating: 0, count: 20)   // SHA1 = 20 字节
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key, key.utf8.count,
               data, data.utf8.count, &mac)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: URL 编码（对齐 PC _urlquote(safe='')：严格编码，含:/=等）
    static func urlQuote(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "_.-~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: ① 发码
    static func sendCode(phone: String) async throws -> String {
        let secret = (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let phoneEnc = try rsaEncryptPKCS1v15(
            pubkeyDER: spkiToPKCS1(derFromBase64(SmsConstants.pubkeyA)),
            message: Data(phone.utf8))
        let secretEnc = try rsaEncryptPKCS1v15(
            pubkeyDER: spkiToPKCS1(derFromBase64(SmsConstants.pubkeyA)),
            message: Data(secret.utf8))
        let resp = try await api("/api/query/acepilot-h5/manager/code/getAuthCode",
            body: ["telephone": phoneEnc, "secret": secretEnc, "supportEcloudSpace": true])
        guard let state = resp["state"] as? String, state.lowercased() == "ok" else {
            throw SmsError.badResponse("发码失败: \(String(describing: resp).prefix(300))")
        }
        return secret
    }

    // MARK: ② 验码 + AES 解密凭证
    static func checkCode(phone: String, code: String, secret: String) async throws -> SmsCredential {
        let phoneEnc = try rsaEncryptPKCS1v15(
            pubkeyDER: spkiToPKCS1(derFromBase64(SmsConstants.pubkeyA)),
            message: Data(phone.utf8))
        let resp = try await api("/api/query/acepilot-h5/manager/code/checkCode",
            body: ["telephone": phoneEnc, "code": code])
        guard let b = resp["body"] as? [String: Any], b["ak"] != nil else {
            throw SmsError.badResponse("验证码校验失败: \(String(describing: resp).prefix(300))")
        }
        let key16 = Array(secret.utf8)
        guard key16.count == 16 else { throw SmsError.crypto("secret 必须 16 字符") }
        func dec(_ field: String) throws -> String {
            guard let v = b[field] as? String else { return "" }
            return try aesEcbDecrypt(key16: key16, b64: v)
        }
        var cred = SmsCredential(ak: try dec("ak"), sk: try dec("sk"),
                                 license: try dec("license"), email: try dec("email"))
        cred.organization = try dec("organization")
        cred.team = try dec("team")
        return cred
    }

    // MARK: ③ v1/login（RSA-B authorization + HMAC-SHA1 Signature）
    static func v1Login(_ cred: SmsCredential) async throws -> (organization: String, team: String) {
        let nonce = UUID().uuidString.lowercased()
        let ts = ISO8601Local.now()
        let auth = try rsaEncryptPKCS1v15(
            pubkeyDER: spkiToPKCS1(derFromBase64(SmsConstants.pubkeyB)),
            message: Data("\(Int(Date().timeIntervalSince1970 * 1000)):\(cred.license)".utf8))
        let canonical = "AccessKey=\(cred.ak)&SignatureMethod=HmacSHA1&SignatureNonce=\(nonce)"
            + "&SignatureVersion=V2.0&Timestamp=\(urlQuote(ts))"
            + "&Version=2016-12-05&authorization=\(urlQuote(auth))"
        let digest = sha256Hex(canonical)
        let hmacData = "POST\n%2Fapi%2Facepilot%2Fzhanlu%2Fv1%2Flogin\n" + digest
        let sig = hmacSha1Hex(key: "BC_SIGNATURE&" + cred.sk, data: hmacData)
        let transport = "AccessKey=\(cred.ak)&SignatureMethod=HmacSHA1&SignatureNonce=\(nonce)"
            + "&SignatureVersion=V2.0&Timestamp=\(ts)&Version=2016-12-05"
            + "&authorization=\(urlQuote(auth))&Signature=\(sig)"
        let resp = try await api("/api/acepilot/zhanlu/v1/login?" + transport, body: [:])
        guard let state = resp["state"] as? String, state.lowercased() == "ok" else {
            throw SmsError.badResponse("v1/login 失败: \(String(describing: resp).prefix(300))")
        }
        let body = resp["body"] as? [String: Any] ?? [:]
        let org = body["organization"] as? String ?? "未配置"
        let team = body["team"] as? String ?? "未配置"
        return (org, team)
    }

    // MARK: ④ get-or-create（SM2 签名）
    static func getOrCreate(_ cred: SmsCredential, org: String, team: String) async throws -> String {
        let bodyObj: [String: Any] = ["email": cred.email, "organization": org, "team": team]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
        var bodyJson = String(data: bodyData, encoding: .utf8) ?? "{}"
        // PC json.dumps(ensure_ascii=False) 默认分隔符是 ", " 和 ": "（带空格）！
        // msg 里的 body 串必须与 PC 逐字节一致，否则 SM3 不同 → 签名 401
        if bodyJson.contains("\n") { bodyJson = bodyJson.replacingOccurrences(of: "\n", with: "") }
        // JSONSerialization 已是紧凑格式（无空格），PC 是带空格 → 手动补
        // 逐键重建，模拟 python json.dumps(obj, ensure_ascii=False) 的输出：
        let pyStyle = "{\"email\": \"\(cred.email)\", \"organization\": \"\(org)\", \"team\": \"\(team)\"}"
        bodyJson = pyStyle
        let ts = String(Int(Date().timeIntervalSince1970))
        let nonce = (0..<32).map { _ in SmsConstants.randomAlnum() }.joined()
        let msg = "\(ts):\(nonce):\(bodyJson)"
        let digest = SM3.hashHex(msg)
        let sig = try SM2.sign(privateKeyHex: SmsConstants.sm2PrivateKey, digestHex: digest)
        // 请求体用 PC 同款带空格串发送（服务端验签重算 msg 也用它）
        let sendBody = pyStyle.data(using: .utf8)!
        let resp = try await api("/api/query/aigateway/user/api/v2/external/key/get-or-create",
            extraHeaders: ["x-auth-nonce": nonce, "x-auth-signature": sig, "x-auth-timestamp": ts],
            rawBody: sendBody)
        guard let code = resp["code"] as? Int, code == 200,
              let data = resp["data"] as? [String: Any], let key = data["key"] as? String else {
            // 诊断：把签名输入与输出打到错误里，便于 PC 端对拍定位
            throw SmsError.badResponse(
                "get-or-create 失败: \(String(describing: resp).prefix(200)) | "
                + "ts=\(ts) nonce=\(nonce) digest=\(digest) sig=\(String(sig.prefix(32)))... | "
                + "body=\(bodyJson.prefix(160))")
        }
        return key
    }

    // MARK: 完整链（验码成功后自动跑 ③④）
    static func finishLogin(_ cred: SmsCredential, phone: String) async throws -> String {
        // loginSpaces（失败不阻断，与 PC 一致）
        _ = try? await api("/api/query/acepilot-h5/manager/code/loginSpaces",
            body: ["telephone": (try? rsaEncryptPKCS1v15(
                pubkeyDER: spkiToPKCS1(derFromBase64(SmsConstants.pubkeyA)),
                message: Data(phone.utf8))) ?? ""])
        let (org, team) = try await v1Login(cred)
        var c = cred
        if org != "未配置" { c.organization = org }
        if team != "未配置" { c.team = team }
        return try await getOrCreate(c, org: c.organization, team: c.team)
    }
}

// MARK: - 辅助
extension SmsConstants {
    static let alnum = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    static func randomAlnum() -> String {
        String(alnum.randomElement()!)
    }
}

/// 本地时区 ISO8601（yyyy-MM-dd'T'HH:mm:ss'Z'，与 PC time.strftime 一致——
/// 注意 PC 用本地时间却标 Z，服务端容忍；保持同款行为）
enum ISO8601Local {
    static func now() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        f.timeZone = TimeZone.current
        return f.string(from: Date())
    }
}
