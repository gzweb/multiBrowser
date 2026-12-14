import Foundation
import AppKit

struct Summary: Encodable {
    let id: UUID
    let name, group, host: String
    let port: Int
    let kind: Route
    let auth: Bool
    let state: String
    let livePort: UInt16?
    let problem: String?
    let busy: Bool
    let node: String?
    let fingerprint: BrowserFingerprint?
    let region: ProxyRegion?
    let usingCachedRegion: Bool
    let strictProxy: Bool
    let health: ProxyHealth?
    let report: FingerprintReport?
    let options: ProfileOptions
    let needsAuthentication: Bool
    let changedDevice: Bool
    let displayRegion: ProxyRegion?
}

struct Snapshot: Encodable {
    var profiles: [Summary]
    var clash: Detection
    var chrome: Bool
    var limit: Int
    var nodes: [String]
    var nodeWarning: String?
    var audit: [IsolationRow]? = nil
    var templates = [ProfileTemplate]()
}

enum Browser {
    static let maxCount = 10

    static func executable() -> URL? {
        let fm = FileManager.default
        for base in [URL(fileURLWithPath: "/Applications"), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")] {
            let app = base.appendingPathComponent("Google Chrome.app")
            let binary = app.appendingPathComponent("Contents/MacOS/Google Chrome")
            if fm.isExecutableFile(atPath: binary.path) { return binary }
        }
        return nil
    }

    static func arguments(directory: URL, proxy: Endpoint) -> [String] {
        Isolation.flags(directory) + ["--user-data-dir=\(directory.path)", "--proxy-server=\(proxy.urlString)",
         "--no-first-run", "--no-default-browser-check", "--disable-background-mode",
         "--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
         "--remote-debugging-pipe", "--no-startup-window"]
    }

    static func hasActiveLock(_ directory: URL) -> Bool {
        Isolation.lockPID(directory) != nil
    }

    static func prepare(_ directory: URL, _ item: Environment) throws {
        try Isolation.prepare(directory, region: item.displayRegion)
        let name = item.name.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let mode = item.node == nil ? (item.kind == .clash ? "Clash Verge" : item.kind.rawValue.uppercased()) : "Clash · 指定节点"
        let html = """
        <!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta http-equiv="Content-Security-Policy"
        content="default-src 'none'; style-src 'unsafe-inline'"><title>\(name) · MultiBrowser</title>
        <style>body{font:15px -apple-system,BlinkMacSystemFont,sans-serif;background:#f5f7fa;color:#1a3043;
        display:grid;place-items:center;height:100vh;margin:0;text-align:center}
        h1{font-size:34px;margin:18px 0;max-width:80vw;overflow-wrap:anywhere}
        b{color:#087d70}p{color:#627086}kbd{font:500 14px -apple-system;padding:4px 8px;
        border:1px solid #d4dee5;background:white;border-radius:5px;margin:6px}</style>
        <main><b>MultiBrowser &nbsp; / &nbsp; \(mode)</b><h1>\(name)</h1>
        <p>当前浏览器环境 &nbsp; · &nbsp; 按<kbd>⌘ L</kbd>输入网址</p></main></html>
        """
        try Data(html.utf8).write(to: directory.appendingPathComponent("Start.html"), options: .atomic)
    }
}

@MainActor
final class Controller {
    private final class Session {
        var phase = "starting"
        var process: Process?
        var relay: Relay?
        var local: Endpoint?
        var monitor: Task<Void, Never>?
        var health = ProxyHealth()
        var report: FingerprintReport?
        var changedDevice = false
        var settings: ChromeSettings?
        var usingCachedRegion = false
        var port: UInt16?
        var closeAttempt = 0
    }

    let catalog: Catalog
    private var sessions = [UUID: Session]()
    private var problems = [UUID: String]()
    private var testing = Set<UUID>()
    private let sampler = ResourceSampler()
    private var reserved = Set<UUID>()
    private(set) var backupBusy = false
    private let chrome: () -> URL?
    private let detect: () -> Detection
    private let nodeSource: NodeSource
    private var nodes = [String]()
    private var nodeWarning: String?
    private let launchOptions: (URL, Endpoint) -> [String]
    private let lookup: (Endpoint) async throws -> ProxyRegion
    private let connect: (Endpoint) async throws -> Void
    private let monitorInterval: UInt64
    private let startPage: (URL) -> URL
    private var exiting = false
    var whenIdle: (() -> Void)?
    var cancelExit: (() -> Void)?
    var changed: (() -> Void)?
    var proxyAlert: (() -> Void)?
    var isActive: Bool { !sessions.isEmpty }

    init(catalog: Catalog, chrome: @escaping () -> URL? = Browser.executable,
         detect: @escaping () -> Detection = Detection.current,
         options: @escaping (URL, Endpoint) -> [String] = Browser.arguments,
         nodeSource: NodeSource = NodeSource(),
         lookup: @escaping (Endpoint) async throws -> ProxyRegion = GeoIP.lookup,
         connect: @escaping (Endpoint) async throws -> Void = { try await ProxyHandshake.check($0, nil) },
         monitorInterval: UInt64 = 60_000_000_000,
         startPage: @escaping (URL) -> URL = { $0.appendingPathComponent("Start.html") }) {
        self.nodeSource = nodeSource
        self.catalog = catalog
        self.chrome = chrome
        self.detect = detect
        self.launchOptions = options
        self.lookup = lookup
        self.connect = connect
        self.monitorInterval = monitorInterval
        self.startPage = startPage
    }

    func refreshNodes() {
        do {
            nodes = try nodeSource.list()
            nodeWarning = nil
            _ = try nodeSource.settings()
        } catch {
            nodeWarning = (error as? Notice)?.message ?? "读取节点失败，请重新打开 Clash Verge 后刷新。"
        }
    }

    func inspectIsolation() -> [IsolationRow] {
        catalog.items.map { item in
            let session=sessions[item.id]
            return Isolation.audit(item,catalog.profile(item.id),process:session?.process,phase:session?.phase)
        }
    }

    func showDownloads(_ id:UUID) throws {
        let row=try catalog.find(id)
        let folder=try Isolation.openDownloads(catalog.profile(row.id))
        guard NSWorkspace.shared.open(folder) else {throw Notice("无法在访达中打开下载目录。")}
    }

    func snapshot() -> Snapshot {
        let rows = catalog.items.map { item -> Summary in
            let s = sessions[item.id]
            return Summary(id: item.id, name: item.name, group: item.group, host: item.host, port: item.port,
                           kind: item.kind, auth: item.credentialID != nil, state: s?.phase ?? "idle",
                           livePort: s?.port, problem: problems[item.id], busy: testing.contains(item.id) || reserved.contains(item.id),
                           node: item.node, fingerprint: item.fingerprint, region: item.region,
                           usingCachedRegion: s?.usingCachedRegion == true,
                           strictProxy: item.strictProxy == true, health: s?.health, report: s?.report,
                           options:item.options, needsAuthentication:item.needsAuthentication == true,
                           changedDevice:s?.changedDevice == true, displayRegion:item.displayRegion)
        }
        return Snapshot(profiles: rows, clash: detect(), chrome: chrome() != nil, limit: Browser.maxCount,
                        nodes: nodes, nodeWarning: nodeWarning, templates:catalog.templates)
    }

    private func requireIdle(_ id: UUID) throws {
        guard sessions[id] == nil, !testing.contains(id), !reserved.contains(id),
              !Browser.hasActiveLock(catalog.profile(id)) else {
            throw Notice("该环境正在使用，请先结束检测或关闭对应的 Chrome 窗口。")
        }
    }

    func save(_ drafts: [Draft]) throws {
        for draft in drafts {
            if let id = draft.id { try requireIdle(id) }
        }
        let chosen = Set(drafts.compactMap(\.node))
        if !chosen.isEmpty {
            refreshNodes()
            if let warning = nodeWarning { throw Notice(warning) }
            guard chosen.isSubset(of: Set(nodes)) else { throw Notice("所选节点已不在当前订阅中，请刷新并重新选择。") }
        }
        try catalog.save(drafts)
        for d in drafts { if let id = d.id { problems[id] = nil } }
    }

    func configure(_ ids: [UUID], options: ProfileOptions, group: String?) throws {
        for id in ids { try requireIdle(id) }
        try catalog.configure(ids:ids, options:options, group:group)
    }

    func resources(refresh: Bool) async -> [ResourceRow] {
        let targets = catalog.items.map { item in
            let process = sessions[item.id]?.process
            return ResourceSampler.Target(id:item.id, pid:process?.isRunning == true ? process?.processIdentifier : nil,
                                          folder:catalog.profile(item.id))
        }
        return await sampler.sample(targets,refresh:refresh)
    }

    func beginTransfer(_ ids: [UUID]) throws {
        guard !backupBusy, !exiting else { throw Notice("已有备份或恢复任务正在运行。") }
        for id in ids { try requireIdle(id) }
        reserved = Set(ids)
        backupBusy = true
        changed?()
    }
    func finishTransfer() {
        reserved.removeAll()
        backupBusy = false
        changed?()
    }
    func availableForBackup(_ id: UUID) -> Bool { (try? requireIdle(id)) != nil }
    func delete(_ id: UUID) throws {
        try requireIdle(id)
        try Isolation.validate(catalog.profile(id))
        try catalog.delete(id)
        problems[id] = nil
    }

    private func credential(_ env: Environment) throws -> Credentials? {
        guard let key = env.credentialID else { return nil }
        let result = try catalog.vault.get(key)
        try result.validate(for: env.kind)
        return result
    }

    private func route(_ row: Environment, _ detection: Detection) async throws -> (Endpoint,Credentials?) {
        if row.needsAuthentication == true { throw Notice("请先编辑已恢复的环境，重新设置代理认证。") }
        if let node = row.node {
            let (endpoint, creds) = try await nodeSource.route(node)
            return (endpoint, creds)
        }
        return (try row.endpoint(detection:detection), try credential(row))
    }

    func test(_ id: UUID) async throws {
        guard !reserved.contains(id) else { throw Notice("环境正在备份。") }
        let row = try catalog.find(id)
        if let s = sessions[id] {
            try await checkRoute(id, s, region: false)
            if s.health.paused { throw Notice(s.health.reason ?? "代理转发已暂停。") }
            return
        }
        guard !testing.contains(id) else { throw Notice("该环境正在检测中。") }
        let auto = sessions[id]?.port.map { Detection(port: Int($0), source: "") } ?? detect()
        testing.insert(id)
        changed?()
        defer { testing.remove(id); changed?() }
        let (endpoint, login) = try await route(row, auto)
        try await ProxyHandshake.check(endpoint, login)
        problems[id] = nil
    }

    private func discard(_ id: UUID, _ session: Session) {
        guard sessions[id] === session else { return }
        session.monitor?.cancel()
        session.settings?.stop()
        session.relay?.stop()
        sessions[id] = nil
        changed?()
        if sessions.isEmpty && exiting { whenIdle?() }
    }

    private func open(_ row: Environment, _ executable: URL, _ detection: Detection, _ s: Session) async throws {
        let id = row.id
        let folder = catalog.profile(id)
        let (upstream, login) = try await route(row, detection)
        guard !exiting, s.phase == "starting" else { discard(id, s); return }
        s.port = upstream.port
        let relay = try Relay(upstream, login) { [weak self, weak s] in
            Task { @MainActor in
                guard let self = self, let s = s, self.sessions[id] === s else { return }
                self.pause(id, s, "本机代理转发已停止，请重启环境。")
            }
        }
        s.relay = relay
        let local = try await relay.start()
        s.local = local
        guard !exiting, s.phase == "starting" else { discard(id, s); return }
        guard let fingerprint = row.fingerprint else { throw Notice("环境指纹缺失。") }
        try await relay.probe(local: local, connect)
        guard !exiting, s.phase == "starting" else { discard(id, s); return }
        let region: ProxyRegion
        do {
            region = try await relay.probe(local: local, lookup)
        } catch {
            if row.strictProxy == true { throw Notice("严格模式要求实时匹配地区。主备查询均失败，已阻止启动。") }
            guard let cached = row.region else {
                throw Notice("无法匹配代理地区，且没有可复用的记录。请检查代理或稍后重试。")
            }
            region = cached
            s.usingCachedRegion = true
        }
        guard !exiting, s.phase == "starting" else { discard(id, s); return }
        guard !s.health.paused else { throw Notice("代理转发不可用，请重新启动。") }
        s.health.mark(region: !s.usingCachedRegion)
        if let old = row.region, !s.usingCachedRegion, !old.agrees(with: region) {
            s.health.previousRegion = old.country + " · " + old.timeZone
            proxyAlert?()
        }
        try catalog.storeRegion(region, for: row)
        try Browser.prepare(folder, catalog.find(id))
        let process = Process()
        let arguments = launchOptions(folder, local)
        process.standardError = FileHandle.nullDevice
        if arguments.contains("--remote-debugging-pipe") {
            let settings = try ChromeSettings(process, executable: executable, arguments: arguments,
                                              fingerprint: fingerprint, region: try row.regionMode.resolve(region), blocked:row.privacy)
            settings.failed = { [weak self, weak s] in
                guard let self = self, let s = s, self.sessions[id] === s, s.phase == "running" else { return }
                self.problems[id] = "部分页面未能应用环境指纹，请关闭并重启环境。"
                self.changed?()
            }
            s.settings = settings
        } else {
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
        }
        process.terminationHandler = { [weak self, weak s] child in
            Task { @MainActor in
                guard let self = self, let s = s, self.sessions[id] === s else { return }
                #if CHROME_TEST
                if s.phase != "stopping" { print("CHECK early.exit=\(child.terminationStatus) reason=\(child.terminationReason.rawValue)") }
                #endif
                if child.terminationStatus != 0 && s.phase == "running" {
                    self.problems[id] = "Chrome 已意外退出，请重试。"
                }
                self.discard(id, s)
            }
        }
        s.process = process
        try process.run()
        var reading: BrowserReading?
        if let settings = s.settings {
            do { reading = try await settings.start(page: startPage(folder)) }
            catch {
                if process.isRunning && s.phase == "starting" { process.terminate() }
                throw error
            }
        }
        guard sessions[id] === s, s.phase == "starting", process.isRunning else { return }
        s.phase = "running"
        report(try catalog.find(id), s, reading)
        monitor(id, s)
        changed?()
    }

    func start(_ ids: [UUID]) async throws {
        guard !exiting, let executable = chrome() else { throw Notice("请先在应用程序目录中安装 Google Chrome。") }
        var unique = Set<UUID>()
        let rows = try ids.filter { unique.insert($0).inserted && sessions[$0] == nil }.map { try catalog.find($0) }
        guard !rows.isEmpty else { throw Notice("没有可启动的环境。") }
        guard sessions.count + rows.count <= Browser.maxCount else {
            throw Notice("同时最多启动 10 个环境，当前还可启动 \(Browser.maxCount - sessions.count) 个。")
        }
        for row in rows {
            try requireIdle(row.id)
            try Isolation.validate(catalog.profile(row.id))
        }
        let detected = detect()
        let reservations = rows.map { row -> (Environment, Session) in
            let session = Session()
            sessions[row.id] = session
            problems[row.id] = nil
            return (row, session)
        }
        changed?()
        // Stagger launches while allowing slow proxy lookups to overlap.
        let launches = reservations.enumerated().map { index, pair in
            Task { @MainActor () -> String? in
                let (row, session) = pair
                if index > 0 { try? await Task.sleep(nanoseconds: UInt64(index) * 160_000_000) }
                if session.phase == "stopping" || exiting { discard(row.id, session); return nil }
                do { try await open(row, executable, detected, session); return nil }
                catch {
                    let message = (error as? Notice)?.message ?? "启动失败，请检查 Chrome 和本地数据目录。"
                    let stopped = session.phase == "stopping"
                    if !stopped { problems[row.id] = message }
                    discard(row.id, session)
                    return stopped ? nil : message
                }
            }
        }
        var failures: [String] = []
        for launch in launches {
            if let failure = await launch.value { failures.append(failure) }
        }
        if let first = failures.first {
            throw Notice(rows.count == 1 ? first : "\(failures.count) 个环境启动失败，请查看列表中的提示。")
        }
    }

    func focus(_ id: UUID) throws {
        guard let p = sessions[id]?.process, p.isRunning,
              let app = NSRunningApplication(processIdentifier: p.processIdentifier),
              app.activate(options: [.activateIgnoringOtherApps]) else {
            throw Notice("Chrome 窗口暂不可用。")
        }
    }

    private func close(_ id: UUID, _ s: Session) {
        guard s.phase != "stopping" else { return }
        s.phase = "stopping"
        s.closeAttempt += 1
        let attempt = s.closeAttempt
        guard let process = s.process, process.isRunning else { s.relay?.stop(); return }
        // Only test stand-ins without a Chrome pipe use a termination signal.
        guard let settings = s.settings else {
            process.terminate()
            return
        }
        Task { @MainActor [weak s, weak self] in
            // Address this exact instance. macOS can associate a shell-launched
            // browser with a different application record.
            await settings.requestClose()
            guard process.isRunning else { return }
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self = self, let s = s, self.sessions[id] === s, s.closeAttempt == attempt,
                  process.isRunning else { return }
            s.phase = "running"
            self.problems[id] = "Chrome 尚未退出，请前往窗口处理未保存的工作或退出提示，再重试。"
            if self.exiting { self.exiting = false; self.cancelExit?() }
            self.changed?()
        }
    }
    func stop(_ ids: [UUID]) {
        for id in ids { if let s = sessions[id] { close(id, s) } }
        changed?()
    }
    func shutdown() {
        exiting = true
        stop(Array(sessions.keys))
        if sessions.isEmpty { whenIdle?() }
    }
}

extension Controller {
    private func report(_ row: Environment, _ session: Session, _ reading: BrowserReading?) {
        guard let fingerprint = row.fingerprint, let region = row.displayRegion else { return }
        let isolated = Isolation.audit(row, catalog.profile(row.id), process: session.process, phase: session.phase)
        let policy = session.process?.arguments?.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp") == true
        session.report = FingerprintReport(fingerprint: fingerprint, region: region, reading: reading,
                                           isolation: isolated, webRTCPolicy: policy)
        do {
            let changed = try catalog.auditRecord(row.id,device:reading?.summary,review:session.report?.needsReview == true)
            if changed { session.changedDevice = true }
        } catch { problems[row.id] = "本次体检结果未能写入指纹档案，请检查磁盘空间。" }
    }

    private func pause(_ id: UUID, _ s: Session, _ reason: String) {
        guard sessions[id] === s, s.phase != "stopping" else { return }
        s.relay?.pause()
        let notify = !s.health.paused
        s.health.paused = true
        s.health.reason = reason
        changed?()
        if notify { proxyAlert?() }
    }

    private func monitor(_ id: UUID, _ s: Session) {
        let delay = monitorInterval
        s.monitor = Task { @MainActor [weak self, weak s] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                guard let self = self, let s = s, self.sessions[id] === s else { return }
                guard s.phase == "running", !s.health.paused, !s.health.checking else { continue }
                let age = Date().timeIntervalSince1970 - (s.health.regionAt ?? 0)
                try? await self.checkRoute(id, s, region: age >= 300 || age < 0)
            }
        }
    }

    private func checkRoute(_ id: UUID, _ s: Session, region: Bool, resume: Bool = false) async throws {
        guard sessions[id] === s, s.phase == "running", let relay = s.relay, let local = s.local,
              !s.health.checking else { throw Notice("环境状态正在变化或已有检测，请稍后再试。") }
        guard !s.health.paused || resume else { throw Notice("代理已暂停，请在指纹体检中复检并恢复。") }
        let row = try catalog.find(id)
        s.health.checking = true
        defer { s.health.checking = false; changed?() }
        changed?()
        let current: ProxyRegion?
        do {
            current = try await relay.probe(local: local) { [connect, lookup] endpoint in
                try await connect(endpoint)
                guard region, !Task.isCancelled else { return nil }
                return try? await lookup(endpoint)
            }
        } catch {
            pause(id, s, "代理连接或认证失败。请检查线路后复检。")
            throw Notice("无法通过代理建立检测隧道，已暂停转发。")
        }
        guard sessions[id] === s, s.phase == "running", !Task.isCancelled else { throw CancellationError() }
        s.health.mark(region: false)
        guard region else { return }
        guard let current = current, let original = row.region else {
            s.usingCachedRegion = true
            if row.strictProxy == true || s.health.paused {
                pause(id, s, "无法实时确认出口地区。主备服务恢复后请重新体检。")
            }
            return
        }
        s.health.mark(region: true)
        s.usingCachedRegion = false
        guard original.agrees(with: current) else {
            pause(id, s, "出口地区已变化（\(current.country) · \(current.timeZone)）。请恢复原线路后复检，或关闭并重开环境以使用新地区。")
            return
        }
        if resume && s.health.paused {
            try relay.resume()
            s.health.paused = false
            s.health.reason = nil
        }
    }

    func inspectFingerprint(_ id: UUID, location: Bool = false, resume: Bool = false) async throws {
        if location, try catalog.find(id).privacy.contains(.geolocation) { throw Notice("已禁止定位，请先在环境设置中解除限制。") }
        guard let s = sessions[id], s.phase == "running", !s.health.inspecting, !s.health.checking else {
            throw Notice("请在环境运行且没有其他检测时重试。")
        }
        s.health.inspecting = true
        changed?()
        defer { s.health.inspecting = false; changed?() }
        try await checkRoute(id, s, region: true, resume: resume)
        guard !s.health.paused else { throw Notice(s.health.reason ?? "代理仍处于暂停状态。") }
        guard let settings = s.settings else { return }
        let reading = try? await settings.inspect(location: location)
        guard sessions[id] === s, s.phase == "running" else { return }
        report(try catalog.find(id), s, reading)
        if reading == nil { throw Notice("本机核验未完成，请保持核验页打开后重试。") }
    }
}
