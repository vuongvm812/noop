import XCTest
@testable import GarminCloud

final class AuthTests: XCTestCase {
    private typealias Reply = FakeTransport.Reply
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// The worked example of OAuth Core 1.0, appendix A.
    func testOAuth1KnownAnswer() {
        let header = OAuth1.authorizationHeader(
            method: "GET", url: URL(string: "http://photos.example.net/photos?file=vacation.jpg&size=original")!,
            consumer: .init(key: "dpf43f3p2l4k3l03", secret: "kd94hf93k423kf44"),
            token: .init(key: "nnch734d00sl2jdk", secret: "pfkkdhi9sl3r4s00"),
            nonce: "kllo9940pd9333jh", timestamp: 1_191_242_096)
        XCTAssertTrue(header.contains("oauth_signature=\"tR3%2BTy81lMeYAr%2FFid0kMTYa%2FWM%3D\""), header)
    }

    private func jwt(_ claims: String) -> String {
        "h." + Data(claims.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + ".s"
    }

    func testDIExchangeReadsExpiryAndClientFromTheToken() async throws {
        let access = jwt(#"{"exp":1800003600,"client_id":"CID"}"#)
        let transport = FakeTransport([Reply(body: #"{"access_token":"\#(access)","refresh_token":"R"}"#)])
        let auth = GarminAuth(transport: transport, now: { [now] in now })
        let tokens = try await auth.exchange(ticket: "ST-1")
        XCTAssertEqual(tokens.expiresAt, Date(timeIntervalSince1970: 1_800_003_600))
        XCTAssertEqual(tokens.grant, .di(clientId: "CID", refreshToken: "R"))
        XCTAssertTrue(transport.body(0).contains("service_ticket=ST-1"))
    }

    func testRefusedDIFallsBackToOAuth1() async throws {
        let transport = FakeTransport([
            Reply(status: 400), Reply(status: 401), Reply(status: 403),
            Reply(body: #"{"consumer_key":"CK","consumer_secret":"CS"}"#),
            Reply(body: "oauth_token=OT&oauth_token_secret=OS&mfa_token=MF"),
            Reply(body: #"{"access_token":"A","expires_in":3600}"#),
        ])
        let auth = GarminAuth(transport: transport, now: { [now] in now })
        let tokens = try await auth.exchange(ticket: "ST-1")
        XCTAssertEqual(tokens.accessToken, "A")
        XCTAssertEqual(tokens.grant, .oauth1(token: .init(key: "OT", secret: "OS"), mfaToken: "MF"))
        XCTAssertEqual(transport.path(4), "/oauth-service/oauth/preauthorized")
        XCTAssertTrue(transport.requests[4].value(forHTTPHeaderField: "Authorization")!.hasPrefix("OAuth "))
        XCTAssertEqual(transport.body(5), "audience=GARMIN_CONNECT_MOBILE_ANDROID_DI&mfa_token=MF")
    }

    func testOAuth1RefreshExchangesAgainWithoutTheAudience() async throws {
        let transport = FakeTransport([
            Reply(body: #"{"consumer_key":"CK","consumer_secret":"CS"}"#),
            Reply(body: #"{"access_token":"B","expires_in":100}"#),
        ])
        let old = GarminTokens(accessToken: "A", expiresAt: now, grant: .oauth1(token: .init(key: "k", secret: "s"), mfaToken: nil))
        let new = try await GarminAuth(transport: transport, now: { [now] in now }).refresh(old)
        XCTAssertEqual(new.accessToken, "B")
        XCTAssertEqual(new.expiresAt, now.addingTimeInterval(100))
        XCTAssertEqual(transport.body(1), "")
    }

    private func storage(expiresIn: Double) -> MemoryStorage {
        MemoryStorage(GarminTokens(accessToken: "OLD", expiresAt: now.addingTimeInterval(expiresIn),
                                   grant: .di(clientId: "C", refreshToken: "R")))
    }
    private var refreshReply: Reply { Reply(body: #"{"access_token":"NEW","expires_in":3600}"#) }
    private func api(_ transport: FakeTransport, _ storage: MemoryStorage, slept: Sleeps = Sleeps()) -> GarminAPI {
        GarminAPI(transport: transport, storage: storage, now: { [now] in now }, sleep: { slept.add($0) })
    }

    func testExpiredTokenIsRefreshedBeforeTheRequestAndSaved() async throws {
        let transport = FakeTransport([refreshReply, Reply(body: "[]")])
        let store = storage(expiresIn: 10)
        _ = try await api(transport, store).activities(from: "2026-01-01", to: "2026-01-02")
        XCTAssertEqual(transport.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer NEW")
        XCTAssertEqual(store.tokens?.grant, .di(clientId: "C", refreshToken: "R"))
        XCTAssertEqual(transport.requests[1].httpMethod, "GET")
    }

    func testRefreshLeavesASessionThatChangedMeanwhileAlone() async throws {
        let newer = GarminTokens(accessToken: "OTHER", expiresAt: now.addingTimeInterval(3600),
                                 grant: .di(clientId: "C", refreshToken: "R2"))
        for replacement in [newer, nil] {
            let fake = FakeTransport([refreshReply, Reply(body: "[]")])
            let store = storage(expiresIn: 10)
            let transport = MeanwhileTransport(inner: fake) { store.tokens = replacement }
            let api = GarminAPI(transport: transport, storage: store, now: { [now] in now })
            do {
                _ = try await api.activities(from: "a", to: "b")
                XCTAssertNotNil(replacement)
                XCTAssertEqual(fake.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer OTHER")
            } catch {
                XCTAssertNil(replacement)
                XCTAssertEqual(error as? GarminCloudError, .notSignedIn)
            }
            XCTAssertEqual(store.tokens, replacement)
        }
    }

    func testOneUnauthorizedRefreshesAndRetries() async throws {
        let transport = FakeTransport([Reply(status: 401), refreshReply, Reply(body: "[]")])
        _ = try await api(transport, storage(expiresIn: 3600)).vo2max(from: "2026-01-01", to: "2026-01-02")
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(transport.path(2), "/metrics-service/metrics/maxmet/daily/2026-01-01/2026-01-02")
    }

    func testASecondUnauthorizedGivesUp() async {
        let transport = FakeTransport([Reply(status: 401), refreshReply, Reply(status: 401)])
        do {
            _ = try await api(transport, storage(expiresIn: 3600)).vo2max(from: "a", to: "b")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GarminCloudError, .notSignedIn)
        }
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testRateLimitBacksOffThenGivesUp() async {
        let slept = Sleeps()
        let transport = FakeTransport([Reply(status: 429, headers: ["Retry-After": "7"]),
                                       Reply(status: 429), Reply(status: 429), Reply(status: 429)])
        do {
            _ = try await api(transport, storage(expiresIn: 3600), slept: slept).vo2max(from: "a", to: "b")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GarminCloudError, .rateLimited)
        }
        XCTAssertEqual(slept.values, [7, 4, 8])
    }

    func testSignedOutSendsNothing() async {
        let transport = FakeTransport([])
        do {
            _ = try await api(transport, MemoryStorage(nil)).activities(from: "a", to: "b")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GarminCloudError, .notSignedIn)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}

/// Runs `meanwhile` while each request is in flight.
struct MeanwhileTransport: GarminTransport {
    let inner: FakeTransport
    let meanwhile: @Sendable () -> Void

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        meanwhile()
        return try await inner.send(request)
    }
}

final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [Double] = []
    func add(_ v: Double) { lock.withLock { values.append(v) } }
}
