import Foundation
import GarminCloud
import WhoopStore

/// The opt-in, read-only Garmin Connect lane: signs in, and on each Sync pulls workouts and VO2max into the
/// local store. It does nothing at all until the user has signed in, and never writes to Garmin.
@MainActor
final class GarminCloudSync: ObservableObject {
    @Published private(set) var isSignedIn: Bool
    var isBusy: Bool { isSigningIn || isSyncing }
    @Published private var isSigningIn = false
    @Published private var isSyncing = false
    /// True while a sign-in is waiting for its verification code.
    @Published private(set) var awaitingCode = false
    @Published private(set) var errorText: String?
    @Published private(set) var lastSummary: GarminCloudSummary?
    @Published private(set) var lastSyncAt: Date?

    static let lastDayKey = "garminCloud.lastFetchedDay"
    static let lastSummaryKey = "garminCloud.lastSummary"
    static let lastSyncAtKey = "garminCloud.lastSyncAt"
    static let backfillDays = 90
    /// Days re-read behind the last fetched one, for activities a watch uploaded late.
    static let overlapDays = 7

    private let repo: Repository
    private let tokens: GarminTokenStore
    private let defaults: UserDefaults
    private var pending: (client: GarminCloudClient, challenge: GarminMFAChallenge)?
    private var running: Task<GarminCloudSummary?, Never>?
    /// The per-activity detail fetch a sync leaves running. Never nil'd, so the next sync can await its exit.
    private var detailTask: Task<Void, Never>?
    /// Bumped by sign-out; a sync started before it is stale.
    private var sessionGeneration = 0
    /// Bumped by cancel and sign-out; a sign-in started before it is stale.
    private var signInGeneration = 0

    init(repo: Repository, tokens: GarminTokenStore = GarminTokenStore(), defaults: UserDefaults = .standard) {
        self.repo = repo
        self.tokens = tokens
        self.defaults = defaults
        isSignedIn = tokens.load() != nil
        lastSyncAt = defaults.object(forKey: Self.lastSyncAtKey) as? Date
        lastSummary = defaults.data(forKey: Self.lastSummaryKey)
            .flatMap { try? JSONDecoder().decode(GarminCloudSummary.self, from: $0) }
    }

    // MARK: - Sign in / out

    /// The password goes into the sign-in request and is then dropped.
    func signIn(email: String, password: String) async {
        let client = GarminCloudClient()
        await attempt { id in
            switch try await GarminSSO(transport: client).signIn(email: email, password: password) {
            case .ticket(let ticket):
                try await self.finish(ticket: ticket, client: client, id: id)
            case .mfaRequired(let challenge):
                guard id == self.signInGeneration else { return }
                self.pending = (client, challenge)
                self.awaitingCode = true
            }
        }
    }

    func submit(code: String) async {
        guard let pending else { return }
        await attempt { id in
            let ticket = try await GarminSSO(transport: pending.client)
                .submitMFA(code: code, challenge: pending.challenge)
            try await self.finish(ticket: ticket, client: pending.client, id: id)
        }
    }

    /// Drops a sign-in, including one in flight. A running sync is left alone.
    func cancelSignIn() {
        signInGeneration += 1
        isSigningIn = false
        pending = nil
        awaitingCode = false
        errorText = nil
    }

    func signOut() {
        sessionGeneration += 1
        running?.cancel()
        running = nil
        detailTask?.cancel()
        isSyncing = false
        tokens.clear()
        cancelSignIn()
        for key in [Self.lastDayKey, Self.lastSummaryKey, Self.lastSyncAtKey] { defaults.removeObject(forKey: key) }
        isSignedIn = false
        lastSummary = nil
        lastSyncAt = nil
    }

    private func finish(ticket: String, client: GarminCloudClient, id: Int) async throws {
        let session = try await GarminAuth(transport: client).exchange(ticket: ticket)
        // Cancelled or signed out while exchanging: save nothing.
        guard id == signInGeneration else { return }
        guard tokens.save(session) else {
            errorText = String(localized: "Couldn't save the Garmin session to the Keychain.")
            return
        }
        // Possibly another account, or a gap since the last session expired: backfill again.
        defaults.removeObject(forKey: Self.lastDayKey)
        pending = nil
        awaitingCode = false
        isSignedIn = true
    }

    /// `work` gets the sign-in's generation; once that is stale it must change nothing.
    private func attempt(_ work: (Int) async throws -> Void) async {
        guard !isBusy else { return }
        let id = signInGeneration
        isSigningIn = true
        errorText = nil
        defer { if id == signInGeneration { isSigningIn = false } }
        do {
            try await work(id)
        } catch GarminCloudError.mfaWrong(let challenge) {
            guard id == signInGeneration else { return }
            if let client = pending?.client { pending = (client, challenge) }
            errorText = Self.message(GarminCloudError.mfaWrong(challenge))
        } catch {
            guard id == signInGeneration else { return }
            errorText = Self.message(error)
        }
    }

    // MARK: - Sync

    /// Pull what is new. nil when signed out or when the pull failed (`errorText` says why). A VO2max failure
    /// alone still returns what was stored. A call during a running sync waits for that one. Activity details
    /// are fetched afterwards, without the caller waiting.
    @discardableResult
    func syncIfSignedIn() async -> GarminCloudSummary? {
        if let running { return await running.value }
        guard tokens.load() != nil else { return nil }
        let session = sessionGeneration
        let task = Task { await self.sync(session: session) }
        running = task
        let result = await task.value
        // After a sign-out, `running` may already hold the next session's sync.
        if session == sessionGeneration { running = nil }
        return result
    }

    private func sync(session: Int) async -> GarminCloudSummary? {
        guard session == sessionGeneration else { return nil }
        isSyncing = true
        defer { if session == sessionGeneration { isSyncing = false } }
        // Two writers must not overlap. What the cancelled fetch left is still waiting, so this sync resumes it.
        detailTask?.cancel()
        await detailTask?.value
        errorText = nil
        guard let store = await repo.storeHandle(), session == sessionGeneration else { return nil }
        let now = Date()
        let today = Repository.localDayKey(now)
        let from = Self.startDay(lastFetched: defaults.string(forKey: Self.lastDayKey), now: now)
        let api = GarminAPI(transport: GarminCloudClient(), storage: tokens)
        do {
            // Earlier activities still waiting for their details are listed again.
            let detailsFrom = try await GarminCloudDetailSync.listFrom(store: store, now: now)
            let activities = try await api.activities(from: min(from, detailsFrom ?? from), to: today)
            // Signed out while fetching: fetch and store nothing more.
            guard session == sessionGeneration else { return nil }
            var vo2: [GarminVo2maxDay] = []
            var vo2Error: Error?
            do {
                vo2 = try await api.vo2max(from: from, to: today)
            } catch GarminCloudError.notSignedIn {
                throw GarminCloudError.notSignedIn
            } catch {
                // The workouts are still worth keeping.
                vo2Error = error
            }
            guard session == sessionGeneration else { return nil }
            let dismissed = WorkoutSource.parseDismissedSpans((try? await store.dismissedWorkoutTokens()) ?? [])
            let summary = try await GarminCloudWriter.persist(activities: activities, vo2: vo2, into: store,
                                                              dismissed: dismissed)
            // The rescore that follows can take minutes; the workouts are ready to show now.
            await repo.publishWorkoutsIfChanged()
            // Signed out while storing: the rows are in, so still report them, but record nothing.
            guard session == sessionGeneration else { return summary }
            if let vo2Error {
                // `lastDayKey` stays, so the next sync reads these days again.
                errorText = Self.message(vo2Error)
            } else {
                defaults.set(today, forKey: Self.lastDayKey)
            }
            defaults.set(now, forKey: Self.lastSyncAtKey)
            defaults.set(try? JSONEncoder().encode(summary), forKey: Self.lastSummaryKey)
            lastSyncAt = now
            lastSummary = summary
            detailTask = Task {
                await self.fetchDetails(activities, api: api, into: store, dismissed: dismissed, session: session)
            }
            return summary
        } catch {
            report(error, session: session)
            return nil
        }
    }

    private func fetchDetails(_ activities: [GarminActivity], api: GarminAPI, into store: WhoopStore,
                              dismissed: [(start: Int, end: Int)], session: Int) async {
        var received = false
        do {
            let details = try await GarminCloudDetailSync.run(
                activities, into: store, dismissed: dismissed,
                fetch: {
                    let detail = try await api.activityDetail(id: $0)
                    received = true
                    return detail
                })
            // Cancelled by the next sync: that is no failure to show.
            if let error = details.error, !Task.isCancelled { report(error, session: session) }
        } catch {
            report(error, session: session)
        }
        // Not `refresh()`: it reloads only when the day or sleep caches moved, and details move neither.
        if received { await repo.publishManualRecompute() }
    }

    private func report(_ error: Error, session: Int) {
        // A stale sync must not clear a newer session.
        guard session == sessionGeneration else { return }
        if case GarminCloudError.notSignedIn = error {
            // The session is no longer accepted: only a new sign-in recovers.
            tokens.clear()
            isSignedIn = false
        }
        errorText = Self.message(error)
    }

    /// The first run reaches back `backfillDays`; later runs start `overlapDays` before the last fetched day.
    static func startDay(lastFetched: String?, now: Date, calendar: Calendar = .current) -> String {
        func back(_ days: Int, from date: Date) -> String {
            Repository.localDayKey(calendar.date(byAdding: .day, value: -days, to: date) ?? date)
        }
        let parser = DateFormatter()
        parser.calendar = Calendar(identifier: .gregorian)
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = calendar.timeZone
        parser.dateFormat = "yyyy-MM-dd"
        // Day keys decide "in the future": today's noon is later than `now` all morning.
        guard let key = lastFetched, key <= Repository.localDayKey(now), let last = parser.date(from: key) else {
            return back(backfillDays, from: now)
        }
        // Noon, so a day with no midnight (a DST jump) still resolves to itself.
        return back(overlapDays, from: last.addingTimeInterval(12 * 3600))
    }

    static func message(_ error: Error) -> String {
        switch error as? GarminCloudError {
        case .badCredentials: return String(localized: "Garmin didn't accept that email and password.")
        case .mfaWrong: return String(localized: "That verification code wasn't accepted. Try again.")
        case .accountLocked: return String(localized: "Garmin has locked this account. Unlock it on Garmin's website, then try again.")
        case .rateLimited: return String(localized: "Garmin is limiting requests. Wait a while, then try again.")
        case .notSignedIn: return String(localized: "The Garmin session ended. Sign in again.")
        case .unexpectedPage, .invalidResponse:
            return String(localized: "Garmin answered in a way NOOP doesn't understand. Its sign-in may have changed.")
        case .http(let status): return String(localized: "Garmin returned an error (HTTP \(status)).")
        case nil: return error.localizedDescription
        }
    }
}
