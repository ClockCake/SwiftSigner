import Foundation

// swiftc ios/SwiftSigner/Services/ProvisionParser.swift ios/Tests/TunnelProvisionTests.swift -o /tmp/tunnel-provisions
@main
struct TunnelProvisionTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let cert = Data([1, 2])
        let appID = "PREFIX.com.example.app"
        let tunnelID = appID + ".PlumeTunnel"

        func profile(_ id: String, team: String = "TEAM", vpn: Bool = true,
                     expired: Bool = false, authorized: Bool = true) throws -> ProvisionInfo {
            let plist: [String: Any] = [
                "TeamIdentifier": [team],
                "CreationDate": now.addingTimeInterval(-60),
                "ExpirationDate": now.addingTimeInterval(expired ? 0 : 60),
                "DeveloperCertificates": [authorized ? cert : Data([3])],
                "Entitlements": [
                    "application-identifier": id,
                    "com.apple.developer.networking.networkextension": vpn ? ["packet-tunnel-provider"] : []
                ] as [String: Any]
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            return try ProvisionParser.parse(data: data)
        }

        func check(_ app: ProvisionInfo, _ tunnel: ProvisionInfo, expecting expected: TunnelProvisionError? = nil) throws {
            do {
                try app.validateTunnelUpdate(
                    extensionProfile: tunnel, bundleID: "com.example.app", certificateDER: cert, now: now
                )
                precondition(expected == nil)
            } catch let failure as TunnelProvisionError {
                precondition(failure == expected)
            }
        }

        let app = try profile(appID)
        let tunnel = try profile(tunnelID)
        try check(app, tunnel)
        try check(profile("PREFIX.*"), tunnel, expecting: .identity)
        try check(app, profile(appID + ".Other"), expecting: .identity)
        try check(app, profile("OTHER.com.example.app.PlumeTunnel"), expecting: .identity)
        try check(app, profile(tunnelID, team: "OTHER"), expecting: .identity)
        try check(profile(appID, vpn: false), tunnel, expecting: .entitlement)
        try check(app, profile(tunnelID, vpn: false), expecting: .entitlement)
        try check(app, profile(tunnelID, expired: true), expecting: .validity)
        try check(app, profile(tunnelID, authorized: false), expecting: .certificate)
    }
}
