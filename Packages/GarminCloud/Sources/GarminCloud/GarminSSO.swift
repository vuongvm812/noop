import Foundation

/// What is needed to submit a verification code for a sign-in that is waiting on one.
public struct GarminMFAChallenge: Equatable, Sendable {
    public let csrf: String
    public let referer: String
    public init(csrf: String, referer: String) {
        self.csrf = csrf
        self.referer = referer
    }
}

public enum GarminSignInResult: Equatable, Sendable {
    /// A single-use service ticket, ready for `GarminAuth.exchange(ticket:)`.
    case ticket(String)
    case mfaRequired(GarminMFAChallenge)
}

/// The SSO "embed widget" sign-in: embed page (cookies) → sign-in page (CSRF) → credentials → ticket,
/// with the MFA branch. The password is passed straight into one POST body and is never retained.
/// One instance and its transport (cookie jar) must live from `signIn` through `submitMFA`.
public struct GarminSSO: Sendable {
    private let transport: any GarminTransport

    public init(transport: any GarminTransport) { self.transport = transport }

    private static let embedQuery: [(String, String)] = [
        ("id", "gauth-widget"), ("embedWidget", "true"), ("gauthHost", GarminEndpoints.sso),
    ]
    private static let signinQuery: [(String, String)] = {
        let e = GarminEndpoints.ssoEmbed
        return [("id", "gauth-widget"), ("embedWidget", "true"), ("gauthHost", e), ("service", e), ("source", e),
                ("redirectAfterAccountLoginUrl", e), ("redirectAfterAccountCreationUrl", e)]
    }()
    private static var signinURL: URL { GarminHTTP.url(GarminEndpoints.sso + "/signin", signinQuery) }

    public func signIn(email: String, password: String) async throws -> GarminSignInResult {
        let embed = GarminHTTP.url(GarminEndpoints.ssoEmbed, Self.embedQuery)
        _ = try await page(embed, referer: nil)
        let form = try await page(Self.signinURL, referer: embed.absoluteString)
        guard let csrf = SSOPage.csrf(form.html) else { throw GarminCloudError.unexpectedPage(SSOPage.title(form.html)) }

        let answer = try await page(Self.signinURL, referer: Self.signinURL.absoluteString, body: GarminHTTP.form([
            ("username", email), ("password", password), ("embed", "true"), ("_csrf", csrf),
        ]))
        switch SSOPage.classify(answer.html, status: answer.status) {
        case .success(let ticket): return .ticket(ticket)
        case .mfa(let csrf):
            try await requestCodeIfNeeded(answer.html)
            return .mfaRequired(GarminMFAChallenge(csrf: csrf, referer: Self.signinURL.absoluteString))
        case .locked: throw GarminCloudError.accountLocked
        case .badCredentials, .signInForm: throw GarminCloudError.badCredentials
        case .unknown(let title): throw GarminCloudError.unexpectedPage(title)
        }
    }

    /// Submit the verification code; returns the service ticket.
    public func submitMFA(code: String, challenge: GarminMFAChallenge) async throws -> String {
        let url = GarminHTTP.url(GarminEndpoints.sso + "/verifyMFA/loginEnterMfaCode", Self.signinQuery)
        let answer = try await page(url, referer: challenge.referer, body: GarminHTTP.form([
            ("mfa-code", code.trimmingCharacters(in: .whitespacesAndNewlines)), ("embed", "true"),
            ("_csrf", challenge.csrf), ("fromPage", "setupEnterMfaCode"),
        ]))
        switch SSOPage.classify(answer.html, status: answer.status) {
        case .success(let ticket): return ticket
        case .locked: throw GarminCloudError.accountLocked
        case .mfa(let csrf):
            throw GarminCloudError.mfaWrong(GarminMFAChallenge(csrf: csrf, referer: url.absoluteString))
        case .badCredentials, .signInForm:
            throw GarminCloudError.mfaWrong(GarminMFAChallenge(
                csrf: SSOPage.csrf(answer.html) ?? challenge.csrf, referer: url.absoluteString))
        case .unknown(let title): throw GarminCloudError.unexpectedPage(title)
        }
    }

    /// Email / SMS accounts whose code was not sent by the credential POST need one request for it, the same
    /// call the page's "Request a new code" link makes.
    private func requestCodeIfNeeded(_ html: String) async throws {
        let vars = SSOPage.scriptVariables(html)
        let method = (vars["mfaMethod"] ?? "").lowercased()
        guard method == "email" || method == "sms", (vars["codeSentTo"] ?? "").isEmpty else { return }
        let body = try JSONSerialization.data(withJSONObject: [
            "customerGuid": vars["customerGuid"] ?? "", "mfaMethod": vars["mfaMethod"] ?? "",
            "locale": vars["locale"] ?? "",
        ])
        let request = GarminHTTP.request(
            GarminHTTP.url(GarminEndpoints.sso + "/verifyMFA/mfaCode", [("clientId", vars["clientId"] ?? "")]),
            method: "POST",
            headers: ["User-Agent": GarminUserAgent.sso, "Content-Type": "application/json",
                      "Accept": "application/json, text/plain, */*", "Referer": Self.signinURL.absoluteString],
            body: body)
        let (_, response) = try await transport.send(request)
        if GarminHTTP.isRateLimit(response.statusCode) { throw GarminCloudError.rateLimited }
    }

    private func page(_ url: URL, referer: String?, body: Data? = nil) async throws -> (html: String, status: Int) {
        var headers = ["User-Agent": GarminUserAgent.sso,
                       "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                       "Accept-Language": "en-US,en;q=0.9"]
        if let referer { headers["Referer"] = referer }
        if body != nil { headers["Content-Type"] = "application/x-www-form-urlencoded" }
        let (data, response) = try await transport.send(
            GarminHTTP.request(url, method: body == nil ? "GET" : "POST", headers: headers, body: body))
        let status = response.statusCode
        if GarminHTTP.isRateLimit(status) || status == 403 { throw GarminCloudError.rateLimited }
        // A 401 carries a page worth classifying (bad credentials); anything else non-2xx is a server fault.
        guard (200..<300).contains(status) || status == 401 else { throw GarminCloudError.http(status) }
        return (String(decoding: data, as: UTF8.self), status)
    }
}

/// Parsing of the SSO HTML pages.
enum SSOPage {
    enum Kind: Equatable {
        case success(String)
        case mfa(String)
        case locked
        case badCredentials
        case signInForm
        case unknown(String)
    }

    static func firstGroup(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    static func csrf(_ html: String) -> String? { firstGroup(#"name="_csrf"\s+value="(.+?)""#, in: html) }

    static func title(_ html: String) -> String {
        (firstGroup(#"<title>([^<]*)</title>"#, in: html) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func ticket(_ html: String) -> String? { firstGroup(#"\?ticket=(ST-[^"&\s\\]+)"#, in: html) }

    /// The inline `var name = "value";` pairs the MFA page declares.
    static func scriptVariables(_ html: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let re = try? NSRegularExpression(
            pattern: #"var\s+(customerGuid|mfaMethod|locale|clientId|codeSentTo)\s*=\s*"([^"]*)"\s*;"#) else { return out }
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let k = Range(m.range(at: 1), in: html), let v = Range(m.range(at: 2), in: html) else { continue }
            out[String(html[k])] = String(html[v])
        }
        return out
    }

    static func classify(_ html: String, status: Int) -> Kind {
        let title = title(html)
        let t = title.lowercased()
        if title == "Success", let ticket = ticket(html) { return .success(ticket) }
        let body = html.lowercased()
        if t.contains("locked") || body.contains("account has been locked") || body.contains("account is locked") {
            return .locked
        }
        // The MFA page can share the sign-in page's title, so its script variables count too.
        if t.contains("mfa") || !(scriptVariables(html)["mfaMethod"] ?? "").isEmpty, let csrf = csrf(html) {
            return .mfa(csrf)
        }
        if status == 401 || t.contains("invalid") || t.contains("incorrect") || body.contains("invalid sign in") {
            return .badCredentials
        }
        if t.contains("authentication application") || t.contains("sign in") { return .signInForm }
        return .unknown(title)
    }
}
