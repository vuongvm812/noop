#if os(iOS)
import Foundation
import AppIntents
import StrandImport
import WhoopStore
import UniformTypeIdentifiers

// MARK: - Export a recorded GPS route through Shortcuts (#2679)
//
// Route export already ships as a share sheet on the workout detail screen (`WorkoutDetailView`'s
// "GPX - Strava, Garmin, most apps"), and the same file is what Strava, Garmin Connect and the rest
// read back as a timed activity. What it could not do was run unattended: every workout needed the
// sheet opened by hand.
//
// This exposes the SAME renderer to Shortcuts, so an automation can take the file and hand it to
// whichever app the wearer already uses. NOOP gains no account, no credential and no network call:
// the file leaves only when the wearer's own automation moves it, exactly like the share sheet.
// Issue #2679 records why a direct Strava API client is a separate scope decision rather than this.
//
// It reads the route columns through its own store handle: an App Intent declared in the app target
// runs in NOOP's own process, so the database is the same file the app writes.

/// Why an export can fail. Only one case: a route either carries the per-point measurements an
/// honest export needs, or it does not. Conforms to `CustomLocalizedStringResourceConvertible` so
/// Shortcuts shows the reason instead of a generic failure.
enum RouteExportIntentError: Swift.Error, CustomLocalizedStringResourceConvertible {
    case noExportableRoute

    var localizedStringResource: LocalizedStringResource {
        "NOOP has no recorded route with GPS measurements to export yet."
    }
}

/// The file format a route export produces. Mirrors `RouteExporter.Format` as a Shortcuts-visible
/// enum; kept separate because `AppEnum` conformance belongs to the iOS layer, not the pure package.
/// `CaseIterable` is spelled out rather than left to `AppEnum`'s refinement, so `allCases` is
/// synthesised explicitly instead of depending on conformance inference.
enum RouteExportFormatChoice: String, AppEnum, CaseIterable {
    case gpx
    case fit

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Route Format")

    // FIT carries a session summary that GPX has no element for, and the parts of it this path cannot
    // supply are named here rather than left for a wearer to discover in Strava. See the `render` call.
    static var caseDisplayRepresentations: [RouteExportFormatChoice: DisplayRepresentation] = [
        .gpx: DisplayRepresentation(title: "GPX"),
        .fit: DisplayRepresentation(title: "FIT", subtitle: "Route and GPS distance, without the heart-rate and calorie summary"),
    ]

    var exporterFormat: RouteExporter.Format { self == .gpx ? .gpx : .fit }
}

/// Return the most recently recorded GPS route as a GPX or FIT file.
///
/// Only a route carrying trustworthy per-point measurements is exported. `WorkoutRoute`'s own
/// `hasExportableMeasurements` is the gate, and its contract is explicit that a legacy route without
/// point metadata "remain[s] drawable from [its] polyline but must never be exported with guessed
/// values" — so a route saved before that field existed is reported as unavailable rather than
/// shipped with an invented timeline.
struct ExportWorkoutRouteIntent: AppIntent {
    static var title: LocalizedStringResource = "Export Workout Route"
    static var description = IntentDescription(
        "Get the most recent recorded GPS route as a GPX or FIT file, ready to hand to Strava, Garmin Connect, or any other app.")
    /// No app UI is needed: the file is built from the on-device database and returned.
    static var openAppWhenRun = false

    @Parameter(title: "Format", default: .gpx)
    var format: RouteExportFormatChoice

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        let store = try await WhoopStore(path: StorePaths.defaultDatabasePath())
        // The app may not have launched since the update that moved routes into the database.
        try UserDataMigration.run(store: store)
        guard let newest = Self.newestExportableRoute(from: try await store.measuredRoutes(limit: 50)) else {
            // A real thrown error, not a parameter-resolution prompt: the format is already valid, it
            // is the data that is missing, and Shortcuts should surface that as a failed step rather
            // than asking the wearer to pick GPX again.
            throw RouteExportIntentError.noExportableRoute
        }
        // `energyKcal`, `avgHr` and `maxHr` are deliberately NOT passed, and GPX is unaffected either
        // way: `buildGpx` takes none of them, so a GPX from here is byte-identical to the share sheet's.
        // FIT does carry them as session fields, and the share sheet supplies them from the `WorkoutRow`.
        // This path reads the route only. So the FIT written here is a route plus its GPS distance, and the
        // format picker says so.
        let data = RouteExporter.render(
            format.exporterFormat,
            route: newest.points.map { RoutePoint(lat: $0.lat, lon: $0.lon) },
            startTs: newest.startTs,
            endTs: newest.endTs,
            sport: newest.sport,
            distanceM: newest.distanceM)
        // Named by the workout's start, matching the share sheet's `noop-route-<startTs>.<ext>` so the
        // same session exports to the same filename whichever path produced it.
        let name = "noop-route-\(newest.startTs).\(format.rawValue)"
        // `.data` rather than a guessed media type: GPX and FIT have no system `UTType`, and the
        // receiving app keys off the extension. Declaring something more specific would be asserting
        // a type the system does not actually know.
        return .result(value: IntentFile(data: data, filename: name, type: .data),
                       dialog: "Exported your most recent route.")
    }

    /// One exportable route.
    struct Resolved {
        let startTs: Int
        let endTs: Int
        let sport: String
        let distanceM: Double
        let points: [WorkoutRoutePoint]
    }

    /// The newest route that carries exportable measurements, or nil when none does. `endTs` comes from
    /// the last point's own `tMs` rather than being assumed, which is why only routes with point metadata
    /// qualify.
    static func newestExportableRoute(from routes: [StoredRoute]) -> Resolved? {
        var best: Resolved?
        for stored in routes {
            let route = WorkoutRoute(stored: stored)
            guard route.hasExportableMeasurements, let points = route.points, let last = points.last else { continue }
            let endTs = Int(last.tMs / 1_000)
            guard endTs > stored.startTs else { continue }
            if best == nil || stored.startTs > best!.startTs {
                best = Resolved(startTs: stored.startTs, endTs: endTs, sport: stored.sport,
                                distanceM: route.distanceM, points: points)
            }
        }
        return best
    }
}
#endif
