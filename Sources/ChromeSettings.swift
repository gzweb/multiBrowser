import Foundation
import Darwin

/// One private DevTools pipe per Chrome process. No listening socket or extension.
/// User-initiated window sync runs in an isolated world. Never log protocol data.
@MainActor
final class ChromeSettings {
    private let input = Pipe()
    private let output = Pipe()
    private let writer = DispatchQueue(label: "local.multibrowser.settings")
    private let fingerprint: BrowserFingerprint
    private let region: ProxyRegion
    private let blocked: Set<SiteRestriction>
    private let expectedVersion: EngineVersion?
    private(set) var protocolVersion: String?
    private(set) var runtimeVersion: EngineVersion?
    private(set) var adjustments: [String] = []
    private struct Rejection: Error { let code: Int }
    private var serial = 0
    private var buffer = Data()
    private typealias Command = (String,[String:Any])
    private typealias Response = Result<[String:Any],Error>
    private var pending = [Int:(Response) -> Void]()
    private var ready: CheckedContinuation<String, Error>?
    private var startTarget: String?
    private var earlyResults: [String: Result<String, Error>]? = [:]
    private var closed = false
    private var sessions = Set<String>()
    private var pageTargets: [String:String] = [:]
    private var inspectionTarget: String?
    private var mainWindow: Int?
    weak var windowSync: WindowSync?
    var managedPages: [String:String] { pageTargets.filter { $0.value != inspectionTarget } }
    #if CHROME_TEST
    private var probeStage = "none"
    #endif
    var failed: (() -> Void)?

    init(_ process: Process, executable: URL, arguments: [String],
         fingerprint: BrowserFingerprint, region: ProxyRegion, blocked: Set<SiteRestriction> = [],
         expectedVersion: EngineVersion? = nil) throws {
        self.expectedVersion = expectedVersion
        self.blocked = blocked
        self.fingerprint = fingerprint
        self.region = region
        // Foundation only passes stdio to children. Duplicate the two pipes onto
        // Chrome's fd 3/4, then exec in place. All dynamic values are separate argv.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"exec 3<&0 4>&1 </dev/null >/dev/null; exec "$@""#,
                             "MultiBrowser", executable.path,
                             "--lang=" + region.language,
                             "--window-size=\(fingerprint.width),\(fingerprint.height)"] + arguments
        process.standardInput = input
        process.standardOutput = output
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw Notice("无法建立 Chrome 设置通道。")
        }
    }

    private static let autoAttach: [String: Any] = [
        "autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true,
        "filter": [["type": "page"], ["type": "iframe"]]
    ]
    private static let failure = Notice("未能在 Chrome 应用环境指纹，请检查浏览器版本并重试。")

    func start(page: URL) async throws -> BrowserReading? {
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // A live pipe stays open for the entire session. Read what is
            // available without waiting for a full buffer or EOF.
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                DispatchQueue.main.async { [weak self] in self?.receive(chunk) }
            }
            DispatchQueue.main.async { [weak self] in self?.stop() }
        }
        let identity = try await send("Browser.getVersion")
        guard let product = identity["product"] as? String, let token = product.split(separator:"/").last,
              let version = EngineVersion(String(token)),
              let protocolNumber = identity["protocolVersion"] as? String,
              protocolNumber.range(of:"^[0-9]{1,3}[.][0-9]{1,3}$",options:.regularExpression) != nil else {
            throw Notice("内核没有提供有效的版本或调试协议。")
        }
        guard expectedVersion == nil || version == expectedVersion else {
            throw Notice("实际启动版本与所选内核不一致，请刷新内核列表。")
        }
        runtimeVersion = version
        protocolVersion = protocolNumber
        try await send("Target.setAutoAttach", Self.autoAttach)
        // Scope to the current browser context. Never grant new permissions here.
        for item in blocked {
            try await send("Browser.setPermission", ["permission":["name":item.rawValue], "setting":"denied"])
        }
        #if CHROME_TEST
        // Only the headless fixture grants a permission. Real sites use Chrome's prompt.
        if !blocked.contains(.geolocation) {
            try await send("Browser.grantPermissions", ["origin":"http://browser.test", "permissions":["geolocation"]])
        }
        #endif
        let (id, session) = try await createPage(["newWindow": true, "width": fingerprint.width, "height": fingerprint.height])
        let window = try await send("Browser.getWindowForTarget", ["targetId": id], optionalWindow:true)
        if let windowID = window["windowId"] as? Int {
            mainWindow = windowID
            let bounds = ["width": fingerprint.width, "height": fingerprint.height]
            try await send("Browser.setWindowBounds", ["windowId": windowID, "bounds": bounds], optionalWindow:true)
        }
        let reading = try? await measure(id, session, url: nil, location: false)
        try await navigate(page, session)
        return reading
    }

    private func navigate(_ page: URL, _ session: String) async throws {
        let navigation = try await send("Page.navigate", ["url": page.absoluteString], to: session)
        guard navigation["errorText"] == nil else { throw Notice("无法打开环境页面。") }
    }

    // Attach events may precede createTarget. Match the precise new target,
    // never a website already open in the environment.
    private func createPage(_ options: [String: Any]) async throws -> (String, String) {
        guard ready == nil else { throw Self.failure }
        earlyResults = [:]
        var params = options
        params["url"] = "about:blank"
        let created: [String:Any]
        do { created = try await send("Target.createTarget", params) }
        catch let error as Rejection where error.code == -32602 && params["width"] != nil {
            adjust("新窗口改用启动尺寸参数")
            created = try await send("Target.createTarget", ["url":"about:blank","newWindow":true])
        }
        guard let id = created["targetId"] as? String, !closed else { throw Self.failure }
        do {
            let session: String = try await withCheckedThrowingContinuation { continuation in
                startTarget = id
                ready = continuation
                if let result = earlyResults?[id] { finishStart(result) }
                earlyResults = nil
                if options["background"] as? Bool == true {
                    // A background tab can remain uninitialised under memory
                    // pressure. Wake only our own pending probe, never a user tab.
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds:1_500_000_000)
                        guard let self = self, self.startTarget == id else { return }
                        self.adjust("后台核验页延迟，已激活本机核验页")
                        _ = try? await self.send("Target.activateTarget", ["targetId":id])
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                    guard self?.startTarget == id else { return }
                    #if CHROME_TEST
                    print("CHECK page.attachment.timeout")
                    #endif
                    self?.finishStart(.failure(Notice("新标签页初始化超时，请重试。")))
                }
            }
            return (id,session)
        } catch {
            _ = try? await send("Target.closeTarget",["targetId":id])
            throw error
        }
    }

    private func finishStart(_ result: Result<String, Error>) {
        ready?.resume(with: result)
        ready = nil
        startTarget = nil
    }

    func requestClose() async { _ = try? await send("Browser.close") }

    func stop() {
        guard !closed else { return }
        closed = true
        windowSync?.disconnected(self)
        sessions.removeAll()
        pageTargets.removeAll()
        finishStart(.failure(Self.failure))
        for request in pending.values { request(.failure(Self.failure)) }
        pending.removeAll()
        let handle = input.fileHandleForWriting
        writer.async { try? handle.close() }
    }

    @discardableResult
    func send(_ method: String, _ params: [String: Any] = [:],
              to session: String? = nil, optionalWindow: Bool = false) async throws -> [String: Any] {
        do { return try await request(method,params,to:session) }
        catch let error as Rejection {
            #if CHROME_TEST
            print("CHECK protocol \(method) \(error.code)")
            #endif
            if optionalWindow && [-32601,-32602,-32000].contains(error.code) {
                adjust("窗口控制受限，保留启动尺寸并实测窗口")
                return [:]
            }
            if method == "Target.createTarget", params["width"] != nil, error.code == -32602 { throw error }
            throw Notice("当前内核拒绝了 \(method)（\(error.code)），请运行兼容性检测或更换内核。")
        }
    }
    private func adjust(_ note: String) {
        if !adjustments.contains(note) { adjustments.append(note) }
    }
    private func request(_ method: String,_ params: [String:Any],to session: String?) async throws -> [String:Any] {
        try await requestBatch([(method,params)],to:session)
    }
    /// Write all commands in order before waiting for any reply. Chrome may
    /// defer replies for a new renderer until it receives its resume command.
    private func requestBatch(_ commands: [Command],to session: String?) async throws -> [String:Any] {
        guard !closed else { throw Self.failure }
        guard let method = commands.first?.0 else { return [:] }
        var data = Data()
        let first = serial+1
        for (name,params) in commands {
            serial += 1
            var command: [String: Any] = ["id":serial,"method":name,"params":params]
            command["sessionId"] = session
            data.append(try JSONSerialization.data(withJSONObject:command))
            data.append(0)
        }
        let ids = first...serial
        let packet = data
        let handle = input.fileHandleForWriting
        return try await withCheckedThrowingContinuation { continuation in
            var remaining = ids.count
            var failure: Error?
            for id in ids {
                pending[id] = { response in
                    if case .failure(let error) = response, failure == nil { failure = error }
                    remaining -= 1
                    if remaining == 0 {
                        if let failure { continuation.resume(throwing:failure) }
                        else { continuation.resume(with:response) }
                    }
                }
            }
            writer.async { [weak self] in
                do { try handle.write(contentsOf: packet) }
                catch { DispatchQueue.main.async { [weak self] in self?.stop() } }
            }
            // The first reply also waits for macOS to launch a newly copied app.
            // Keep later commands on the shorter interactive deadline.
            let starting = method == "Browser.getVersion" && runtimeVersion == nil
            let timeout: TimeInterval = starting ? 90 : 12
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                let late = ids.compactMap { self?.pending.removeValue(forKey:$0) }
                guard !late.isEmpty else { return }
                #if CHROME_TEST
                print("CHECK timeout \(method)")
                #endif
                let message = starting
                    ? "内核在 90 秒内未完成启动。请检查 macOS 的打开提示，再到「内核管理」重新检测。"
                    : "内核响应超时（\(method)），请稍后重试。"
                for response in late { response(.failure(Notice(message))) }
            }
        }
    }

    private func receive(_ data: Data) {
        guard !closed else { return }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0) {
            let packet = buffer[..<end]
            buffer.removeSubrange(...end)
            guard let json = try? JSONSerialization.jsonObject(with: packet) as? [String: Any] else { continue }
            if let id = json["id"] as? Int, let response = pending.removeValue(forKey: id) {
                if let error = json["error"] as? [String: Any] {
                    // Same-site tabs can share a renderer, whose ICU locale
                    // is process-wide. It already has this environment's locale.
                    if error["message"] as? String == "Another locale override is already in effect" {
                        response(.success([:]))
                        continue
                    }
                    response(.failure(Rejection(code:error["code"] as? Int ?? 0)))
                }
                else { response(.success(json["result"] as? [String: Any] ?? [:])) }
                continue
            }
            guard let params = json["params"] as? [String: Any] else { continue }
            if let tab = json["sessionId"] as? String, let method = json["method"] as? String {
                windowSync?.receive(self, tab, method, params)
            }
            guard let session = params["sessionId"] as? String else { continue }
            switch json["method"] as? String {
            case "Target.attachedToTarget":
                let info = params["targetInfo"] as? [String: Any]
                let target = info?["targetId"] as? String ?? ""
                sessions.insert(session)
                let page = info?["type"] as? String == "page" && !target.isEmpty
                if page { pageTargets[session] = target }
                let opener = info?["openerId"] as? String
                let owner = page && info?["subtype"] == nil ? windowSync : nil
                Task {
                    // Finish initializing and resuming the new target before
                    // sync starts issuing any page commands on this session.
                    let configured = await apply(session, target: target, newSyncPage:owner != nil)
                    if configured, pageTargets[session] == target, windowSync === owner {
                        owner?.attached(self,session:session,opener:opener)
                    }
                }
            case "Target.detachedFromTarget":
                windowSync?.disconnected(self, session:session)
                sessions.remove(session)
                pageTargets[session] = nil
            default: break
            }
        }
        if buffer.count > 4 * 1024 * 1024 { stop() }
    }

    private func apply(_ session: String, target: String, newSyncPage: Bool) async -> Bool {
        let result: Result<String, Error>
        do {
            try await send("Target.setAutoAttach", Self.autoAttach, to: session)
            let setup: [Command] = [
                ("Emulation.setTimezoneOverride",["timezoneId":region.timeZone]),
                ("Emulation.setLocaleOverride",["locale":region.language]),
                ("Emulation.setGeolocationOverride",["latitude":region.latitude,"longitude":region.longitude,"accuracy":10000]),
                ("Emulation.setEmulatedMedia",["features":[["name":"prefers-color-scheme","value":fingerprint.scheme.rawValue]]]),
                ("Runtime.runIfWaitingForDebugger",[:])
            ]
            if newSyncPage { _ = try await requestBatch(setup,to:session) }
            else { for (method,params) in setup { try await send(method,params,to:session) } }
            result = .success(session)
        } catch {
            guard sessions.contains(session) else { return false }
            result = .failure(error)
            failed?()
            // A closed or incompatible target must never leave a tab paused.
            _ = try? await send("Runtime.runIfWaitingForDebugger", to: session)
        }
        if startTarget == target { finishStart(result) }
        else { earlyResults?[target] = result }
        if case .success = result { return true }
        return false
    }
}

extension ChromeSettings: WindowEndpoint {
    func setDock(number: String, image: Data?) async -> Bool {
        var args: [String:Any] = ["badgeLabel":number]
        if let image = image { args["image"] = image.base64EncodedString() }
        if (try? await send("Browser.setDockTile",args)) != nil { return true }
        if image != nil, (try? await send("Browser.setDockTile",["badgeLabel":number])) != nil { return true }
        return false
    }

    private func snapshot(_ result: [String:Any], id: Int) -> WindowSnapshot? {
        guard let values = result["bounds"] as? [String:Any],
              let left = values["left"] as? Int, let top = values["top"] as? Int,
              let width = values["width"] as? Int, let height = values["height"] as? Int else { return nil }
        let frame = WindowBox(left:left,top:top,width:width,height:height)
        guard frame.valid else { return nil }
        return WindowSnapshot(id:id,frame:frame,state:values["windowState"] as? String ?? "normal")
    }

    func primaryBounds() async -> WindowSnapshot? {
        if let id = mainWindow, let frame = try? await bounds(id) { return frame }
        return await windowList().first
    }

    /// Only page target identifiers are retained. Multiple tabs in one window
    /// must not consume multiple positions, and internal inspection pages are excluded.
    func windowList() async -> [WindowSnapshot] {
        var windows = [Int:WindowSnapshot]()
        let targets = Set(managedPages.values)
        for target in targets {
            guard let result = try? await send("Browser.getWindowForTarget",["targetId":target]),
                  let id = result["windowId"] as? Int, let value = snapshot(result,id:id) else { continue }
            windows[id] = value
        }
        if let id = mainWindow, windows[id] == nil, let frame = try? await bounds(id) { windows[id] = frame }
        if mainWindow.flatMap({ windows[$0] }) == nil { mainWindow = windows.keys.min() }
        return windows.values.sorted { a,b in
            if a.id == mainWindow { return true }
            if b.id == mainWindow { return false }
            return a.id < b.id
        }
    }

    private func bounds(_ id: Int) async throws -> WindowSnapshot {
        let result = try await send("Browser.getWindowBounds",["windowId":id])
        guard let window = snapshot(result,id:id) else { throw Notice("无法获取窗口位置。") }
        return window
    }
    func setState(_ id: Int, _ state: String) async throws {
        let current = try await bounds(id)
        if current.state == state { return }
        if current.state != "normal" && state != "normal" { try await setState(id,"normal") }
        try await send("Browser.setWindowBounds",["windowId":id,"bounds":["windowState":state]])
        for _ in 0..<30 {
            if try await bounds(id).state == state { return }
            try await Task.sleep(nanoseconds:60_000_000)
        }
        throw Notice("窗口状态切换未完成，请先退出全屏或稍后重试。")
    }

    func move(_ id: Int, to frame: WindowBox) async throws -> WindowSnapshot {
        guard frame.valid else { throw Notice("布局尺寸不可用。") }
        try await setState(id,"normal")
        try await send("Browser.setWindowBounds",["windowId":id,"bounds":frame.bounds])
        try await Task.sleep(nanoseconds:65_000_000)
        return try await bounds(id)
    }

    func reopen(_ page: URL) async throws {
        guard pageTargets.isEmpty, !closed, ready == nil else { throw Notice("请稍后重试打开窗口。") }
        let (target,session) = try await createPage(["newWindow":true,"width":fingerprint.width,"height":fingerprint.height])
        let window = try await send("Browser.getWindowForTarget",["targetId":target])
        mainWindow = window["windowId"] as? Int
        try await navigate(page,session)
    }
}

extension ChromeSettings {
    /// The only non-blank origin used for measurement is our own loopback page.
    func inspect(location: Bool) async throws -> BrowserReading {
        #if CHROME_TEST
        probeStage = "listener"
        defer { if probeStage != "done" {print("CHECK probe.stage \(probeStage)")} }
        #endif
        let probe = try LocalProbe()
        defer { probe.stop() }
        let url = try await probe.start(language: region.language)
        #if CHROME_TEST
        probeStage = "create"
        #endif
        let (id, session) = try await createPage(["background": !location])
        inspectionTarget = id
        defer { inspectionTarget = nil }
        do {
            #if CHROME_TEST
            if location, let port = url.port {
                try await send("Browser.grantPermissions", ["origin": "http://127.0.0.1:\(port)", "permissions": ["geolocation"]])
            }
            #endif
            #if CHROME_TEST
            probeStage = "navigate"
            #endif
            try await navigate(url, session)
            #if CHROME_TEST
            probeStage = "measure"
            #endif
            let result = try await measure(id, session, url: url, location: location)
            #if CHROME_TEST
            probeStage = "close"
            #endif
            try await send("Target.closeTarget", ["targetId": id])
            #if CHROME_TEST
            probeStage = "done"
            #endif
            return result
        } catch {
            _ = try? await send("Target.closeTarget", ["targetId": id])
            throw error
        }
    }

    private func measure(_ id: String, _ session: String, url: URL?, location: Bool) async throws -> BrowserReading {
        guard let version = runtimeVersion else { throw Self.failure }
        let target = url?.absoluteString ?? "about:blank"
        let zone = String(decoding: try JSONEncoder().encode(region.timeZone), as: UTF8.self)
        let expression = """
        (() => {
          if (location.href !== '\(target)' || !document.body) return null
          const timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone
          return {
            os: navigator.platform.startsWith('Mac') ? 'macOS' : '其他',
            screenWidth: screen.width, screenHeight: screen.height,
            actualWidth: window.outerWidth, actualHeight: window.outerHeight,
            cores: navigator.hardwareConcurrency || null, memory: Math.round(navigator.deviceMemory || 0) || null,
            major: Number((navigator.userAgent.match(/Chrome\\/(\\d+)/) || [0,0])[1]),
            language: navigator.language, locale: Intl.NumberFormat().resolvedOptions().locale, timeZone,
            sameZone: timeZone === new Intl.DateTimeFormat('en', {timeZone:\(zone)}).resolvedOptions().timeZone,
            scheme: matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light',
            header: document.body.dataset.language
          }
        })()
        """
        // Navigation can be acknowledged before the local document has committed.
        for _ in 0..<60 {
            let response: [String:Any]
            do {
                response = try await request("Runtime.evaluate", ["expression": expression, "returnByValue": true], to: session)
            } catch let error as Rejection where error.code == -32000 && sessions.contains(session) {
                // Chrome may replace the renderer between navigation and commit.
                // Retry only the read-only measurement on our own target.
                try await Task.sleep(nanoseconds:80_000_000)
                continue
            }
            if let result = response["result"] as? [String: Any], let values = result["value"] as? [String: Any],
               url == nil || values["header"] is String {
                #if CHROME_TEST
                if url != nil { probeStage = "bounds" }
                #endif
                var reading = try JSONDecoder().decode(BrowserReading.self, from: JSONSerialization.data(withJSONObject: values))
                let window = try await send("Browser.getWindowForTarget", ["targetId": id], optionalWindow:true)
                let bounds = window["bounds"] as? [String: Any]
                guard let width = (bounds?["width"] ?? values["actualWidth"]) as? Int,
                      let height = (bounds?["height"] ?? values["actualHeight"]) as? Int,
                      width > 0, height > 0 else {
                    try await Task.sleep(nanoseconds:80_000_000)
                    continue
                }
                reading.chromeVersion = version.string
                reading.width = width
                reading.height = height
                if url != nil { reading.headerMatches = values["header"] as? String == "true" }
                if location, let url = url {
                    #if CHROME_TEST
                    probeStage = "location"
                    #endif
                    reading.locationMatches = try await verifyPosition(session, url)
                }
                return reading
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        throw Self.failure
    }

    private func verifyPosition(_ session: String, _ url: URL) async throws -> Bool? {
        // Coordinates never leave Chrome. Do not grant permissions in the app.
        let expression = """
        new Promise(resolve => {
          if (location.href !== '\(url.absoluteString)' || !navigator.geolocation) return resolve(null)
          const timer = setTimeout(() => resolve(null), 8500)
          navigator.geolocation.getCurrentPosition(({coords}) => {
            clearTimeout(timer)
            resolve(Math.abs(coords.latitude - \(region.latitude)) < 0.00001 &&
                    Math.abs(coords.longitude - \(region.longitude)) < 0.00001)
          }, () => resolve(null), {timeout:7000,maximumAge:0})
        })
        """
        let reply = try await send("Runtime.evaluate", ["expression": expression, "returnByValue": true,
            "awaitPromise": true, "userGesture": true], to: session)
        return (reply["result"] as? [String: Any])?["value"] as? Bool
    }
}
