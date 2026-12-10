import Foundation
import CryptoKit
import Security

/// The signaling WebSocket to Focal's relay — the same protocol the Safari page speaks:
/// hello(role: sender, key) -> viewer-join / viewer-leave / answer / ice / peer-gone / denied / superseded.
/// Every event is delivered on the main queue.
final class Signaling: NSObject, URLSessionWebSocketDelegate {
    enum Event {
        case open
        case closed(String?)
        case message([String: Any])
        case certChanged
    }

    let link: PCLink
    var onEvent: ((Event) -> Void)?

    private var session: URLSession!
    private var task: URLSessionWebSocketTask?      // touched on the main queue only

    init(link: PCLink) {
        self.link = link
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
    }

    var isOpen: Bool { task != nil && opened }
    /// Open OR still opening — a reconnect must leave such a socket alone.
    var isActive: Bool { task != nil }
    private var opened = false

    // MARK: ICE servers (STUN / TURN) from the PC

    func fetchIce(_ done: @escaping ([[String: Any]]) -> Void) {
        guard let url = link.iceURL else { done([]); return }
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        session.dataTask(with: req) { data, _, _ in
            var out: [[String: Any]] = []
            if let data,
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let arr = obj["iceServers"] as? [[String: Any]] {
                out = arr
            }
            DispatchQueue.main.async { done(out) }
        }.resume()
    }

    // MARK: socket

    func connect() {
        guard let url = link.relayURL else { return }
        task?.cancel(with: .goingAway, reason: nil)
        opened = false
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        receive(t)
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                var text: String?
                switch msg {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8)
                @unknown default: text = nil
                }
                if let text, let data = text.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    DispatchQueue.main.async {
                        if self.task === t { self.onEvent?(.message(obj)) }
                    }
                }
                self.receive(t)
            case .failure(let err):
                DispatchQueue.main.async {
                    if self.task === t {
                        self.task = nil
                        self.opened = false
                        self.onEvent?(.closed(err.localizedDescription))
                    }
                }
            }
        }
    }

    func send(_ obj: [String: Any]) {
        guard let t = task, opened,
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        t.send(.string(s)) { _ in }
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        opened = false
    }

    func invalidate() {
        close()
        onEvent = nil
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        DispatchQueue.main.async {
            guard self.task === webSocketTask else { return }
            self.opened = true
            self.onEvent?(.open)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        DispatchQueue.main.async {
            guard self.task === webSocketTask else { return }
            self.task = nil
            self.opened = false
            self.onEvent?(.closed(nil))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask else { return }
        DispatchQueue.main.async {
            guard self.task === ws else { return }
            self.task = nil
            self.opened = false
            self.onEvent?(.closed(error?.localizedDescription))
        }
    }

    // MARK: TLS — Focal's certificate is self-signed

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handleTrust(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handleTrust(challenge, completionHandler)
    }

    private func handleTrust(_ ch: URLAuthenticationChallenge,
                             _ done: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard ch.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = ch.protectionSpace.serverTrust else {
            done(.performDefaultHandling, nil)
            return
        }
        // 1) a real certificate (a tunnel), or Focal's CA is installed + trusted on this iPhone
        var cfErr: CFError?
        if SecTrustEvaluateWithError(trust, &cfErr) {
            done(.useCredential, URLCredential(trust: trust))
            return
        }
        // 2) otherwise trust the PC the QR code named, and pin its certificate (trust on first use)
        guard ch.protectionSpace.host == link.host, let fp = Self.leafFingerprint(trust) else {
            done(.cancelAuthenticationChallenge, nil)
            return
        }
        if let known = CertPins.get(link.host) {
            if known == fp {
                done(.useCredential, URLCredential(trust: trust))
            } else {
                DispatchQueue.main.async { self.onEvent?(.certChanged) }
                done(.cancelAuthenticationChallenge, nil)
            }
        } else {
            CertPins.set(link.host, fp)
            done(.useCredential, URLCredential(trust: trust))
        }
    }

    static func leafFingerprint(_ trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return nil
        }
        let data = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
