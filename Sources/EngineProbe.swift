import Foundation

/// Test the actual executable through the same pipe used by production. The
/// probe owns its entire temporary directory and its closed network relay.
@MainActor
enum EngineProbe {
    static func run(_ build: EngineBuild) async throws -> EngineCheck {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mb-check-" + UUID().uuidString,isDirectory:true)
        let folder = root.appendingPathComponent("Profiles/\(UUID().uuidString)",isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let process = Process()
        defer { if !process.isRunning { try? fm.removeItem(at:root) } }
        let region = try ProxyRegion(country:"JP",timeZone:"Asia/Tokyo",latitude:35.7,longitude:139.7)
        let fp = BrowserFingerprint(id:UUID(),width:1180,height:740,scheme:.dark)
        try Isolation.prepare(folder,region:region)
        let relay = try Relay(Endpoint(host:"127.0.0.1",port:9,socks:false),nil)
        defer { relay.stop() }
        let endpoint = try await relay.start()
        relay.pause()
        let args = Browser.arguments(directory:folder,proxy:endpoint) + [
            "--headless=new","--no-pings","--disable-background-networking","--disable-component-update",
            "--disable-default-apps","--disable-extensions","--disable-domain-reliability","--disable-gpu",
            "--use-mock-keychain","--password-store=basic","--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"
        ]
        process.standardError = FileHandle.nullDevice
        let settings = try ChromeSettings(process,executable:build.executable,arguments:args,fingerprint:fp,
                                          region:region,blocked:Set(SiteRestriction.allCases),expectedVersion:build.version)
        do { try process.run() } catch { throw Notice("内核无法启动，请检查系统兼容性及 macOS 安全提示。") }
        let outcome: Result<EngineCheck,Error>
        do {
            _ = try await settings.start(page:URL(string:"about:blank")!)
            let reading = try await settings.inspect(location:false)
            guard reading.major == build.version.major, reading.os == "macOS",
                  reading.language == region.language, reading.locale == region.language, reading.sameZone,
                  reading.scheme == "dark", reading.headerMatches == true else {
                throw Notice("内核实测与预期不一致，请检查语言、时区、配色和版本支持。")
            }
            var notes = settings.adjustments
            if reading.width != fp.width || reading.height != fp.height { notes.append("实际窗口尺寸受系统限制") }
            outcome = .success(EngineCheck(passed:true,message:"启动、版本、权限设置、新标签页、语言、时区和配色通过",
                                           protocolVersion:settings.protocolVersion,adjustments:notes))
        } catch { outcome = .failure(error) }
        if process.isRunning { await settings.requestClose() }
        settings.stop()
        for _ in 0..<50 where process.isRunning { try? await Task.sleep(nanoseconds:60_000_000) }
        if process.isRunning {
            process.terminate()
            for _ in 0..<30 where process.isRunning { try? await Task.sleep(nanoseconds:60_000_000) }
        }
        guard !process.isRunning else { throw Notice("检测进程未能正常退出，请检查内核。") }
        return try outcome.get()
    }
}
