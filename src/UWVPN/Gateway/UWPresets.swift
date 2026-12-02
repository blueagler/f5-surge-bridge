import Foundation

enum UWPresets {
    static let port: UInt16 = 11080
    static let proxy = "UW-VPN"
    static let group = "UW-Campus"
    static let healthURL = URL(string: "https://husky-onnet-test.uw.edu/vpn-test/")!
    static func confirmsVPN(_ response: Data) -> Bool {
        let page = String(decoding: response, as: UTF8.self)
        let success = page.localizedCaseInsensitiveContains("Success!") || page.localizedCaseInsensitiveContains("Congratulations!")
        return success && !page.localizedCaseInsensitiveContains("not connected")
    }
    static let dns = ["1.1.1.1", "2606:4700:4700::1111", "8.8.8.8"]
    static let configuration = GatewayConfiguration(defaultGateway: "all", gateways: [.allInternet, .campusOnly], directHosts: ["idp.u.washington.edu"])
}

extension UWGateway {
    static let allInternet = UWGateway(id: "all", name: "All Internet", gatewayURL: URL(string: "https://huskyonnet-ns.uw.edu/")!, splitRules: false)
    static let campusOnly = UWGateway(id: "campus", name: "Campus Only", gatewayURL: URL(string: "https://huskyonnet.uw.edu/")!, splitRules: true)
}
