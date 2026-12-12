import Foundation

// swiftc ios/TunnelShared/PlumeTunnelSettings.swift ios/SwiftSigner/Services/Location/LocationConnectionMode.swift ios/Tests/LocationConnectionModeTests.swift -o /tmp/location-connection-mode
@main
struct LocationConnectionModeTests {
    static func main() {
        for saved in [nil, "builtIn", "direct", "localDevVPN"] {
            precondition(LocationConnectionMode(savedValue: saved, hasBuiltInVPN: false) == .localDevVPN)
        }
        precondition(LocationConnectionMode(savedValue: nil, hasBuiltInVPN: true) == .builtIn)
        precondition(LocationConnectionMode(savedValue: "direct", hasBuiltInVPN: true) == .builtIn)
        precondition(LocationConnectionMode(savedValue: "localDevVPN", hasBuiltInVPN: true) == .localDevVPN)

        let external = LocationConnectionMode.localDevVPN
        let automatic = external.endpoint(host: "", port: "")!
        precondition(automatic.host == "10.7.0.1" && automatic.manualPort == nil)
        let manual = external.endpoint(host: " 10.7.0.3 ", port: " 50123 ")!
        precondition(manual.host == "10.7.0.3" && manual.manualPort == 50123)
        for invalid in ["0", "65536", "abc"] {
            precondition(external.endpoint(host: "", port: invalid) == nil)
        }
        let builtIn = LocationConnectionMode.builtIn.endpoint(host: "10.7.0.3", port: "50123")!
        precondition(builtIn.host == PlumeTunnelSettings.peer && builtIn.manualPort == nil)
    }
}
