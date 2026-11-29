import Foundation
import Network
import CryptoKit
import SwiftUI
import Darwin

struct RemoteFailure: LocalizedError {
    let status: Int
    let message: String
    init(_ status: Int, _ message: String) { self.status = status; self.message = message }
    var errorDescription: String? { message }
}

struct RemoteReply {
    var status: Int = 200
    var type: String = "application/json"
    var data: Data
    var headers: [String: String] = [:]

    static func json(_ object: Any, status: Int = 200) throws -> Self {
        Self(status: status, data: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
    }
    static func error(_ status: Int, _ reason: String) -> Self {
        (try? json(["error": reason], status: status)) ?? Self(status: status, data: Data())
    }
}

struct RemoteRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    // One HTTP/1.1 request per TLS connection. The API accepts small JSON
    // commands exclusively. All media flows out through bounded preview routes.
    static func parse(_ bytes: Data) throws -> Self? {
        guard let boundary = bytes.range(of: Data([13, 10, 13, 10])) else {
            if bytes.count > 8192 { throw RemoteFailure(413, "Request headers are too large.") }
            return nil
        }
        guard boundary.lowerBound <= 8192, let header = String(data: bytes[..<boundary.lowerBound], encoding: .utf8)
        else { throw RemoteFailure(400, "Invalid headers.") }
        let lines = header.components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ")
        guard words.count == 3, ["GET", "POST"].contains(words[0]), words[2] == "HTTP/1.1" || words[2] == "HTTP/1.0",
              words[1].first == "/", !words[1].hasPrefix("//"), let url = URLComponents(string: String(words[1]))
        else { throw RemoteFailure(400, "Use GET or POST over HTTP/1.1.") }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw RemoteFailure(400, "Invalid header.") }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw RemoteFailure(400, "Repeated header.") }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["origin"] == nil, headers["transfer-encoding"] == nil else { throw RemoteFailure(403, "Use a direct editing client.") }
        guard let count = Int(headers["content-length"] ?? "0"), (0...65536).contains(count) else { throw RemoteFailure(413, "Invalid request length.") }
        if words[0] == "POST", headers["content-type"]?.lowercased().components(separatedBy: ";").first != "application/json" {
            throw RemoteFailure(415, "Send application/json.")
        }
        let body = bytes[boundary.upperBound...]
        if body.count < count { return nil }
        guard body.count == count else { throw RemoteFailure(400, "Unexpected body.") }
        var query = [String: String]()
        for item in url.queryItems ?? [] {
            guard query[item.name] == nil else { throw RemoteFailure(400, "Repeated query parameter.") }
            query[item.name] = item.value ?? ""
        }
        return Self(method: String(words[0]), path: url.path, query: query, headers: headers, body: Data(body))
    }
}

@MainActor
final class RemoteEditorServer: ObservableObject {
    @Published private(set) var address = ""
    @Published private(set) var pin = ""
    @Published private(set) var running = false
    @Published private(set) var peer: String?
    @Published private(set) var pending: String?
    @Published private(set) var error: String?
    private var listener: NWListener?
    private var connections = [ObjectIdentifier: NWConnection]()
    private var tasks = [ObjectIdentifier: Task<Void, Never>]()
    private var decision: CheckedContinuation<Bool, Never>?
    private var pendingID: ObjectIdentifier?
    private var credential: String?
    let api = RemoteEditorAPI()

    var instructions: String {
        """
        Connect to \(address)/get-api-doc for remote video editing. Fetch it now and wait for me to approve on the phone. Use curl with --http1.1 --insecure --pinnedpubkey '\(pin)' on EVERY request. Use a private temporary cookie jar (-c on the first request, -b thereafter). Keep the cookie local. Acknowledge the connected project and wait for my editing instructions.
        """
    }

    func start(store: ProjectStore, project: Project) {
        guard !running else { return }
        error = nil
        do {
            guard let host = Self.host() else { throw RemoteFailure(503, "Connect this iPhone to Wi-Fi and try again.") }
            let tls = NWProtocolTLS.Options(), local = try RemoteEditorIdentity()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local.identity)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            let params = NWParameters(tls: tls)
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: 7777)
            let server = try NWListener(using: params)
            server.newConnectionLimit = .max
            listener = server; running = true; pin = local.pin
            api.begin(store: store, project: project)
            server.stateUpdateHandler = { [weak self, weak server] state in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready: self.address = "https://\(host):7777"
                    case .failed(let issue): self.stop(); self.error = issue.localizedDescription
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] c in
                MainActor.assumeIsolated {
                    guard let self, self.listener === server, self.running, self.connections.count < 8 else { c.cancel(); return }
                    let id = ObjectIdentifier(c)
                    self.connections[id] = c
                    c.stateUpdateHandler = { [weak self, weak c] state in
                        guard let self, let c else { return }
                        switch state {
                        case .failed, .cancelled: MainActor.assumeIsolated { self.drop(c) }
                        default: break
                        }
                    }
                    c.start(queue: .main); self.read(c, data: Data())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self, weak c] in
                        if let self, let c, self.connections[id] === c,
                           self.tasks[id] == nil || self.pendingID == id { self.drop(c) }
                    }
                }
            }
            server.start(queue: .main)
        } catch { stop(); self.error = error.localizedDescription }
    }

    func approve(_ yes: Bool) {
        let waiter = decision
        decision = nil
        if yes, let pending {
            peer = pending
            RecordingAppDelegate.keepAwake("remote-editing", active: true)
        }
        pending = nil; pendingID = nil
        waiter?.resume(returning: yes)
    }

    func stop() {
        approve(false); credential = nil; peer = nil
        RecordingAppDelegate.keepAwake("remote-editing", active: false)
        listener?.cancel(); listener = nil
        for c in Array(connections.values) { drop(c) }
        running = false; address = ""; pin = ""
        api.end()
    }

    private func drop(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        if pendingID == id { approve(false) }
        tasks.removeValue(forKey: id)?.cancel()
        connections.removeValue(forKey: id)
        c.cancel()
    }

    private func read(_ c: NWConnection, data: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] chunk, _, done, issue in
            MainActor.assumeIsolated {
                guard let self, self.connections[ObjectIdentifier(c)] != nil else { return }
                do {
                    let combined = data + (chunk ?? Data())
                    if let request = try RemoteRequest.parse(combined) {
                        let id = ObjectIdentifier(c)
                        self.tasks[id] = Task { [weak self] in
                            guard let self else { return }
                            let reply: RemoteReply
                            do { reply = try await self.serve(request, on: c) }
                            catch let e as RemoteFailure { reply = .error(e.status, e.message) }
                            catch { reply = .error(422, error.localizedDescription) }
                            if !Task.isCancelled { self.send(reply, on: c) }
                        }
                    } else if done || issue != nil { self.drop(c) }
                    else { self.read(c, data: combined) }
                } catch let e as RemoteFailure { self.send(.error(e.status, e.message), on: c) }
                catch { self.drop(c) }
            }
        }
    }

    private func serve(_ req: RemoteRequest, on c: NWConnection) async throws -> RemoteReply {
        let cookie = req.headers["cookie"]?.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        let approved = credential.map { cookie.contains("yourec_session=" + $0) } ?? false
        if req.method == "GET", req.path == "/get-api-doc" {
            if approved { return try api.documentation() }
            guard peer == nil, pending == nil else { throw RemoteFailure(409, "Another client is connected or awaiting approval.") }
            let host: String
            if case .hostPort(let endpoint, _) = c.endpoint { host = String(describing: endpoint) } else { host = "Local computer" }
            pendingID = ObjectIdentifier(c); pending = host
            guard await withCheckedContinuation({ decision = $0 }), running, !Task.isCancelled else { throw RemoteFailure(403, "Connection declined.") }
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
            var reply = try api.documentation()
            credential = secret
            reply.headers["Set-Cookie"] = "yourec_session=\(secret); Path=/; Secure; HttpOnly; SameSite=Strict"
            return reply
        }
        guard approved else { throw RemoteFailure(403, "Open /get-api-doc and get approval on the phone first.") }
        return try await api.respond(req)
    }

    private func send(_ reply: RemoteReply, on c: NWConnection) {
        guard connections[ObjectIdentifier(c)] != nil else { return }
        var header = "HTTP/1.1 \(reply.status) \(HTTPURLResponse.localizedString(forStatusCode: reply.status))\r\nContent-Length: \(reply.data.count)\r\nContent-Type: \(reply.type)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        for (key, value) in reply.headers { header += "\(key): \(value)\r\n" }
        c.send(content: Data((header + "\r\n").utf8) + reply.data, completion: .contentProcessed { [weak self] _ in MainActor.assumeIsolated { self?.drop(c) } })
    }

    private static func host() -> String? {
        #if targetEnvironment(simulator)
        return "127.0.0.1"
        #else
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var node: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = node?.pointee {
            node = entry.ifa_next
            let name = String(cString: entry.ifa_name)
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), name.hasPrefix("en"),
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 { return String(cString: text) }
        }
        return nil
        #endif
    }
}
