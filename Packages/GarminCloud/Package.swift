// swift-tools-version: 5.9
import PackageDescription

// Read-only Garmin Connect client: SSO sign-in (with MFA), token exchange/refresh, and typed parsers for
// activities and VO2max. No UIKit/AppKit; every request goes through an injected transport, so the whole
// package tests without a network. CryptoKit supplies HMAC-SHA1, so it builds on Apple platforms.
let package = Package(
    name: "GarminCloud",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "GarminCloud", targets: ["GarminCloud"]),
    ],
    targets: [
        .target(name: "GarminCloud"),
        .testTarget(name: "GarminCloudTests", dependencies: ["GarminCloud"]),
    ]
)
