import Foundation
import GarminCloud

/// The network transport for the Garmin Connect lane, over an injected `URLSession`. The default session is
/// ephemeral: its cookie jar (which the sign-in flow needs) lives only as long as this object and nothing is
/// cached to disk. Backoff and the 401 refresh live in `GarminAPI`.
struct GarminCloudClient: GarminTransport {
    let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) { self.session = session }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GarminCloudError.invalidResponse }
        return (data, http)
    }
}
