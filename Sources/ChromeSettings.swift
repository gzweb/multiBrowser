import Foundation
import Darwin

/// One private DevTools pipe per Chrome process. No listening socket, extension
/// or script injected into the page. Do not log protocol messages or page URLs.
@MainActor
final class ChromeSettings {
    private let input = Pipe()
    private let output = Pipe()
    private let writer = DispatchQueue(label: "local.multibrowser.settings")
    private let fingerprint: BrowserFingerprint
    private let region: ProxyRegion
    private let blocked: Set<SiteRestriction>
    private var serial = 0
    private var buffer = Data()
    private var pending = [Int: CheckedContinuation<[String: Any], Error>]()
    private var ready: CheckedContinuation<String, Error>?
    private var startTarget: String?
    private var earlyResults: [String: Result<String, Error>]? = [:]
    private var closed = false
    private var sessions = Set<String>()
    var failed: (() -> Void)?

    init(_ process: Process, executable: URL, arguments: [String],
         fingerprint: BrowserFingerprint, region: ProxyRegion, blocked: Set<SiteRestriction> = []) throws {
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
        let window = try await send("Browser.getWindowForTarget", ["targetId": id])
        if let windowID = window["windowId"] as? Int {
            let bounds = ["width": fingerprint.width, "height": fingerprint.height]
            try await send("Browser.setWindowBounds", ["windowId": windowID, "bounds": bounds])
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
        let created = try await send("Target.createTarget", params)
        guard let id = created["targetId"] as? String, !closed else { throw Self.failure }
        let session: String = try await withCheckedThrowingContinuation { continuation in
            startTarget = id
            ready = continuation
            if let result = earlyResults?[id] { finishStart(result) }
            earlyResults = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                if self?.startTarget == id { self?.finishStart(.failure(Self.failure)) }
            }
        }
        return (id, session)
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
        sessions.removeAll()
        finishStart(.failure(Self.failure))
        for request in pending.values { request.resume(throwing: Self.failure) }
        pending.removeAll()
        let handle = input.fileHandleForWriting
        writer.async { try? handle.close() }
    }

    @discardableResult
    private func send(_ method: String, _ params: [String: Any] = [:],
                      to session: String? = nil) async throws -> [String: Any] {
        guard !closed else { throw Self.failure }
        serial += 1
        let id = serial
        var command: [String: Any] = ["id": id, "method": method, "params": params]
        command["sessionId"] = session
        let packet = try JSONSerialization.data(withJSONObject: command) + Data([0])
        let handle = input.fileHandleForWriting
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            writer.async { [weak self] in
                do { try handle.write(contentsOf: packet) }
                catch { DispatchQueue.main.async { [weak self] in self?.stop() } }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.pending.removeValue(forKey: id)?.resume(throwing: Self.failure)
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
                        response.resume(returning: [:])
                        continue
                    }
                    response.resume(throwing: Self.failure)
                }
                else { response.resume(returning: json["result"] as? [String: Any] ?? [:]) }
                continue
            }
            guard let params = json["params"] as? [String: Any],
                  let session = params["sessionId"] as? String else { continue }
            switch json["method"] as? String {
            case "Target.attachedToTarget":
                let info = params["targetInfo"] as? [String: Any]
                let target = info?["targetId"] as? String ?? ""
                sessions.insert(session)
                Task { await apply(session, target: target) }
            case "Target.detachedFromTarget":
                sessions.remove(session)
            default: break
            }
        }
        if buffer.count > 4 * 1024 * 1024 { stop() }
    }

    private func apply(_ session: String, target: String) async {
        let result: Result<String, Error>
        do {
            try await send("Target.setAutoAttach", Self.autoAttach, to: session)
            try await send("Emulation.setTimezoneOverride", ["timezoneId": region.timeZone], to: session)
            try await send("Emulation.setLocaleOverride", ["locale": region.language], to: session)
            try await send("Emulation.setGeolocationOverride", [
                "latitude": region.latitude, "longitude": region.longitude, "accuracy": 10000
            ], to: session)
            try await send("Emulation.setEmulatedMedia", ["features": [
                ["name": "prefers-color-scheme", "value": fingerprint.scheme.rawValue]
            ]], to: session)
            try await send("Runtime.runIfWaitingForDebugger", to: session)
            result = .success(session)
        } catch {
            guard sessions.contains(session) else { return }
            result = .failure(Self.failure)
            failed?()
            // A closed or incompatible target must never leave a tab paused.
            _ = try? await send("Runtime.runIfWaitingForDebugger", to: session)
        }
        if startTarget == target { finishStart(result) }
        else { earlyResults?[target] = result }
    }
}

extension ChromeSettings {
    /// The only non-blank origin used for measurement is our own loopback page.
    func inspect(location: Bool) async throws -> BrowserReading {
        let probe = try LocalProbe()
        defer { probe.stop() }
        let url = try await probe.start(language: region.language)
        let (id, session) = try await createPage(["background": !location])
        do {
            #if CHROME_TEST
            if location, let port = url.port {
                try await send("Browser.grantPermissions", ["origin": "http://127.0.0.1:\(port)", "permissions": ["geolocation"]])
            }
            #endif
            try await navigate(url, session)
            let result = try await measure(id, session, url: url, location: location)
            try await send("Target.closeTarget", ["targetId": id])
            return result
        } catch {
            _ = try? await send("Target.closeTarget", ["targetId": id])
            throw error
        }
    }

    private func measure(_ id: String, _ session: String, url: URL?, location: Bool) async throws -> BrowserReading {
        let actual = try await send("Browser.getVersion")
        guard let product = actual["product"] as? String, let version = product.split(separator: "/").last,
              version.count < 32, version.allSatisfy({ $0.isNumber || $0 == "." }) else { throw Self.failure }
        let target = url?.absoluteString ?? "about:blank"
        let zone = String(decoding: try JSONEncoder().encode(region.timeZone), as: UTF8.self)
        let expression = """
        (() => {
          if (location.href !== '\(target)' || !document.body) return null
          const timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone
          return {
            os: navigator.platform.startsWith('Mac') ? 'macOS' : '其他',
            screenWidth: screen.width, screenHeight: screen.height,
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
        for _ in 0..<24 {
            let response = try await send("Runtime.evaluate", ["expression": expression, "returnByValue": true], to: session)
            if let result = response["result"] as? [String: Any], let values = result["value"] as? [String: Any],
               url == nil || values["header"] is String {
                var reading = try JSONDecoder().decode(BrowserReading.self, from: JSONSerialization.data(withJSONObject: values))
                let window = try await send("Browser.getWindowForTarget", ["targetId": id])
                guard let bounds = window["bounds"] as? [String: Any], let width = bounds["width"] as? Int,
                      let height = bounds["height"] as? Int else { throw Self.failure }
                reading.chromeVersion = String(version)
                reading.width = width
                reading.height = height
                if url != nil { reading.headerMatches = values["header"] as? String == "true" }
                if location, let url = url { reading.locationMatches = try await verifyPosition(session, url) }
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
