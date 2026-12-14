import Foundation
import Darwin

// The controller is read-only. No PUT /proxies, no switching an existing selector.
enum NodeDirectory {
    private struct Entry: Decodable {
        var type: String
        var all: [String]?
        var name: String?
    }
    private struct Result: Decodable { var proxies: [String: Entry] }

    static var root: URL {
        FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("io.github.clash-verge-rev.clash-verge-rev",isDirectory:true)
    }
    static var script: URL { root.appendingPathComponent("profiles/Script.js") }
    static var endpoints: [String] {
        ["/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock",
         FileManager.default.temporaryDirectory.appendingPathComponent("verge-mihomo.sock").path,
         root.appendingPathComponent("verge-mihomo.sock").path]
    }

    static func parse(_ data: Data) throws -> [String] {
        let response = try JSONDecoder().decode(Result.self,from:data)
        let skipped = Set(["direct","reject","rejectdrop","compatible","pass","passrule","rematch","dns","selector","urltest",
                           "loadbalance","relay","fallback","null","reject-drop","reject-tinygif"])
        return response.proxies.compactMap { name, entry -> String? in
            guard entry.all == nil, !skipped.contains(entry.type.lowercased()), !name.isEmpty,
                  name.utf8.count <= 512, name == (entry.name ?? name),
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return nil }
            return name
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func read() throws -> [String] {
        for socket in endpoints {
            if let data = try? request(path:socket), let names = try? parse(data), !names.isEmpty { return names }
        }
        throw Notice("没有读到本机 Clash 节点。请先启动 Clash Verge、启用订阅，再点刷新。")
    }

    private static func request(path: String) throws -> Data {
        let failure = Notice("无法读取 Clash 的本机节点接口。")
        var info = stat()
        guard lstat(path,&info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else { throw failure }
        let fd = socket(AF_UNIX,SOCK_STREAM,0)
        guard fd >= 0 else { throw failure }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec:2,tv_usec:0)
        var yes:Int32 = 1
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&yes,socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue:addr.sun_path) else { throw failure }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of:&addr.sun_path) { buf in
            bytes.withUnsafeBytes { src in buf.copyBytes(from:src) }
        }
        let connected = withUnsafePointer(to:&addr) { raw in
            raw.withMemoryRebound(to:sockaddr.self,capacity:1) {
                Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { throw failure }
        var uid:uid_t = 0
        var gid:gid_t = 0
        guard getpeereid(fd,&uid,&gid) == 0, uid == getuid() || uid == 0 else { throw failure }
        // HTTP/1.0 + Connection: close lets the Unix socket use EOF framing.
        let query = Data("GET /proxies HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        let wrote = query.withUnsafeBytes { Darwin.send(fd,$0.baseAddress,query.count,0) }
        guard wrote == query.count else { throw failure }
        var response = Data()
        var buffer = [UInt8](repeating:0,count:16384)
        while response.count <= 16*1024*1024 {
            let n = Darwin.recv(fd,&buffer,16384,0)
            if n == 0 { break }
            if n < 0 { throw failure }
            response.append(contentsOf:buffer.prefix(n))
        }
        guard response.count <= 16*1024*1024, let range = response.range(of:Data("\r\n\r\n".utf8)),
              String(decoding:response.prefix(16), as:UTF8.self).contains(" 200 ") else { throw failure }
        return Data(response[range.upperBound...])
    }
}

// A node maps to the same private listener after a refresh, even if its list position changes.
// Keep this function identical to the UTF-16 arithmetic in Integration/Clash.js.
struct NodeSettings: Codable {
    var multiplier: Int
    var key: String
    static let marker = "var multiBrowserSettings = "
    static func current() throws -> NodeSettings {
        guard let source = try? String(contentsOf:NodeDirectory.script,encoding:.utf8),
              let line = source.split(separator:"\n").first(where:{$0.hasPrefix(marker)}),
              let value = try? JSONDecoder().decode(NodeSettings.self,from:Data(line.dropFirst(marker.count).prefix(while:{$0 != ";"}).utf8)),
              (101...15000).contains(value.multiplier), value.key.count == 32, value.key.allSatisfy(\.isHexDigit)
        else { throw Notice("未安装节点端口脚本。请运行项目的接入工具并在 Clash Verge 中重新载入配置。") }
        return value
    }
    func map(_ node: String) -> (Endpoint, Credentials) {
        var h = 7, k = 19
        for code in node.utf16 {
            h = (h * multiplier + Int(code)) % 2147483647
            k = (k * 131 + Int(code)) % 2147483647
        }
        let port = UInt16(21000 + h % 22000)
        let credential = Credentials(username:"mb-\(h)-\(k)",password:key)
        return (Endpoint(host:"127.0.0.1",port:port,socks:true), credential)
    }
}

struct NodeSource {
    var list: () throws -> [String] = NodeDirectory.read
    var settings: () throws -> NodeSettings = NodeSettings.current

    func route(_ name: String) async throws -> (Endpoint,Credentials) {
        let names = try list()
        guard names.contains(name) else {
            throw Notice("所选节点已不在当前订阅中，请编辑环境重新选择。")
        }
        let cfg = try settings()
        let (endpoint,credential) = cfg.map(name)
        guard !names.contains(where:{$0 != name && cfg.map($0).0.port == endpoint.port}) else {
            throw Notice("订阅中有两个节点映射到同一端口，请重新安装节点端口脚本。")
        }
        do { try await Self.verify(endpoint,credential) }
        catch { throw Notice("该节点的专用端口尚未就绪。请在 Clash Verge 中重新载入配置后重试，或检查节点是否仍可用。") }
        return (endpoint,credential)
    }

    static func verify(_ endpoint: Endpoint,_ creds: Credentials) async throws {
        let stream = Stream(to:endpoint)
        let timeout = DispatchWorkItem { stream.close() }
        DispatchQueue.global().asyncAfter(deadline:.now()+3, execute:timeout)
        defer {timeout.cancel();stream.close()}
        try await ProxyHandshake.socksLogin(stream,creds)
    }
}
