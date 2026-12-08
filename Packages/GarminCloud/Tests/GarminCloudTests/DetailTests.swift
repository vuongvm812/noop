import XCTest
@testable import GarminCloud

/// Fixtures carry the shape of the three detail answers with invented values.
final class DetailTests: XCTestCase {
    private let summaryJSON = """
    {"activityId":42,"activityName":"ignored","activityTypeDTO":{"typeKey":"running"},
     "summaryDTO":{"startTimeGMT":"2026-01-08T07:10:00.0","distance":5012.5,"duration":1800.2,
       "averageHR":151.0,"maxHR":176.0,"calories":402.0,"averageSpeed":2.78,"averageRunCadence":168.4,
       "averagePower":240.0,"elevationGain":31.0,"elevationLoss":29.0,"trainingEffect":3.2,
       "anaerobicTrainingEffect":0.6}}
    """

    private let detailsJSON = """
    {"activityId":42,"measurementCount":6,
     "metricDescriptors":[
       {"metricsIndex":2,"key":"directHeartRate","unit":{"key":"bpm"}},
       {"metricsIndex":0,"key":"directTimestamp","unit":{"key":"gmt"}},
       {"metricsIndex":1,"key":"directSpeed"},
       {"metricsIndex":3,"key":"directDoubleCadence"},
       {"metricsIndex":4,"key":"directRunCadence"},
       {"metricsIndex":5,"key":"directElevation"},
       {"metricsIndex":6,"key":"directPower"}],
     "activityDetailMetrics":[
       {"metrics":[1767856200000.0,2.5,140.0,166.0,83.0,12.0,230.0]},
       {"metrics":[1767856201000.0,2.9,null,null,85.0,12.5,null]},
       {"metrics":[null,2.9,150.0,170.0,85.0,12.5,250.0]}],
     "geoPolylineDTO":{"polyline":[
       {"lat":10.5,"lon":106.5,"altitude":null,"time":1767856200000,"valid":true},
       {"lat":0.0,"lon":0.0,"time":1767856200500,"valid":true},
       {"lat":10.6,"lon":106.6,"time":1767856200700,"valid":false},
       {"lat":10.5001,"lon":106.5002,"altitude":13.0,"time":1767856201000,"valid":true}]}}
    """

    private let splitsJSON = """
    {"activityId":42,"lapDTOs":[
      {"startTimeGMT":"2026-01-08T07:15:00.0","duration":295.0,"distance":1000.0,"averageHR":152.0,
       "maxHR":160.0,"averageRunCadence":170.0,"averagePower":245.0,"elevationGain":5.0,"elevationLoss":2.0},
      {"startTimeGMT":"2026-01-08T07:10:00.0","duration":300.0,"distance":1000.0},
      {"duration":10.0}]}
    """

    func testSummaryReadsTheTotals() throws {
        let s = try GarminParser.summary(Data(summaryJSON.utf8))
        XCTAssertEqual(s, GarminActivitySummary(
            distanceM: 5012.5, durationS: 1800.2, avgHr: 151, maxHr: 176, calories: 402, avgSpeedMps: 2.78,
            avgCadence: 168.4, avgPowerW: 240, ascentM: 31, descentM: 29, aerobicTE: 3.2, anaerobicTE: 0.6))
    }

    func testDetailsMapColumnsByDescriptorAndKeepValidFixes() throws {
        let d = try GarminParser.details(Data(detailsJSON.utf8))
        XCTAssertEqual(d.series, [
            GarminActivityPoint(ts: 1_767_856_200, hr: 140, speedMps: 2.5, cadence: 166, elevationM: 12,
                                powerW: 230),
            // No total cadence on this row: the per-leg value doubles.
            GarminActivityPoint(ts: 1_767_856_201, speedMps: 2.9, cadence: 170, elevationM: 12.5),
        ])
        XCTAssertEqual(d.track, [
            GarminTrackPoint(lat: 10.5, lon: 106.5, elevationM: 12, tMs: 1_767_856_200_000),
            GarminTrackPoint(lat: 10.5001, lon: 106.5002, elevationM: 13, tMs: 1_767_856_201_000),
        ])
    }

    func testTrackFallsBackToTheSeriesPositions() throws {
        let json = """
        {"metricDescriptors":[{"metricsIndex":0,"key":"directTimestamp"},
          {"metricsIndex":1,"key":"directLatitude"},{"metricsIndex":2,"key":"directLongitude"}],
         "activityDetailMetrics":[{"metrics":[1767856200000,10.5,106.5]}]}
        """
        XCTAssertEqual(try GarminParser.details(Data(json.utf8)).track,
                       [GarminTrackPoint(lat: 10.5, lon: 106.5, tMs: 1_767_856_200_000)])
    }

    func testIndoorActivityHasASeriesAndNoTrack() throws {
        let json = """
        {"metricDescriptors":[{"metricsIndex":0,"key":"directTimestamp"},
          {"metricsIndex":1,"key":"directHeartRate"},{"metricsIndex":2,"key":"directBikeCadence"}],
         "activityDetailMetrics":[{"metrics":[1767856200000,120,85]}],"geoPolylineDTO":null}
        """
        let d = try GarminParser.details(Data(json.utf8))
        XCTAssertEqual(d.series, [GarminActivityPoint(ts: 1_767_856_200, hr: 120, cadence: 85)])
        XCTAssertTrue(d.track.isEmpty)
    }

    func testLapsAreOrderedAndUnusableOnesSkipped() throws {
        let laps = try GarminParser.laps(Data(splitsJSON.utf8))
        XCTAssertEqual(laps, [
            GarminLap(startTs: 1_767_856_200, durationS: 300, distanceM: 1000),
            GarminLap(startTs: 1_767_856_500, durationS: 295, distanceM: 1000, avgHr: 152, maxHr: 160,
                      avgCadence: 170, avgPowerW: 245, ascentM: 5, descentM: 2),
        ])
    }

    func testMissingEverythingIsEmptyNotAnError() throws {
        for data in [Data(), Data("{}".utf8)] {
            XCTAssertEqual(try GarminParser.summary(data), GarminActivitySummary())
            XCTAssertTrue(try GarminParser.laps(data).isEmpty)
            let d = try GarminParser.details(data)
            XCTAssertTrue(d.series.isEmpty && d.track.isEmpty)
        }
        XCTAssertThrowsError(try GarminParser.details(Data("<html>".utf8)))
    }

    func testDetailIsThreeGETsSurvivingRateLimitAndExpiredToken() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = FakeTransport([
            .init(status: 429, headers: ["Retry-After": "2"]),
            .init(body: summaryJSON),
            .init(status: 401),
            .init(body: #"{"access_token":"NEW","expires_in":3600}"#),
            .init(body: detailsJSON),
            .init(body: splitsJSON),
        ])
        let slept = Slept()
        let storage = MemoryStorage(liveTokens(now))
        let api = GarminAPI(transport: transport, storage: storage, now: { now }, sleep: { slept.add($0) })
        let detail = try await api.activityDetail(id: 42)
        XCTAssertEqual(slept.seconds, [2])
        XCTAssertEqual(detail.laps.count, 2)
        XCTAssertEqual(detail.track.count, 2)
        XCTAssertEqual(detail.summary.ascentM, 31)
        // Request 3 is the token refresh; every other one is a read.
        let reads = [0, 1, 2, 4, 5]
        XCTAssertEqual(transport.requests.count, 6)
        XCTAssertEqual(reads.map(transport.path), [
            "/activity-service/activity/42", "/activity-service/activity/42",
            "/activity-service/activity/42/details", "/activity-service/activity/42/details",
            "/activity-service/activity/42/splits",
        ])
        XCTAssertEqual(transport.requests[4].url?.query, "maxChartSize=2000&maxPolylineSize=4000")
        XCTAssertTrue(reads.allSatisfy { transport.requests[$0].httpMethod == "GET" })
        XCTAssertEqual(transport.requests[4].value(forHTTPHeaderField: "Authorization"), "Bearer NEW")
        XCTAssertEqual(storage.tokens?.accessToken, "NEW")
    }

    func testAMissingPartIsEmptyButAMissingActivityThrows() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func detail(_ replies: [FakeTransport.Reply]) async throws -> GarminActivityDetail {
            try await GarminAPI(transport: FakeTransport(replies), storage: MemoryStorage(liveTokens(now)),
                                now: { now }).activityDetail(id: 42)
        }
        let noSeries = try await detail([.init(body: summaryJSON), .init(status: 404), .init(body: splitsJSON)])
        XCTAssertTrue(noSeries.series.isEmpty && noSeries.track.isEmpty)
        XCTAssertEqual(noSeries.laps.count, 2)
        XCTAssertEqual(noSeries.summary.ascentM, 31)

        let noLaps = try await detail([.init(body: summaryJSON), .init(body: detailsJSON), .init(status: 404)])
        XCTAssertTrue(noLaps.laps.isEmpty)
        XCTAssertEqual(noLaps.series.count, 2)

        for (replies, status) in [
            ([FakeTransport.Reply(status: 404)], 404),
            ([.init(body: summaryJSON), .init(status: 500)], 500),
            ([.init(body: summaryJSON), .init(body: detailsJSON), .init(status: 500)], 500),
        ] {
            do {
                _ = try await detail(replies)
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? GarminCloudError, .http(status))
            }
        }
    }

    func testACrawlingSpeedReadsAsStandingStill() throws {
        let summary = #"{"summaryDTO":{"averageSpeed":1e-300}}"#
        XCTAssertEqual(try GarminParser.summary(Data(summary.utf8)).avgSpeedMps, 0)
        let details = """
        {"metricDescriptors":[{"metricsIndex":0,"key":"directTimestamp"},{"metricsIndex":1,"key":"directSpeed"}],
         "activityDetailMetrics":[{"metrics":[1767856200000,1e-300]},{"metrics":[1767856201000,0.099]},
           {"metrics":[1767856202000,0.1]}]}
        """
        XCTAssertEqual(try GarminParser.details(Data(details.utf8)).series.map(\.speedMps), [0, 0, 0.1])
    }

    /// Laps are persisted as JSON: renaming a field would orphan what is already stored.
    func testStoredLapJSONKeepsItsFieldNames() throws {
        let json = """
        {"startTs":1767856200,"durationS":295.5,"distanceM":1000,"avgHr":152,"maxHr":160,"avgCadence":170,
         "avgPowerW":245,"ascentM":5,"descentM":2}
        """
        XCTAssertEqual(try JSONDecoder().decode(GarminLap.self, from: Data(json.utf8)), GarminLap(
            startTs: 1_767_856_200, durationS: 295.5, distanceM: 1000, avgHr: 152, maxHr: 160, avgCadence: 170,
            avgPowerW: 245, ascentM: 5, descentM: 2))
    }

    private func liveTokens(_ now: Date) -> GarminTokens {
        GarminTokens(accessToken: "a", expiresAt: now.addingTimeInterval(3600),
                     grant: .di(clientId: "c", refreshToken: "r"))
    }
}

private final class Slept: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var seconds: [Double] = []
    func add(_ s: Double) { lock.withLock { seconds.append(s) } }
}
