import Foundation
import Network

/// Single-use, script-free loopback page. Only compare the requested language.
/// Never echo or store request headers. An explicit location test uses Chrome's
/// normal site permission prompt, scoped to this temporary origin.
final class LocalProbe: @unchecked Sendable {
    private let server: NWListener
    private let queue = DispatchQueue(label: "local.multibrowser.probe")
    private let path = "/" + UUID().uuidString
    private var pending: CheckedContinuation<URL, Error>?

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        server = try NWListener(using: params)
    }

    func start(language: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            // All access to pending, including cancellation and timeout, uses queue.
            queue.sync { pending = continuation }
            server.stateUpdateHandler = { [weak self] state in
                guard let self = self, let waiting = self.pending else { return }
                switch state {
                case .ready:
                    guard let port = self.server.port,
                          let url = URL(string: "http://127.0.0.1:\(port)\(self.path)") else { return }
                    self.pending = nil
                    waiting.resume(returning: url)
                case .failed, .cancelled: self.cancel()
                default: break
                }
            }
            server.newConnectionHandler = { [path] connection in
                let stream = Stream(connection)
                let timeout = DispatchWorkItem { stream.close() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
                Task {
                    defer { timeout.cancel(); stream.close() }
                    let bytes = try await stream.header()
                    let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
                    guard lines.first == "GET \(path) HTTP/1.1" else { return }
                    let key = "accept-language:"
                    let header = lines.first { $0.lowercased().hasPrefix(key) }
                    let first = header?.dropFirst(key.count).split(whereSeparator: { $0 == "," || $0 == ";" }).first
                    let result = first.map { String($0).trimmed.lowercased() } == language.lowercased()
                    let body = """
                    <!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>MultiBrowser · 本机体检</title>
                    <body data-language="\(result)"><h2>MultiBrowser 正在本机核验</h2>
                    <p>如需核验定位，请在 Chrome 提示中选择本次允许。拒绝或关闭提示也可完成其余检查。</p>
                    <p>此页会自动关闭。定位只在本页比较，管理器只接收是否匹配。</p></body></html>
                    """
                    let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; frame-ancestors 'none'\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                    try await stream.send(Data((headers + body).utf8))
                }
            }
            server.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                if self?.pending != nil { self?.cancel() }
            }
        }
    }

    private func cancel() {
        pending?.resume(throwing: Notice("无法启动本机核验页面。"))
        pending = nil
        server.cancel()
    }
    func stop() { queue.async { self.cancel() } }
}
