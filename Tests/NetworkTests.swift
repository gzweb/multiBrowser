import Foundation
import Network

final class MockListener {
    let server: NWListener
    let queue = DispatchQueue(label: "test.fake")
    var ready: CheckedContinuation<UInt16, Error>?
    init(port:UInt16? = nil) throws {
        let params = NWParameters.tcp
        let chosen = port.flatMap { NWEndpoint.Port(rawValue:$0) } ?? .any
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: chosen)
        server = try NWListener(using: params)
    }
    func start(_ handler: @escaping (Stream) async throws -> Void) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { c in
            ready = c
            server.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.ready?.resume(returning: self.server.port!.rawValue)
                    self.ready = nil
                case .failed, .cancelled:
                    self.ready?.resume(throwing: Notice("listen"))
                    self.ready = nil
                default: break
                }
            }
            server.newConnectionHandler = { conn in
                let io = Stream(conn)
                Task {
                    do { try await handler(io) } catch { }
                    io.close()
                }
            }
            server.start(queue: queue)
        }
    }
    func stop() { server.cancel() }
}

let dummy = Credentials(username: "sample", password: "fictional:example!")
let fakeHost = Data("example.test".utf8)
let sampleRequest = Data([5,1,0,3,UInt8(fakeHost.count)]) + fakeHost + Data([1,187])
let fakeAck = Data([5,0,0,1,127,0,0,1,1,1])
let payload = Data("synthetic-stream-payload".utf8)

func expect(_ condition: Bool, _ name: String) throws {
    if !condition { throw Notice(name) }
}

func mockHTTP(_ stream: Stream) async throws {
    let header = String(decoding: try await stream.header(), as: UTF8.self)
    guard header.contains("\r\nProxy-Authorization: Basic \(dummy.basic)\r\n"),
          header.components(separatedBy: "Proxy-Authorization:").count == 2 else {
        try await stream.send(Data("HTTP/1.1 407 Auth Required\r\nContent-Length: 0\r\n\r\n".utf8))
        return
    }
    if header.hasPrefix("POST http://example.test/ ") && header.contains("Connection: close\r\n") {
        try expect(try await stream.take(payload.count) == payload, "HTTP.body")
        try await stream.send(Data("HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8) + payload)
    } else if header.hasPrefix("CONNECT ") {
        try await stream.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        if header.hasPrefix("CONNECT example.test:443 ") {
            let input = try await stream.take(payload.count)
            try await stream.send(input)
        }
    }
}

func mockSOCKS(_ stream: Stream) async throws {
    try expect(try await stream.take(3) == Data([5,1,2]), "SOCKS.method")
    try await stream.send(Data([5,2]))
    let userInfo = try await stream.take(2)
    let user = try await stream.take(Int(userInfo[1]))
    let length = try await stream.take(1)
    let pass = try await stream.take(Int(length[0]))
    guard userInfo[0] == 1, user == Data(dummy.username.utf8), pass == Data(dummy.password.utf8) else {
        try await stream.send(Data([1,1]))
        return
    }
    try await stream.send(Data([1,0]))
    let frame = try await ProxyHandshake.socksFrame(stream)
    try await stream.send(fakeAck)
    if frame == sampleRequest {
        let input = try await stream.take(payload.count)
        try await stream.send(input)
    }
}

func exercise(_ endpoint: Endpoint, post: Bool = false) async throws {
    let client = Stream(to: endpoint)
    defer { client.close() }
    if endpoint.socks {
        try await client.send(Data([5,1,0]))
        try expect(try await client.take(2) == Data([5,0]), "SOCKS.client")
        try await client.send(sampleRequest + payload)
        try expect(try await client.take(10) == fakeAck, "SOCKS.reply")
    } else {
        let start = post ? "POST http://example.test/ HTTP/1.1\r\nContent-Length: \(payload.count)\r\n" :
            "CONNECT example.test:443 HTTP/1.1\r\n"
        let h = start + "Host: example.test\r\nProxy-Authorization: Dummy\r\n\r\n"
        try await client.send(Data(h.utf8) + payload)
        try expect(try ProxyHandshake.status(try await client.header()) == 200, "HTTP.status")
    }
    try expect(try await client.take(payload.count) == payload, "relay.payload")
}

func networkTest(socks: Bool) async throws {
    let server = try MockListener()
    defer { server.stop() }
    let port = try await server.start(socks ? mockSOCKS : mockHTTP)
    let remote = Endpoint(host: "127.0.0.1", port: port, socks: socks)
    try await ProxyHandshake.check(remote, dummy)
    var rejected = false
    do { try await ProxyHandshake.check(remote, Credentials(username: "sample", password: "bad")) }
    catch { rejected = true }
    try expect(rejected, "invalid.auth")
    let relays = try (0..<5).map { _ in try Relay(remote, dummy) }
    defer { for r in relays { r.stop() } }
    var endpoints: [Endpoint] = []
    for r in relays { endpoints.append(try await r.start()) }
    try expect(Set(endpoints.map(\.port)).count == relays.count, "unique.port")
    try await withThrowingTaskGroup(of: Void.self) { group in
        for ep in endpoints {
            group.addTask { try await exercise(ep) }
            if !socks { group.addTask { try await exercise(ep, post: true) } }
        }
        try await group.waitForAll()
    }
    relays[0].pause()
    var blocked = false
    do { try await exercise(endpoints[0]) } catch { blocked = true }
    try expect(blocked, "paused.auth")
    try await relays[0].probe(local: endpoints[0]) { try await exercise($0) }
    try relays[0].resume()
    try await exercise(endpoints[0])
    server.stop()
    try await Task.sleep(nanoseconds: 200_000_000)
    do { try await exercise(endpoints[0]) }
    catch { return }
    throw Notice("disconnect")
}

#if !CHROME_TEST && !UITEST
private actor GeoProbe {
    private(set) var received = Set<String>()
    func accept(_ name: String) { received.insert(name) }
}

private func testSuspension() async throws {
    let server = try MockListener()
    defer { server.stop() }
    let port = try await server.start { stream in
        while let data = try await stream.receive() { try await stream.send(data) }
    }
    let relay = try Relay(Endpoint(host:"127.0.0.1",port:port,socks:false),nil)
    defer { relay.stop() }
    let local = try await relay.start()
    let first = Stream(to:local)
    defer { first.close() }
    try await first.send(payload)
    try expect(try await first.take(payload.count) == payload, "tunnel.open")
    relay.pause()
    let old = try? await first.receive()
    try expect(old == nil, "tunnel.closed")
    let blocked = Stream(to:local)
    defer { blocked.close() }
    try? await blocked.send(payload)
    let reply = try? await blocked.receive()
    try expect(reply == nil, "tunnel.blocked")
    try relay.resume()
    let second = Stream(to:local)
    defer { second.close() }
    try await second.send(payload)
    try expect(try await second.take(payload.count) == payload, "tunnel.resumed")
    print("PASS relay open disconnect existing block new resume")
}

private func testGeoIP() async throws {
    let valid = #"{"success":true,"country_code":"TW","timezone":{"id":"Asia/Taipei"},"latitude":25.04,"longitude":121.56}"#
    let result = try GeoIP.parse(Data(valid.utf8))
    let backup = #"{"country_code":"TW","timezone":"Asia/Taipei","latitude":25.04,"longitude":121.56}"#
    var attempts = [GeoIP.Provider]()
    let recovered = try await GeoIP.resolve { provider in
        attempts.append(provider)
        return provider == .primary ? Data("{}".utf8) : Data(backup.utf8)
    }
    try expect(recovered == result && attempts == [.primary,.backup], "backup.parse")
    attempts.removeAll()
    _ = try await GeoIP.resolve { provider in attempts.append(provider); return Data(valid.utf8) }
    try expect(attempts == [.primary], "backup.unneeded")
    try expect(result.language == "zh-TW" && result.timeZone == "Asia/Taipei" &&
               result.latitude == 25 && result.longitude == 121.6, "geo.parse")
    for (key, invalid) in [("true","false"), ("TW","QQ"), ("25.04","91"), ("121.56","-181"),
                            ("Asia/Taipei","Invalid/Region"), ("timezone","missing")] {
        let data = Data(valid.replacingOccurrences(of: key, with: invalid).utf8)
        try expect((try? GeoIP.parse(data)) == nil, "geo.invalid")
    }
    for socks in [false, true] {
        let probe = GeoProbe()
        let server = try MockListener()
        defer { server.stop() }
        let port = try await server.start { stream in
            let destinations = ["ipwho.is","ipapi.co"]
            let requested: String?
            if socks {
                let greeting = try await stream.take(2)
                _ = try await stream.take(Int(greeting[1]))
                try await stream.send(Data([5,0]))
                let frame = try await ProxyHandshake.socksFrame(stream)
                requested = destinations.first {
                    frame == Data([5,1,0,3,UInt8($0.utf8.count)]) + Data($0.utf8) + Data([1,187])
                }
            } else {
                let header = String(decoding: try await stream.header(), as: UTF8.self)
                requested = destinations.first { header.hasPrefix("CONNECT \($0):443 ") }
            }
            // Close locally before TLS. Neither DNS nor the request reaches the public service.
            if let name = requested { await probe.accept(name) }
        }
        let endpoint = Endpoint(host:"127.0.0.1", port:port, socks:socks)
        let response = try? await GeoIP.lookup(endpoint)
        let seen = await probe.received
        try expect(seen == ["ipwho.is","ipapi.co"] && response == nil, "geo.proxy.only")
    }
    print("PASS geo parse range timezone proxy.http proxy.socks5 remote.dns no.direct")
}

@main
struct NetworkTestMain {
    static func main() async {
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { print("FAIL timeout"); exit(1) }
        do {
            async let http: Void = networkTest(socks: false)
            async let socks: Void = networkTest(socks: true)
            _ = try await (http, socks)
            try await testGeoIP()
            try await testSuspension()
            print("PASS network HTTP.basic HTTP.plain HTTP.connect SOCKS5.auth wrong.password disconnect concurrent=10")
        } catch let e as Notice {
            print("FAIL network",e.message.allSatisfy { $0.isASCII } ? e.message : "handshake")
            exit(1)
        } catch { print("FAIL network general"); exit(1) }
    }
}
#endif
