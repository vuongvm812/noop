import Foundation

public protocol GarminTokenStorage: Sendable {
    func load() -> GarminTokens?
    @discardableResult func save(_ tokens: GarminTokens) -> Bool
}

/// The read-only Connect API: GET requests only. It never uploads or changes anything at Garmin.
/// An actor, so one refresh at a time rewrites the stored tokens.
public actor GarminAPI {
    private let transport: any GarminTransport
    private let storage: any GarminTokenStorage
    private let auth: GarminAuth
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Double) async throws -> Void

    /// Retries after a 429 before giving up.
    static let maxRateLimitRetries = 3
    static let pageSize = 100
    static let maxPages = 50

    public init(transport: any GarminTransport, storage: any GarminTokenStorage,
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (Double) async throws -> Void = { seconds in
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                }) {
        self.transport = transport
        self.storage = storage
        self.now = now
        self.sleep = sleep
        self.auth = GarminAuth(transport: transport, now: now)
    }

    /// Every activity starting on the local days `from`...`to` ("yyyy-MM-dd").
    public func activities(from: String, to: String) async throws -> [GarminActivity] {
        var out: [GarminActivity] = []
        for page in 0..<Self.maxPages {
            let data = try await get("/activitylist-service/activities/search/activities", query: [
                ("start", String(page * Self.pageSize)), ("limit", String(Self.pageSize)),
                ("startDate", from), ("endDate", to),
            ])
            let parsed = try GarminParser.activities(data)
            out += parsed.activities
            if parsed.rowCount < Self.pageSize { break }
        }
        return out
    }

    /// The daily VO2max values on `from`...`to`.
    public func vo2max(from: String, to: String) async throws -> [GarminVo2maxDay] {
        try GarminParser.vo2max(try await get("/metrics-service/metrics/maxmet/daily/\(from)/\(to)"))
    }

    /// One activity's totals, time series, GPS track and laps: three requests, one after another.
    /// A missing time series or laps (404) is empty; a missing activity throws.
    public func activityDetail(id: Int64) async throws -> GarminActivityDetail {
        let base = "/activity-service/activity/\(id)"
        let summary = try GarminParser.summary(try await get(base))
        let details = try GarminParser.details(try await getPart(base + "/details", query: [
            ("maxChartSize", String(Self.maxChartSize)), ("maxPolylineSize", String(Self.maxPolylineSize)),
        ]))
        let laps = try GarminParser.laps(try await getPart(base + "/splits"))
        return GarminActivityDetail(summary: summary, series: details.series, track: details.track, laps: laps)
    }

    /// The most time-series rows and track points Garmin is asked for; it thins longer activities itself.
    static let maxChartSize = 2000
    static let maxPolylineSize = 4000

    /// `get`, with a 404 read as an empty answer.
    private func getPart(_ path: String, query: [(String, String)] = []) async throws -> Data {
        do {
            return try await get(path, query: query)
        } catch GarminCloudError.http(404) {
            return Data()
        }
    }

    private func get(_ path: String, query: [(String, String)] = []) async throws -> Data {
        guard var tokens = storage.load() else { throw GarminCloudError.notSignedIn }
        if tokens.isExpired(at: now()) { tokens = try await refresh(tokens) }
        var refreshed = false
        var rateLimited = 0
        while true {
            let request = GarminHTTP.request(GarminHTTP.url(GarminEndpoints.connectAPI + path, query), headers: [
                "Authorization": "Bearer \(tokens.accessToken)", "Accept": "application/json",
                "User-Agent": GarminUserAgent.api,
            ])
            let (data, response) = try await transport.send(request)
            let status = response.statusCode
            if status == 204 { return Data() }
            if (200..<300).contains(status) { return data }
            if status == 401 {
                if refreshed { throw GarminCloudError.notSignedIn }
                refreshed = true
                tokens = try await refresh(tokens)
                continue
            }
            if GarminHTTP.isRateLimit(status) {
                guard rateLimited < Self.maxRateLimitRetries else { throw GarminCloudError.rateLimited }
                let asked = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                try await sleep(min(60, max(1, asked ?? pow(2, Double(rateLimited + 1)))))
                rateLimited += 1
                continue
            }
            throw GarminCloudError.http(status)
        }
    }

    private func refresh(_ tokens: GarminTokens) async throws -> GarminTokens {
        // Its own task: Garmin rotates the refresh token, so a cancelled caller must not drop the answer.
        let new = try await Task { [auth] in try await auth.refresh(tokens) }.value
        // Signing out while the refresh was in flight must not bring the session back, and signing in again
        // must not have its session overwritten by the old one.
        guard let stored = storage.load() else { throw GarminCloudError.notSignedIn }
        // Not the whole value: a Date need not survive the storage's encoding bit for bit.
        guard stored.accessToken == tokens.accessToken, stored.grant == tokens.grant else { return stored }
        storage.save(new)
        return new
    }
}
