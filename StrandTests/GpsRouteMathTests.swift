import XCTest
import Foundation
import WhoopStore
@testable import Strand

/// Pins the Apple GPS workout recorder's pure pieces (#524): distance accumulation, the precision-5
/// polyline codec (which must round-trip AND match Android `RouteMath` byte-for-byte so a route is
/// cross-platform), the untrusted-fix `TrackFilter` gate, and the stored-route round-trip.
/// All pure / UserDefaults-backed — no CoreLocation — so they run headless, mirroring the Android
/// `RouteMathTest` case for case.
final class GpsRouteMathTests: XCTestCase {

    // Two points ~451 m apart near the Thames (the SAME fixtures Android `RouteMathTest` uses).
    private let a = RouteMath.LatLng(51.5033, -0.1196)
    private let b = RouteMath.LatLng(51.5007, -0.1246)

    // MARK: - Distance + pace (Android parity)

    func testHaversineKnownDistance() {
        XCTAssertEqual(RouteMath.haversineMeters(a, b), 451.0, accuracy: 20.0)
    }

    func testTotalDistanceSumsSegments() {
        let total = RouteMath.totalMeters([a, b, a])
        XCTAssertEqual(total, RouteMath.haversineMeters(a, b) * 2, accuracy: 1.0)
    }

    func testTotalDistanceEmptyOrSingleIsZero() {
        XCTAssertEqual(RouteMath.totalMeters([]), 0.0, accuracy: 0.0)
        XCTAssertEqual(RouteMath.totalMeters([a]), 0.0, accuracy: 0.0)
    }

    /// Distance accumulation as the recorder folds in fixes: a 4-point track's total equals the sum of
    /// its consecutive legs (the exact thing `GpsWorkoutRecorder.ingest` recomputes per batch).
    func testDistanceAccumulatesAcrossGrowingTrack() {
        let c = RouteMath.LatLng(51.4995, -0.1357)
        let d = RouteMath.LatLng(51.4980, -0.1400)
        var track: [RouteMath.LatLng] = []
        var running = 0.0
        for p in [a, b, c, d] {
            if let prev = track.last { running += RouteMath.haversineMeters(prev, p) }
            track.append(p)
            // The running sum kept incrementally must always equal a fresh full recompute.
            XCTAssertEqual(RouteMath.totalMeters(track), running, accuracy: 1e-6)
        }
        XCTAssertGreaterThan(running, 0)
    }

    func testPaceSecPerKm() {
        XCTAssertEqual(RouteMath.paceSecPerKm(meters: 1000, seconds: 300)!, 300.0, accuracy: 0.001)
        XCTAssertNil(RouteMath.paceSecPerKm(meters: 0, seconds: 300))
    }

    func testActiveElapsedSecondsExcludesCompletedPauses() {
        XCTAssertEqual(
            RouteMath.activeElapsedSeconds(startMs: 1_000, nowMs: 11_000, pausedDurationMs: 2_500),
            7.5,
            accuracy: 0.001
        )
    }

    // MARK: - Polyline codec (round-trip + cross-platform golden)

    func testPolylineRoundTrips() {
        let pts = [a, b, RouteMath.LatLng(51.4995, -0.1357)]
        let decoded = RouteMath.decode(RouteMath.encode(pts))
        XCTAssertEqual(decoded.count, pts.count)
        for i in pts.indices {
            XCTAssertEqual(decoded[i].lat, pts[i].lat, accuracy: 1e-5)
            XCTAssertEqual(decoded[i].lon, pts[i].lon, accuracy: 1e-5)
        }
    }

    func testEncodeEmptyIsEmptyString() {
        XCTAssertTrue(RouteMath.encode([]).isEmpty)
        XCTAssertTrue(RouteMath.decode("").isEmpty)
    }

    /// The canonical Google "Encoded Polyline Algorithm Format" reference example. Our encoder MUST
    /// produce this EXACT string — it's the contract that the Android encoder (same algorithm) and any
    /// external decoder agree on, so a route stored on one platform reads on the other.
    func testPolylineMatchesGoogleReferenceGolden() {
        let pts = [
            RouteMath.LatLng(38.5, -120.2),
            RouteMath.LatLng(40.7, -120.95),
            RouteMath.LatLng(43.252, -126.453),
        ]
        XCTAssertEqual(RouteMath.encode(pts), "_p~iF~ps|U_ulLnnqC_mqNvxq`@")
        let back = RouteMath.decode("_p~iF~ps|U_ulLnnqC_mqNvxq`@")
        XCTAssertEqual(back.count, 3)
        XCTAssertEqual(back[0].lat, 38.5, accuracy: 1e-5)
        XCTAssertEqual(back[2].lon, -126.453, accuracy: 1e-5)
    }

    /// A truncated / corrupt polyline must decode to whatever it can parse and stop cleanly — never crash
    /// or read past the buffer (the string is read back from disk, so it's untrusted).
    func testDecodeTruncatedStopsCleanly() {
        let good = RouteMath.encode([a, b])
        let truncated = String(good.dropLast())
        // Doesn't crash; yields at most the points it could fully parse.
        let decoded = RouteMath.decode(truncated)
        XCTAssertLessThanOrEqual(decoded.count, 2)
    }

    func testDecodeGarbageDoesNotCrash() {
        _ = RouteMath.decode("not-a-polyline-!!!")
        _ = RouteMath.decode("\u{0}\u{1}\u{2}")
    }

    // MARK: - TrackFilter (untrusted-fix gate; Android parity)

    private func fix(_ lat: Double, _ lon: Double, acc: Double, t: Int64) -> RawFix {
        RawFix(lat: lat, lon: lon, accuracyM: acc, tMs: t)
    }

    func testFilterDropsLowAccuracyFixes() {
        let f = TrackFilter()
        XCTAssertNil(f.accept(fix(51.50, -0.12, acc: 80, t: 0)))   // > 50 m gate
        XCTAssertNotNil(f.accept(fix(51.50, -0.12, acc: 10, t: 0))) // good
    }

    func testFilterDropsInvalidNegativeAccuracy() {
        // CoreLocation reports a negative horizontalAccuracy for an invalid fix — must be rejected.
        XCTAssertNil(TrackFilter().accept(fix(51.50, -0.12, acc: -1, t: 0)))
    }

    func testFilterDropsTeleportJumps() {
        let f = TrackFilter()
        XCTAssertNotNil(f.accept(fix(51.5000, -0.1200, acc: 5, t: 0)))
        // ~450 m in 1 s = 450 m/s — far above the ~12 m/s gate, so it's a GPS jump and is rejected.
        XCTAssertNil(f.accept(fix(51.5007, -0.1246, acc: 5, t: 1000)))
        // The same move over 60 s (~7.5 m/s) is a believable run pace and is accepted.
        XCTAssertNotNil(f.accept(fix(51.5007, -0.1246, acc: 5, t: 60_000)))
    }

    func testFilterRejectsOutOfRangeCoordinates() {
        XCTAssertNil(TrackFilter().accept(fix(120, 0, acc: 5, t: 0)))      // lat > 90
        XCTAssertNil(TrackFilter().accept(fix(0, 200, acc: 5, t: 0)))      // lon > 180
    }

    private func freshDefaults() -> UserDefaults {
        let name = "test.workoutRoutes.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    // MARK: - The stored route

    func testStoredRouteKeepsOriginalPointMeasurements() async throws {
        let points = [
            WorkoutRoutePoint(lat: a.lat, lon: a.lon, accuracyM: 3.2, tMs: 1_700_000_000_000),
            WorkoutRoutePoint(lat: b.lat, lon: b.lon, accuracyM: 7.8, tMs: 1_700_000_012_345),
        ]
        let route = WorkoutRoute(polyline: RouteMath.encode([a, b]),
                                 distanceM: RouteMath.totalMeters([a, b]), points: points)
        let store = try await WhoopStore.inMemory()
        try await store.setWorkoutRoutes([route.stored(startTs: 1_700_000_000, sport: "Running")])
        let found = try await store.workoutRoute(startTs: 1_700_000_000, sport: "Running")
        let loaded = WorkoutRoute(stored: try XCTUnwrap(found))
        XCTAssertEqual(loaded, route)
        XCTAssertTrue(loaded.hasExportableMeasurements)
    }

    func testRouteWithoutPointMeasurementsRemainsReadableButCannotExport() {
        let loaded = WorkoutRoute(stored: StoredRoute(startTs: 1, sport: "Running",
                                                      polyline: RouteMath.encode([a, b]), pointsJSON: nil))
        XCTAssertNil(loaded.points)
        XCTAssertFalse(loaded.hasExportableMeasurements)
        XCTAssertEqual(loaded.distanceM, RouteMath.totalMeters([a, b]), accuracy: 2)
    }

    /// The Kotlin `RouteMathTest` expects these same strings: negative ties round toward positive infinity.
    func testEncoderMatchesTheKotlinOracle() {
        XCTAssertEqual(RouteMath.encode(Self.oracleRoute), Self.oraclePolyline)
    }

    static let oracleRoute = [
        RouteMath.LatLng(51.5007, -0.1246), RouteMath.LatLng(-0.000005, -0.000015),
        RouteMath.LatLng(0.000005, 0.000015), RouteMath.LatLng(-33.856785, 151.215115),
        RouteMath.LatLng(-33.856785, -151.215115), RouteMath.LatLng(89.999995, -179.999995),
        RouteMath.LatLng(0, 0), RouteMath.LatLng(-12.345675, -12.345665),
    ]
    static let oraclePolyline = "kviyHviWjviyHuiWAE|ssmEke}y[?|k{tx@{w}rVn`unD~bidP}fsia@lgjjAjgjjA"

    // MARK: - ActiveRouteStore (the in-flight route, so a kill cannot shorten it)

    /// The in-flight route round-trips, and an absent or empty one reads back as nil rather than as a
    /// route of no points: "nothing captured yet" and "no workout running" are the same answer here.
    func testActiveRouteStoreRoundTripsAndTreatsEmptyAsAbsent() {
        let defaults = freshDefaults()
        XCTAssertNil(ActiveRouteStore.load(from: defaults))
        let points = [
            WorkoutRoutePoint(lat: a.lat, lon: a.lon, accuracyM: 4, tMs: 1_700_000_000_000),
            WorkoutRoutePoint(lat: b.lat, lon: b.lon, accuracyM: 6, tMs: 1_700_000_005_000),
        ]
        ActiveRouteStore.store(points, into: defaults)
        XCTAssertEqual(ActiveRouteStore.load(from: defaults), points)

        ActiveRouteStore.store([], into: defaults)
        XCTAssertEqual(ActiveRouteStore.load(from: defaults), points, "an empty write must not erase a route")
        ActiveRouteStore.clear(from: defaults)
        XCTAssertNil(ActiveRouteStore.load(from: defaults))
        XCTAssertNil(ActiveRouteStore.decode(Data()))
    }

    /// The seam a restore creates is judged, not assumed. A fix the banked route could not have reached at
    /// running speed must be refused as a continuation, because joining it would add the jump to the
    /// distance and draw a straight line across ground never recorded. A plausible one is accepted.
    func testSeamAfterRestoreIsJudgedBySpeedNotAssumed() {
        let f = TrackFilter()
        let banked = WorkoutRoutePoint(lat: 51.5007, lon: -0.1246, accuracyM: 4, tMs: 1_000_000)
        // Two seconds later, a few metres on: a wearer still running.
        let near = fix(51.5008, -0.1246, acc: 4, t: banked.tMs + 2_000)
        XCTAssertTrue(f.couldFollow(near, from: banked.lat, banked.lon, at: banked.tMs))
        // Two minutes later, most of a degree of latitude away: nobody ran that.
        let far = fix(52.2000, -0.1246, acc: 4, t: banked.tMs + 120_000)
        XCTAssertFalse(f.couldFollow(far, from: banked.lat, banked.lon, at: banked.tMs))
        // A fix stamped at or before the banked point cannot follow it either.
        let backwards = fix(51.5008, -0.1246, acc: 4, t: banked.tMs)
        XCTAssertFalse(f.couldFollow(backwards, from: banked.lat, banked.lon, at: banked.tMs))
    }

    /// `ActiveRouteStore` banks only the points and rebuilds the track from them, which is only sound while
    /// the filter hands back the fix's OWN coordinates. Pin that: if the gate ever smooths or snaps a fix,
    /// a restored route would diverge from the one already drawn, and this fires instead.
    func testFilterReturnsTheFixCoordinatesSoBankedPointsRebuildTheTrack() {
        let f = TrackFilter()
        let raw = fix(51.5007, -0.1246, acc: 4, t: 1_000)
        let accepted = f.accept(raw)
        XCTAssertEqual(accepted?.lat, raw.lat)
        XCTAssertEqual(accepted?.lon, raw.lon)
    }

    func testRouteMeasurementsRequireMonotonicValidTimesAndAccuracy() {
        let good = [
            WorkoutRoutePoint(lat: a.lat, lon: a.lon, accuracyM: 4, tMs: 1000),
            WorkoutRoutePoint(lat: b.lat, lon: b.lon, accuracyM: 8, tMs: 2000),
        ]
        XCTAssertTrue(WorkoutRoute(polyline: "", distanceM: 0, points: good).hasExportableMeasurements)
        let duplicateTime = [good[0], WorkoutRoutePoint(lat: b.lat, lon: b.lon, accuracyM: 8, tMs: 1000)]
        XCTAssertFalse(WorkoutRoute(polyline: "", distanceM: 0, points: duplicateTime).hasExportableMeasurements)
        let invalidAccuracy = [good[0], WorkoutRoutePoint(lat: b.lat, lon: b.lon, accuracyM: -1, tMs: 2000)]
        XCTAssertFalse(WorkoutRoute(polyline: "", distanceM: 0, points: invalidAccuracy).hasExportableMeasurements)
    }
}
