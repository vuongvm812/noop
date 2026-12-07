import Foundation

/// The stored session. It holds tokens only, never the email or the password.
public struct GarminTokens: Codable, Equatable, Sendable {
    public enum Grant: Codable, Equatable, Sendable {
        /// DI OAuth2: refreshed with its own refresh token.
        case di(clientId: String, refreshToken: String)
        /// The OAuth1 token `garth` keeps (about a year); a new access token is exchanged from it.
        case oauth1(token: OAuth1.Credential, mfaToken: String?)
    }

    public var accessToken: String
    public var expiresAt: Date
    public var grant: Grant

    public init(accessToken: String, expiresAt: Date, grant: Grant) {
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.grant = grant
    }

    /// 60 s early, so a token is refreshed before a request rather than during it.
    public func isExpired(at now: Date) -> Bool { now >= expiresAt.addingTimeInterval(-60) }
}

/// Turns a service ticket into tokens and refreshes them.
///
/// Two exchanges exist. DI OAuth2 is the one current clients use; the OAuth1-preauthorized exchange is the
/// `garth` / `garmy` one, tried when DI refuses the ticket.
public struct GarminAuth: Sendable {
    private let transport: any GarminTransport
    private let now: @Sendable () -> Date

    public init(transport: any GarminTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    /// Tried in order, as `python-garminconnect` does.
    static let diClientIds = ["GARMIN_CONNECT_MOBILE_ANDROID_DI_2025Q2", "GARMIN_CONNECT_MOBILE_ANDROID_DI_2024Q4",
                              "GARMIN_CONNECT_MOBILE_ANDROID_DI"]
    private static let serviceTicketGrant = "https://connectapi.garmin.com/di-oauth2-service/oauth/grant/service_ticket"

    public func exchange(ticket: String) async throws -> GarminTokens {
        for clientId in Self.diClientIds {
            do {
                return try await di(clientId: clientId, fields: [
                    ("client_id", clientId), ("service_ticket", ticket), ("grant_type", Self.serviceTicketGrant),
                    ("service_url", GarminEndpoints.ssoEmbed),
                ])
            } catch GarminCloudError.rateLimited {
                throw GarminCloudError.rateLimited
            } catch is GarminCloudError {
                continue
            }
        }
        return try await oauth1Exchange(ticket: ticket)
    }

    public func refresh(_ tokens: GarminTokens) async throws -> GarminTokens {
        switch tokens.grant {
        case let .di(clientId, refreshToken):
            return try await di(clientId: clientId, previousRefresh: refreshToken, fields: [
                ("grant_type", "refresh_token"), ("client_id", clientId), ("refresh_token", refreshToken),
            ])
        case let .oauth1(token, mfaToken):
            return try await oauth2(consumer: try await consumer(), token: token, mfaToken: mfaToken, initial: false)
        }
    }

    // MARK: DI OAuth2

    private func di(clientId: String, previousRefresh: String? = nil,
                    fields: [(String, String)]) async throws -> GarminTokens {
        let request = GarminHTTP.request(
            GarminHTTP.url(GarminEndpoints.diToken), method: "POST",
            headers: ["Authorization": "Basic " + Data("\(clientId):".utf8).base64EncodedString(),
                      "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json",
                      "Cache-Control": "no-cache", "User-Agent": GarminUserAgent.api],
            body: GarminHTTP.form(fields))
        let json = try await object(request)
        guard let access = json["access_token"] as? String,
              let refresh = (json["refresh_token"] as? String) ?? previousRefresh else {
            throw GarminCloudError.invalidResponse
        }
        let claims = Self.jwtClaims(access)
        let expires = (claims["exp"] as? Double).map { Date(timeIntervalSince1970: $0) }
            ?? now().addingTimeInterval((json["expires_in"] as? Double) ?? 3600)
        return GarminTokens(accessToken: access, expiresAt: expires,
                            grant: .di(clientId: (claims["client_id"] as? String) ?? clientId, refreshToken: refresh))
    }

    static func jwtClaims(_ jwt: String) -> [String: Any] {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return [:] }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: OAuth1 → OAuth2

    private func consumer() async throws -> OAuth1.Credential {
        let json = try await object(GarminHTTP.request(GarminHTTP.url(GarminEndpoints.oauthConsumer),
                                                       headers: ["User-Agent": GarminUserAgent.oauth]))
        guard let key = json["consumer_key"] as? String, let secret = json["consumer_secret"] as? String else {
            throw GarminCloudError.invalidResponse
        }
        return OAuth1.Credential(key: key, secret: secret)
    }

    private func oauth1Exchange(ticket: String) async throws -> GarminTokens {
        let consumer = try await consumer()
        let url = GarminHTTP.url(GarminEndpoints.connectAPI + "/oauth-service/oauth/preauthorized", [
            ("ticket", ticket), ("login-url", GarminEndpoints.ssoEmbed), ("accepts-mfa-tokens", "true"),
        ])
        let body = try await data(GarminHTTP.request(url, headers: [
            "User-Agent": GarminUserAgent.oauth,
            "Authorization": OAuth1.authorizationHeader(method: "GET", url: url, consumer: consumer),
        ]))
        var form: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { form[kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
        }
        guard let key = form["oauth_token"], let secret = form["oauth_token_secret"] else {
            throw GarminCloudError.invalidResponse
        }
        return try await oauth2(consumer: consumer, token: OAuth1.Credential(key: key, secret: secret),
                                mfaToken: form["mfa_token"], initial: true)
    }

    private func oauth2(consumer: OAuth1.Credential, token: OAuth1.Credential, mfaToken: String?,
                        initial: Bool) async throws -> GarminTokens {
        let url = GarminHTTP.url(GarminEndpoints.connectAPI + "/oauth-service/oauth/exchange/user/2.0")
        var fields: [(String, String)] = initial ? [("audience", "GARMIN_CONNECT_MOBILE_ANDROID_DI")] : []
        if let mfaToken { fields.append(("mfa_token", mfaToken)) }
        let json = try await object(GarminHTTP.request(url, method: "POST", headers: [
            "User-Agent": GarminUserAgent.oauth, "Content-Type": "application/x-www-form-urlencoded",
            "Authorization": OAuth1.authorizationHeader(method: "POST", url: url, form: fields,
                                                        consumer: consumer, token: token),
        ], body: GarminHTTP.form(fields)))
        guard let access = json["access_token"] as? String, let expiresIn = json["expires_in"] as? Double else {
            throw GarminCloudError.invalidResponse
        }
        return GarminTokens(accessToken: access, expiresAt: now().addingTimeInterval(expiresIn),
                            grant: .oauth1(token: token, mfaToken: mfaToken))
    }

    // MARK: Transport

    private func data(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.send(request)
        if GarminHTTP.isRateLimit(response.statusCode) { throw GarminCloudError.rateLimited }
        // 400 / 401 is Garmin rejecting the grant: only a new sign-in recovers.
        if response.statusCode == 400 || response.statusCode == 401 { throw GarminCloudError.notSignedIn }
        guard (200..<300).contains(response.statusCode) else { throw GarminCloudError.http(response.statusCode) }
        return data
    }

    private func object(_ request: URLRequest) async throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: try await data(request)) as? [String: Any] else {
            throw GarminCloudError.invalidResponse
        }
        return json
    }
}
