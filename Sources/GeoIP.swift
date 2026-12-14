import Foundation

enum GeoIP {
    enum Provider: String, CaseIterable {
        case primary = "https://ipwho.is/?fields=success,country_code,timezone.id,latitude,longitude"
        case backup = "https://ipapi.co/json/"
    }
    private struct BackupResponse: Decodable {
        let error: Bool?
        let country_code, timezone: String
        let latitude, longitude: Double
    }
    private struct Response: Decodable {
        struct Zone: Decodable { let id: String }
        let success: Bool
        let country_code: String
        let timezone: Zone
        let latitude, longitude: Double
    }

    static func parse(_ data: Data, from provider: Provider = .primary) throws -> ProxyRegion {
        if provider == .backup {
            guard data.count <= 16384, let response = try? JSONDecoder().decode(BackupResponse.self, from: data),
                  response.error != true else { throw Notice("备用服务未返回有效的代理地区。") }
            return try ProxyRegion(country: response.country_code, timeZone: response.timezone,
                                   latitude: response.latitude, longitude: response.longitude)
        }
        guard data.count <= 16384, let response = try? JSONDecoder().decode(Response.self, from: data),
              response.success else { throw Notice("未获取到有效的代理地区。") }
        return try ProxyRegion(country: response.country_code, timeZone: response.timezone.id,
                               latitude: response.latitude, longitude: response.longitude)
    }

    /// Use the *same* endpoint as Chrome, including its already authenticated
    /// loopback relay. No credentials, shell interpolation or system proxy fallback.
    static func lookup(_ endpoint: Endpoint) async throws -> ProxyRegion {
        try await resolve { provider in
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try request(endpoint, provider) })
                }
            }
        }
    }

    static func resolve(_ fetch: (Provider) async throws -> Data) async throws -> ProxyRegion {
        for provider in Provider.allCases {
            try Task.checkCancellation()
            if let region = try? parse(await fetch(provider), from: provider) { return region }
        }
        throw Notice("主备地区服务均不可用。")
    }

    private static func request(_ endpoint: Endpoint, _ provider: Provider) throws -> Data {
        let failure = Notice("无法通过当前代理匹配地区，请检查线路后重试。")
        guard Environment.validHost(endpoint.host), endpoint.port > 0 else { throw failure }
        let proxy = endpoint.socks ? endpoint.urlString.replacingOccurrences(of: "socks5://", with: "socks5h://")
                                   : endpoint.urlString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.environment = [:]
        process.arguments = [
            "--disable", "--silent", "--fail", "--proto", "=https",
            "--proxy", proxy, "--noproxy", "", "--connect-timeout", "3", "--max-time", "6",
            "--max-filesize", "16384", "--write-out", "\n%{http_code}",
            provider.rawValue
        ]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        var data = Data()
        while let part = try pipe.fileHandleForReading.read(upToCount: 4096), !part.isEmpty {
            data.append(part)
            guard data.count <= 16388 else { throw failure }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, data.suffix(4) == Data("\n200".utf8) else { throw failure }
        return data.dropLast(4)
    }
}
