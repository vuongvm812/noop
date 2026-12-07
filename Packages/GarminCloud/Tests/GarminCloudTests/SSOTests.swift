import XCTest
@testable import GarminCloud

final class SSOTests: XCTestCase {
    private typealias Reply = FakeTransport.Reply

    private func html(_ title: String, _ body: String = "") -> String {
        "<html><head><title>\(title)</title></head><body>\(body)</body></html>"
    }
    private func csrf(_ v: String) -> String { "<input type=\"hidden\" name=\"_csrf\" value=\"\(v)\" />" }
    private var signinPage: Reply { Reply(body: html("GARMIN Authentication Application", csrf("CSRF1"))) }
    private var successPage: Reply {
        Reply(body: html("Success", "<script>var response_url = \"https://sso.garmin.com/sso/embed?ticket=ST-123-abc-cas\";</script>"))
    }
    private var mfaPage: Reply { Reply(body: html("Enter MFA code for login", csrf("CSRF2"))) }

    func testSignInReturnsTheTicket() async throws {
        let transport = FakeTransport([Reply(), signinPage, successPage])
        let result = try await GarminSSO(transport: transport).signIn(email: "a@b.c", password: "p&w d")
        XCTAssertEqual(result, .ticket("ST-123-abc-cas"))
        XCTAssertEqual(transport.path(0), "/sso/embed")
        XCTAssertEqual(transport.path(2), "/sso/signin")
        XCTAssertEqual(transport.body(2), "username=a%40b.c&password=p%26w%20d&embed=true&_csrf=CSRF1")
    }

    func testMFABranchSubmitsTheCodeWithTheMFAPagesToken() async throws {
        let transport = FakeTransport([Reply(), signinPage, mfaPage, successPage])
        let sso = GarminSSO(transport: transport)
        guard case .mfaRequired(let challenge) = try await sso.signIn(email: "a", password: "b") else {
            return XCTFail("expected MFA")
        }
        XCTAssertEqual(challenge.csrf, "CSRF2")
        let ticket = try await sso.submitMFA(code: " 123456 ", challenge: challenge)
        XCTAssertEqual(ticket, "ST-123-abc-cas")
        XCTAssertEqual(transport.path(3), "/sso/verifyMFA/loginEnterMfaCode")
        XCTAssertEqual(transport.body(3), "mfa-code=123456&embed=true&_csrf=CSRF2&fromPage=setupEnterMfaCode")
    }

    func testEmailMFAWithoutASentCodeRequestsOne() async throws {
        let script = "<script>var mfaMethod = \"email\"; var customerGuid = \"G\"; var clientId = \"C\"; var locale = \"en\";</script>"
        let page = Reply(body: html("GARMIN Authentication Application", csrf("CSRF2") + script))
        let transport = FakeTransport([Reply(), signinPage, page, Reply()])
        let result = try await GarminSSO(transport: transport).signIn(email: "a", password: "b")
        guard case .mfaRequired = result else { return XCTFail("expected MFA") }
        XCTAssertEqual(transport.path(3), "/sso/verifyMFA/mfaCode")
    }

    func testWrongMFACodeKeepsAChallengeToRetry() async throws {
        let sso = GarminSSO(transport: FakeTransport([Reply(body: html("Enter MFA code", csrf("CSRF3")))]))
        do {
            _ = try await sso.submitMFA(code: "0", challenge: GarminMFAChallenge(csrf: "CSRF2", referer: "r"))
            XCTFail("expected an error")
        } catch GarminCloudError.mfaWrong(let again) {
            XCTAssertEqual(again.csrf, "CSRF3")
        }
    }

    func testTypedFailures() async {
        let cases: [([Reply], GarminCloudError)] = [
            ([Reply(), signinPage, signinPage], .badCredentials),
            ([Reply(), signinPage, Reply(status: 401, body: "")], .badCredentials),
            ([Reply(), signinPage, Reply(body: html("Account Locked"))], .accountLocked),
            ([Reply(), signinPage, Reply(status: 429)], .rateLimited),
            ([Reply(status: 427)], .rateLimited),
            ([Reply(), signinPage, Reply(body: html("Update your phone"))], .unexpectedPage("Update your phone")),
            ([Reply(), Reply(body: html("Maintenance"))], .unexpectedPage("Maintenance")),
            ([Reply(status: 503)], .http(503)),
        ]
        for (replies, expected) in cases {
            do {
                _ = try await GarminSSO(transport: FakeTransport(replies)).signIn(email: "a", password: "b")
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? GarminCloudError, expected)
            }
        }
    }
}
