import Foundation
import Network

// All network errors exposed to the UI use fixed messages, never endpoints or raw responses.
private let networkQueue = DispatchQueue(label: "local.multibrowser.network", attributes: .concurrent)
private let headerEnd = Data("\r\n\r\n".utf8)

final class Stream {
    let connection: NWConnection
    private var pending = Data()

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak connection] state in
            if case .waiting = state { connection?.cancel() }
        }
        connection.start(queue: networkQueue)
    }
    convenience init(to endpoint: Endpoint) {
        self.init(NWConnection(host: NWEndpoint.Host(endpoint.host),
                               port: NWEndpoint.Port(rawValue: endpoint.port)!, using: .tcp))
    }
    func close() { connection.cancel() }
    func send(_ data: Data) async throws {
        if data.isEmpty { return }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil { c.resume(throwing: Notice("无法连接代理，请检查地址、端口和服务状态。")) }
                else { c.resume() }
            })
        }
    }
    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let bytes = data, !bytes.isEmpty { c.resume(returning: bytes) }
                else if error != nil { c.resume(throwing: Notice("连接已中断，请检查代理服务。")) }
                else { c.resume(returning: nil) }
            }
        }
    }
    func take(_ count: Int) async throws -> Data {
        while pending.count < count {
            guard let data = try await receive() else { throw Notice("代理提前关闭了连接。") }
            pending.append(data)
        }
        let part = Data(pending.prefix(count))
        pending.removeFirst(count)
        return part
    }
    func header() async throws -> Data {
        while pending.count <= 65536 {
            if let r = pending.range(of: headerEnd) {
                let bytes = Data(pending[..<r.upperBound])
                pending.removeSubrange(..<r.upperBound)
                return bytes
            }
            guard let data = try await receive() else { throw Notice("未收到 HTTP 代理响应。") }
            pending.append(data)
        }
        throw Notice("HTTP 代理响应头过长。")
    }
    func pipe(to other: Stream) async {
        do {
            try await other.send(pending)
            pending = Data()
            while let chunk = try await receive() { try await other.send(chunk) }
        } catch { }
        close()
        other.close()
    }
}

enum ProxyHandshake {
    static func status(_ header: Data) throws -> Int {
        let parts = String(decoding: header.prefix(128), as: UTF8.self).split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let code = Int(parts[1].prefix(3)) else {
            throw Notice("响应不是 HTTP，请核对代理类型。")
        }
        if code == 407 || code == 401 { throw Notice("HTTP 代理认证失败，请检查用户名和密码。") }
        return code
    }

    static func socksLogin(_ stream: Stream, _ creds: Credentials?) async throws {
        let method: UInt8 = creds == nil ? 0 : 2
        try await stream.send(Data([5, 1, method]))
        let result = try await stream.take(2)
        guard result[0] == 5 else { throw Notice("响应不是 SOCKS5，请核对代理类型。") }
        guard result[1] == method else { throw Notice("SOCKS5 代理不接受该认证方式。") }
        if let creds = creds {
            try creds.validate(for: .socks5)
            let user = Data(creds.username.utf8), pass = Data(creds.password.utf8)
            try await stream.send(Data([1, UInt8(user.count)]) + user + Data([UInt8(pass.count)]) + pass)
            guard try await stream.take(2) == Data([1, 0]) else {
                throw Notice("SOCKS5 代理认证失败，请检查用户名和密码。")
            }
        }
    }

    // Keep domain names intact for resolution by the SOCKS server.
    static func socksFrame(_ stream: Stream) async throws -> Data {
        var frame = try await stream.take(4)
        guard frame[0] == 5, frame[2] == 0 else { throw Notice("SOCKS5 响应格式错误。") }
        let size: Int
        switch frame[3] {
        case 1: size = 4
        case 4: size = 16
        case 3:
            let length = try await stream.take(1)
            frame.append(length)
            size = Int(length[0])
            guard size > 0 else { throw Notice("SOCKS5 域名无效。") }
        default: throw Notice("不支持的 SOCKS5 地址类型。")
        }
        frame.append(try await stream.take(size + 2))
        return frame
    }

    static func check(_ endpoint: Endpoint, _ creds: Credentials?) async throws {
        let stream = Stream(to: endpoint)
        let timeout = DispatchWorkItem { stream.close() }
        networkQueue.asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel(); stream.close() }
        if endpoint.socks {
            try await socksLogin(stream, creds)
            let domain = Data("example.com".utf8)
            try await stream.send(Data([5, 1, 0, 3, UInt8(domain.count)]) + domain + Data([1, 187]))
            guard try await socksFrame(stream)[1] == 0 else { throw Notice("SOCKS5 代理无法连接检测目标。") }
        } else {
            let auth = creds.map { "Proxy-Authorization: Basic \($0.basic)\r\n" } ?? ""
            let request = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\(auth)\r\n"
            try await stream.send(Data(request.utf8))
            let code = try status(try await stream.header())
            guard (200...299).contains(code) else { throw Notice("代理拒绝连接检测目标，HTTP 状态码 \(code)。") }
        }
    }
}

private final class Flow {
    let local: Stream
    let remote: Stream
    init(_ client: NWConnection, _ endpoint: Endpoint) {
        local = Stream(client)
        remote = Stream(to: endpoint)
    }
    func close() { local.close(); remote.close() }

    func run(socks: Bool, creds: Credentials?) async {
        // An unauthenticated proxy already speaks Chrome's protocol. Keep the
        // local relay in the path so suspension also closes existing tunnels.
        guard let creds = creds else {
            await forward()
            return
        }
        let timeout = DispatchWorkItem { [weak self] in self?.close() }
        networkQueue.asyncAfter(deadline: .now() + 25, execute: timeout)
        defer { timeout.cancel(); close() }
        do {
            if socks { try await negotiateSOCKS(creds) }
            else { try await negotiateHTTP(creds) }
            timeout.cancel()
            await forward()
        } catch {
            let failure = socks ? Data([5, 1, 0, 1, 0, 0, 0, 0, 0, 0]) :
                Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            try? await local.send(failure)
        }
    }

    private func forward() async {
        async let outbound: Void = local.pipe(to: remote)
        async let inbound: Void = remote.pipe(to: local)
        _ = await (outbound, inbound)
    }

    private func negotiateSOCKS(_ creds: Credentials) async throws {
        let greeting = try await local.take(2)
        guard greeting[0] == 5, greeting[1] > 0,
              try await local.take(Int(greeting[1])).contains(0) else {
            throw Notice("无效的 SOCKS5 请求。")
        }
        try await local.send(Data([5, 0]))
        let frame = try await ProxyHandshake.socksFrame(local)
        guard frame[1] == 1 else { throw Notice("仅支持 SOCKS5 TCP 连接。") }
        try await ProxyHandshake.socksLogin(remote, creds)
        try await remote.send(frame)
        let reply = try await ProxyHandshake.socksFrame(remote)
        guard reply[1] == 0 else { throw Notice("SOCKS5 上游连接失败。") }
        try await local.send(reply)
    }

    private func negotiateHTTP(_ creds: Credentials) async throws {
        let data = try await local.header()
        let lines = data.dropLast(4).split(separator: 10, omittingEmptySubsequences: false)
        guard let start = lines.first else { throw Notice("无效的 HTTP 请求。") }
        let parts = String(decoding: start, as: UTF8.self).trimmed.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { throw Notice("无效的请求行。") }
        let connect = parts[0] == "CONNECT"
        guard connect || parts[1].lowercased().hasPrefix("http://") ||
            parts[1].lowercased().hasPrefix("ws://") else { throw Notice("只接受代理请求。") }
        var forwarded = Data()
        var upgrade = false
        for (index, line) in lines.enumerated() {
            var field = Data(line)
            if field.last == 13 { field.removeLast() }
            guard !field.contains(13), !field.isEmpty else { throw Notice("无效的 HTTP 请求头。") }
            if index > 0 {
                let key = String(decoding: field.prefix(while: { $0 != 58 }), as: UTF8.self).trimmed.lowercased()
                if ["proxy-authorization", "proxy-connection", "connection"].contains(key) { continue }
                if key == "upgrade" { upgrade = true }
            }
            forwarded.append(field)
            forwarded.append(contentsOf: [13, 10])
        }
        // Plain HTTP is one request per upstream connection. CONNECT remains an opaque tunnel.
        if !connect {
            let policy = upgrade ? "Connection: Upgrade\r\n" : "Connection: close\r\nProxy-Connection: close\r\n"
            forwarded.append(Data(policy.utf8))
        }
        forwarded.append(Data("Proxy-Authorization: Basic \(creds.basic)\r\n\r\n".utf8))
        try await remote.send(forwarded)
        if connect {
            let reply = try await remote.header()
            let status = try ProxyHandshake.status(reply)
            guard (200...299).contains(status) else { throw Notice("HTTP 代理拒绝连接。") }
            try await local.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        }
    }
}

// One ephemeral, loopback-only listener per authenticated browser session.
// Mutable listener, flow and pause state are confined to queue. Probe calls
// share only immutable upstream configuration and read pause state on queue.
final class Relay: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "local.multibrowser.relay")
    private var flows: [UUID: Flow] = [:]
    private var stopped = false
    private var paused = false
    private var startup: CheckedContinuation<Endpoint, Error>?
    private let upstream: Endpoint
    private let creds: Credentials?
    private let failed: (@Sendable () -> Void)?

    init(_ endpoint: Endpoint, _ credentials: Credentials?, failed: (@Sendable () -> Void)? = nil) throws {
        upstream = endpoint
        creds = credentials
        self.failed = failed
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }
    func start() async throws -> Endpoint {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                guard !self.stopped else { c.resume(throwing: Notice("代理已关闭。")); return }
                self.startup = c
                self.listener.newConnectionHandler = { [weak self] client in
                    guard let self = self, !self.stopped, !self.paused, self.flows.count < 512 else {
                        client.cancel()
                        return
                    }
                    let flow = Flow(client, self.upstream)
                    let id = UUID()
                    self.flows[id] = flow
                    Task { [weak self, socks = self.upstream.socks, creds = self.creds] in
                        await flow.run(socks: socks, creds: creds)
                        self?.finished(id)
                    }
                }
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self = self else { return }
                    switch state {
                    case .ready:
                        if let port = self.listener.port, !self.stopped {
                            self.startup?.resume(returning: Endpoint(host: "127.0.0.1", port: port.rawValue,
                                                                    socks: self.upstream.socks))
                            self.startup = nil
                        }
                    case .failed, .cancelled:
                        if self.startup == nil && !self.stopped { self.failed?() }
                        self.close()
                    default: break
                    }
                }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                    if self?.startup != nil { self?.close() }
                }
            }
        }
    }
    // Hold the listener while paused. No other process can reuse Chrome's port.
    func pause() {
        queue.sync {
            paused = true
            flows.values.forEach { $0.close() }
            flows.removeAll()
        }
    }
    func resume() throws {
        try queue.sync {
            guard !stopped else { throw Notice("本机转发已停止，请重启环境。") }
            paused = false
        }
    }
    // Test a paused route without ever letting browser traffic through it.
    func probe<T>(local: Endpoint, _ operation: (Endpoint) async throws -> T) async throws -> T {
        if creds == nil { return try await operation(upstream) }
        if !queue.sync(execute: { paused }) { return try await operation(local) }
        let temporary = try Relay(upstream, creds)
        defer { temporary.stop() }
        let endpoint = try await temporary.start()
        return try await operation(endpoint)
    }
    private func finished(_ id: UUID) { queue.async { self.flows.removeValue(forKey: id) } }
    private func close() {
        if stopped { return }
        stopped = true
        startup?.resume(throwing: Notice("本地代理启动失败，请检查端口权限。"))
        startup = nil
        listener.cancel()
        flows.values.forEach { $0.close() }
        flows.removeAll()
    }
    func stop() { queue.async { self.close() } }
}
