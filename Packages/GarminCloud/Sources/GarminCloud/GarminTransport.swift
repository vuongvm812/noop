import Foundation

/// The one seam to the network. A conforming type keeps cookies between calls: the SSO flow depends on them.
public protocol GarminTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// The hosts and identifiers the flow uses.
public enum GarminEndpoints {
    public static let sso = "https://sso.garmin.com/sso"
    public static let ssoEmbed = "https://sso.garmin.com/sso/embed"
    public static let connectAPI = "https://connectapi.garmin.com"
    public static let diToken = "https://diauth.garmin.com/di-oauth2-service/oauth/token"
    /// The OAuth1 consumer pair, fetched at run time as `garth` does (never shipped in the app).
    public static let oauthConsumer = "https://thegarth.s3.amazonaws.com/oauth_consumer.json"
}

/// Client identification strings. None carries anything about the user or the device.
public enum GarminUserAgent {
    public static let sso = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
    public static let oauth = "com.garmin.android.apps.connectmobile"
    public static let api = "GCM-iOS-5.22.1.4"
}

enum GarminHTTP {
    static func url(_ base: String, _ query: [(String, String)] = []) -> URL {
        let q = query.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
        return URL(string: q.isEmpty ? base : "\(base)?\(q)")!
    }

    /// RFC 3986 unreserved characters only, which is also what OAuth 1.0 requires.
    static func escape(_ s: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    static func request(_ url: URL, method: String = "GET", headers: [String: String] = [:],
                        body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = 30
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = body
        return r
    }

    static func form(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&").utf8)
    }

    static func isRateLimit(_ status: Int) -> Bool { status == 429 || status == 427 }
}
