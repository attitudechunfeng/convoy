import Foundation
import CryptoKit

/// 网页推送（RFC 8291 加密 + RFC 8292 VAPID 签名）：Mac 自己把通知发给苹果的推送服务器，中继看不到内容
enum WebPush {
    struct Subscription: Codable, Equatable {
        let endpoint: String
        let p256dh: String   // base64url，手机端的公钥（65 字节未压缩点）
        let auth: String     // base64url，16 字节
        var added = Date()
    }

    enum PushError: Error { case badSubscription, gone, http(Int, String) }

    /// 发一条推送。返回 .gone 时说明这个订阅失效了（手机删了应用或关了通知），应当删掉
    static func send(_ sub: Subscription, payload: Data, vapid: P256.Signing.PrivateKey, subject: String) async throws {
        guard let url = URL(string: sub.endpoint), let host = url.host, url.scheme == "https",
              let ua = Data(base64url: sub.p256dh), let authSecret = Data(base64url: sub.auth),
              let uaKey = try? P256.KeyAgreement.PublicKey(x963Representation: ua) else { throw PushError.badSubscription }
        let body = try encrypt(payload, uaPublic: ua, uaKey: uaKey, authSecret: authSecret)
        let aud = "https://" + host + (url.port.map { ":\($0)" } ?? "")
        let jwt = try vapidJWT(aud: aud, subject: subject, key: vapid)
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("vapid t=\(jwt), k=\(vapid.publicKey.x963Representation.base64url)", forHTTPHeaderField: "Authorization")
        req.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("86400", forHTTPHeaderField: "TTL")
        req.setValue("high", forHTTPHeaderField: "Urgency")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 || code == 410 { throw PushError.gone }
        guard (200..<300).contains(code) else { throw PushError.http(code, String(decoding: data.prefix(300), as: UTF8.self)) }
    }

    /// RFC 8291：aes128gcm 内容编码，单个记录
    static func encrypt(_ plain: Data, uaPublic: Data, uaKey: P256.KeyAgreement.PublicKey, authSecret: Data) throws -> Data {
        let asKey = P256.KeyAgreement.PrivateKey()
        let asPublic = asKey.publicKey.x963Representation
        let shared = try asKey.sharedSecretFromKeyAgreement(with: uaKey)
        let keyInfo = Data("WebPush: info\0".utf8) + uaPublic + asPublic
        let ikm = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: authSecret, sharedInfo: keyInfo, outputByteCount: 32)
        var salt = Data(count: 16)
        salt.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        let cek = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        let sealed = try AES.GCM.seal(plain + Data([2]), using: cek, nonce: AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }))
        var rs = UInt32(4096).bigEndian
        return salt + Data(bytes: &rs, count: 4) + Data([UInt8(asPublic.count)]) + asPublic + sealed.ciphertext + sealed.tag
    }

    static func vapidJWT(aud: String, subject: String, key: P256.Signing.PrivateKey) throws -> String {
        let header = Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8).base64url
        let claims: [String: Any] = ["aud": aud, "exp": Int(Date().timeIntervalSince1970) + 12 * 3600, "sub": subject]
        let body = try JSONSerialization.data(withJSONObject: claims, options: .withoutEscapingSlashes).base64url
        let input = header + "." + body
        let sig = try key.signature(for: Data(input.utf8)).rawRepresentation
        return input + "." + sig.base64url
    }
}

extension Data {
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64url s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
}
