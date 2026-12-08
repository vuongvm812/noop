import Foundation

/// Everything a Garmin Connect call can fail with. "MFA required" is not an error: `GarminSSO.signIn`
/// returns it as `.mfaRequired` with the state needed to continue.
public enum GarminCloudError: Error, Equatable, Sendable {
    case badCredentials
    /// The verification code was rejected. Carries the refreshed challenge, so the user can retry.
    case mfaWrong(GarminMFAChallenge)
    case accountLocked
    /// HTTP 429 (or Garmin's 427 block / a Cloudflare 403 on sign-in).
    case rateLimited
    /// A sign-in page that is none of the known ones; carries its `<title>` only.
    case unexpectedPage(String)
    /// Tokens are missing or no longer accepted; the user has to sign in again.
    case notSignedIn
    case http(Int)
    case invalidResponse
}
