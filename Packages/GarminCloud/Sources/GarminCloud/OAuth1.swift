import CryptoKit
import Foundation

/// OAuth 1.0a request signing (RFC 5849), HMAC-SHA1, header placement.
public enum OAuth1 {
    public struct Credential: Codable, Equatable, Sendable {
        public let key: String
        public let secret: String
        public init(key: String, secret: String) {
            self.key = key
            self.secret = secret
        }
    }

    /// The `Authorization` header for `method` on `url`. Query items of `url` and the `form` fields of the
    /// body are part of the signature. `nonce` and `timestamp` are parameters so a known answer can be tested.
    public static func authorizationHeader(
        method: String, url: URL, form: [(String, String)] = [], consumer: Credential, token: Credential? = nil,
        nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""),
        timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> String {
        var oauth: [(String, String)] = [
            ("oauth_consumer_key", consumer.key), ("oauth_nonce", nonce),
            ("oauth_signature_method", "HMAC-SHA1"), ("oauth_timestamp", String(timestamp)), ("oauth_version", "1.0"),
        ]
        if let token { oauth.append(("oauth_token", token.key)) }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let query = (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        let all: [(String, String)] = oauth + query + form
        let encoded: [(String, String)] = all.map { (GarminHTTP.escape($0.0), GarminHTTP.escape($0.1)) }
        let sorted = encoded.sorted { (a: (String, String), b: (String, String)) in
            a.0 == b.0 ? a.1 < b.1 : a.0 < b.0
        }
        let parameters: String = sorted.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        var base = components
        base.query = nil
        base.fragment = nil
        let signatureBase = [method.uppercased(), GarminHTTP.escape(base.url!.absoluteString),
                             GarminHTTP.escape(parameters)].joined(separator: "&")
        let key = SymmetricKey(data: Data(
            "\(GarminHTTP.escape(consumer.secret))&\(GarminHTTP.escape(token?.secret ?? ""))".utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(signatureBase.utf8), using: key)
        oauth.append(("oauth_signature", Data(mac).base64EncodedString()))
        return "OAuth " + oauth.map { "\($0.0)=\"\(GarminHTTP.escape($0.1))\"" }.joined(separator: ", ")
    }
}
