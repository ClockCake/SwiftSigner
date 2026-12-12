import Foundation

// swiftc ios/SwiftSigner/Services/ProvisionParser.swift ios/Tests/TunnelProvisionTests.swift -o /tmp/tunnel-provisions
@main
struct TunnelProvisionTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let cert = Data([1, 2])
        let appID = "PREFIX.com.example.app"
        let tunnelID = appID + ".PlumeTunnel"

        func profile(_ id: String?, team: String = "TEAM", vpn: Bool = true,
                     expired: Bool = false, authorized: Bool = true) throws -> ProvisionInfo {
            var entitlements: [String: Any] = [
                "com.apple.developer.team-identifier": team,
                "com.apple.developer.networking.networkextension": vpn ? ["packet-tunnel-provider", "dns-proxy"] : [],
                "keychain-access-groups": ["PREFIX.*", "PREFIX.shared", "OTHER.*"],
                "get-task-allow": false
            ]
            entitlements["application-identifier"] = id
            let plist: [String: Any] = [
                "TeamIdentifier": [team],
                "ApplicationIdentifierPrefix": ["PREFIX"],
                "CreationDate": now.addingTimeInterval(-60),
                "ExpirationDate": now.addingTimeInterval(expired ? 0 : 60),
                "DeveloperCertificates": [authorized ? cert : Data([3])],
                "Entitlements": entitlements
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            return try ProvisionParser.parse(data: data)
        }

        func check(_ app: ProvisionInfo, _ tunnel: ProvisionInfo? = nil, expecting expected: TunnelProvisionError? = nil) throws {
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
        try check(app, expecting: .identity)
        try check(profile("PREFIX.*"), tunnel, expecting: .identity)
        try check(app, profile(appID + ".Other"), expecting: .identity)
        try check(app, profile("OTHER.com.example.app.PlumeTunnel"), expecting: .identity)
        try check(app, profile(tunnelID, team: "OTHER"), expecting: .identity)
        try check(profile(appID, vpn: false), tunnel, expecting: .entitlement)
        try check(app, profile(tunnelID, vpn: false), expecting: .entitlement)
        try check(app, profile(tunnelID, expired: true), expecting: .validity)
        try check(app, profile(tunnelID, authorized: false), expecting: .certificate)

        let shared = try profile("PREFIX.com.example.*")
        try check(shared)
        try check(profile("PREFIX.*"))
        try check(profile(nil), expecting: .identity)
        try check(profile("PREFIX.com.example.app.*"), expecting: .identity)
        try check(profile("PREFIX.com.exampleother.*"), expecting: .identity)
        try check(profile("PREFIX.*", vpn: false), expecting: .entitlement)
        try check(profile("PREFIX.*", expired: true), expecting: .validity)
        try check(profile("PREFIX.*", authorized: false), expecting: .certificate)

        let host = try shared.wildcardEntitlements(bundleID: "com.example.app", target: .vpnApp)
        let vpn = try shared.wildcardEntitlements(bundleID: "com.example.app.PlumeTunnel", target: .vpnExtension)
        precondition(host["application-identifier"] as? String == appID)
        precondition(vpn["application-identifier"] as? String == tunnelID)
        precondition(host["keychain-access-groups"] as? [String] == [appID, "PREFIX.shared"])
        precondition(vpn["keychain-access-groups"] as? [String] == [tunnelID])
        precondition(host["get-task-allow"] as? Bool == false && vpn["get-task-allow"] == nil)
        for entitlements in [host, vpn] {
            precondition(entitlements["com.apple.developer.team-identifier"] as? String == "TEAM")
            precondition(entitlements["com.apple.developer.networking.networkextension"] as? [String] == ["packet-tunnel-provider"])
        }
        let standard = try shared.wildcardEntitlements(bundleID: "com.example.app", target: .app)
        precondition(standard["com.apple.developer.networking.networkextension"] as? [String] == ["packet-tunnel-provider", "dns-proxy"])
        precondition(shared.entitlements["application-identifier"] as? String == "PREFIX.com.example.*")
    }
}
