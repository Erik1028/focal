import Foundation

/// The camera link the PC app shows as a QR code: https://<ip>:8443/?k=<relay key>
/// (or a tunnel URL in internet mode). Everything the phone needs is derived from it, the same way
/// the Safari page derives its WebSocket from location.host.
struct PCLink: Equatable {
    let raw: String
    let secure: Bool
    let host: String
    let port: Int?
    let key: String

    init?(_ string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: s),
              let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let h = c.host, !h.isEmpty else { return nil }
        raw = s
        secure = scheme == "https"
        host = h
        port = c.port
        key = c.queryItems?.first(where: { $0.name == "k" })?.value ?? ""
    }

    private func url(_ scheme: String, _ path: String) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.port = port
        c.path = path
        return c.url
    }

    var relayURL: URL? { url(secure ? "wss" : "ws", "/relay") }
    var iceURL: URL? { url(secure ? "https" : "http", "/ice") }

    /// What the UI shows: host[:port], never the key.
    var display: String {
        if let port { return "\(host):\(port)" }
        return host
    }

    /// Without Focal's usual port, for tight labels.
    var shortDisplay: String {
        if let port, port != 8443 { return "\(host):\(port)" }
        return host
    }
}

/// Trust-on-first-use pins for PCs whose certificate the phone can't verify itself (Focal's own CA is
/// not installed here). Scanning a new QR code clears the pin for that host.
enum CertPins {
    private static let key = "certPins"

    static func get(_ host: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[host]
    }

    static func set(_ host: String, _ fingerprint: String) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        d[host] = fingerprint
        UserDefaults.standard.set(d, forKey: key)
    }

    static func clear(_ host: String) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        d.removeValue(forKey: host)
        UserDefaults.standard.set(d, forKey: key)
    }
}
