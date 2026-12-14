import Foundation

struct SyncPlan: Codable, Equatable {
    let leader: UUID
    let followers: [UUID]
    let clicks, scroll, text: Bool
    var members: [UUID] { [leader] + followers }

    func validate() throws {
        guard !followers.isEmpty, members.count <= Browser.maxCount,
              Set(members).count == members.count else {
            throw Notice("请选择一个主控窗口和至少一个不同的跟随窗口。")
        }
        guard clicks || scroll || text else { throw Notice("请至少选择一种同步操作。") }
    }
}

/// Only the original pages and their paired children participate. The UI
/// receives no site addresses, page handles or forwarded input.
@MainActor
final class WindowSync {
    enum TextStatus: String, Encodable {
        case synced, unmatched, hidden, edited, notRetained, loading, unavailable
        var needsAttention: Bool { self != .synced && self != .edited }
    }

    private final class Tab {
        let chrome: ChromeSettings
        let session: String
        var revision = 0
        var context: Int?
        var object: String?
        var queue = [Delivery]()
        var sending = false
        var retired = false
        var opening: Opening?
        var repair: Task<Void,Never>?
        var textStatus: TextStatus?

        init(_ chrome: ChromeSettings, _ session: String) {
            self.chrome = chrome
            self.session = session
        }
    }

    private struct Delivery {
        let event: [String:Any]
        let opening: Opening?
    }

    private final class Opening {
        let started = ProcessInfo.processInfo.systemUptime
        var announced = Set<ObjectIdentifier>()
        var children = [ObjectIdentifier:String]()
        var ambiguous = false
        var recent: Bool { ProcessInfo.processInfo.systemUptime - started < 3 }
    }

    private final class Group {
        var tabs = [Tab]()
        var origin = ""
        weak var parent: Group?
        var joining = false
        var redirectUntil: TimeInterval = 0
        var opening: Opening?
    }

    let plan: SyncPlan
    var onFailure: ((String) -> Void)?
    var onSkip: ((String) -> Void)?
    var onPageChange: (() -> Void)?
    var onTextStatusChange: (() -> Void)?
    func textStatus(_ id: UUID) -> TextStatus? {
        guard active, plan.text, let index = plan.followers.firstIndex(of:id),
              let current, !current.joining else { return nil }
        return current.tabs[index+1].textStatus
    }
    private func setStatus(_ status: TextStatus?, for tab: Tab) {
        guard active, !tab.retired, tab.textStatus != status else { return }
        tab.textStatus = status
        if current?.tabs.contains(where:{ $0 === tab }) == true { onTextStatusChange?() }
    }
    var activePlan: SyncPlan? { active ? plan : nil }
    var pageLabel: String? {
        guard active, let current else { return nil }
        if current.joining || current.opening?.children.isEmpty == false ||
            groups.contains(where:{ $0.joining && $0.parent === current }) { return "新页配对中" }
        var parent = current.parent, depth = 0
        while let page = parent { depth += 1; parent = page.parent }
        return depth == 0 ? "原页" : "新页 · 第 \(depth) 层"
    }
    private let browsers: [ChromeSettings]
    private let script: String
    private let binding = "mbSync_" + UUID().uuidString.replacingOccurrences(of:"-", with:"")
    private let world = "MultiBrowser.WindowSync"
    private var groups = [Group]()
    private var current: Group?
    private var activation = 0
    #if CHROME_TEST
    var testSessions: [String] { current?.tabs.map(\.session) ?? [] }
    #endif
    private var active = false
    private var stopped = false
    private let unavailable = Notice("请在每个环境的主窗口打开同一网站，并保持要同步的标签页可见。")

    init(plan: SyncPlan, browsers: [ChromeSettings]) throws {
        self.plan = plan
        self.browsers = browsers
        #if CHROME_TEST
        let url: URL? = URL(fileURLWithPath:"Web/sync-page.js")
        #else
        let url = Bundle.main.url(forResource:"sync-page",withExtension:"js",subdirectory:"Web")
        #endif
        guard let url, let script = try? String(contentsOf:url,encoding:.utf8) else {
            throw Notice("缺少窗口同步组件，请重新构建应用。")
        }
        self.script = script
    }

    func start() async throws {
        let root = Group()
        groups.append(root)
        current = root
        for chrome in browsers {
            guard !stopped else { throw unavailable }
            let tab = try await selectTab(chrome,root)
            guard !stopped, chrome.windowSync == nil else { throw unavailable }
            root.tabs.append(tab)
            chrome.windowSync = self
            try await chrome.send("Page.enable",to:tab.session)
        }
        // Arm the source last, only after all destinations have been checked.
        for tab in root.tabs.reversed() {
            guard !stopped, let context = tab.context else { throw unavailable }
            try await install(tab, origin:root.origin, context:context, revision:tab.revision)
        }
        guard !stopped, let leader = root.tabs.first else { throw unavailable }
        // The selected tab can live in a different window from the one Chrome
        // would raise when activating its process.
        try await leader.chrome.send("Page.bringToFront",to:leader.session)
        guard !stopped else { throw unavailable }
        active = true
    }

    private func isolatedWorld(_ tab: Tab, frame: String) async throws -> Int {
        let value = try await tab.chrome.send("Page.createIsolatedWorld",
            ["frameId":frame,"worldName":world],to:tab.session)
        guard let context = value["executionContextId"] as? Int else { throw unavailable }
        return context
    }

    private func selectTab(_ chrome: ChromeSettings,_ group: Group) async throws -> Tab {
        guard let primary = await chrome.primaryBounds(), primary.state != "minimized" else { throw unavailable }
        var selected: Tab?
        let pages = chrome.managedPages
        for (session,target) in pages {
            guard !stopped else { throw unavailable }
            let window = try await chrome.send("Browser.getWindowForTarget",["targetId":target])
            guard window["windowId"] as? Int == primary.id else { continue }
            let tree = try await chrome.send("Page.getFrameTree",to:session)
            guard let root = tree["frameTree"] as? [String:Any], let frame = root["frame"] as? [String:Any],
                  let id = frame["id"] as? String, let site = frame["securityOrigin"] as? String,
                  site.hasPrefix("https://") || site.hasPrefix("http://") else { continue }
            let tab = Tab(chrome,session)
            let context = try await isolatedWorld(tab,frame:id)
            // Chrome on macOS can report a completely covered window as hidden.
            // A sole tab is unambiguous. Never guess between multiple hidden tabs.
            if pages.count > 1 {
                let visibility = try await chrome.send("Runtime.evaluate",
                    ["expression":"document.visibilityState === 'visible'","contextId":context,"returnByValue":true],to:session)
                guard (visibility["result"] as? [String:Any])?["value"] as? Bool == true else { continue }
            }
            guard selected == nil, group.origin.isEmpty || group.origin == site else { throw unavailable }
            group.origin = site
            tab.context = context
            selected = tab
        }
        guard let selected else { throw unavailable }
        return selected
    }

    private func install(_ tab: Tab, origin: String, context: Int, revision: Int) async throws {
        guard !stopped, !tab.retired, tab.revision == revision else { throw unavailable }
        let leader = tab.chrome === browsers.first
        if leader {
            // Rebind after the isolated world exists on each new document.
            // Enabling the whole Runtime domain would also collect page console traffic.
            try await tab.chrome.send("Runtime.addBinding",["name":binding,"executionContextName":world],to:tab.session)
            guard !stopped, tab.revision == revision else { throw unavailable }
        }
        let host = URL(string:origin)?.host
        var baidu = host == "www.baidu.com" || host == "baidu.com" || host == "m.baidu.com"
        #if CHROME_TEST
        if host == "browser.test" { baidu = true }
        #endif
        let options: [String:Any] = ["origin":origin, "binding":leader ? binding : "",
                                     "clicks":plan.clicks, "scroll":plan.scroll, "text":plan.text, "baidu":baidu]
        let reply = try await tab.chrome.send("Runtime.callFunctionOn",[
            "executionContextId":context, "functionDeclaration":script, "arguments":[["value":options]]
        ],to:tab.session)
        guard let result = reply["result"] as? [String:Any], result["type"] as? String == "function",
              let object = result["objectId"] as? String else { throw unavailable }
        guard !stopped, !tab.retired, tab.revision == revision else {
            await release(tab,object:object)
            throw unavailable
        }
        tab.context = context
        tab.object = object
    }

    // Match new targets by the browser's opener relationship and the exact
    // forwarded gesture. A noopener link may only have a Page.windowOpen signal.
    func attached(_ chrome: ChromeSettings, session: String, opener: String?) {
        guard active, let group = current, !group.joining, let opening = group.opening,
              opening.recent, !opening.ambiguous,
              let tab = group.tabs.first(where:{ $0.chrome === chrome }), tab.opening === opening else { return }
        let key = ObjectIdentifier(chrome)
        if let opener {
            guard opener == chrome.managedPages[tab.session] else { return }
        } else if !opening.announced.contains(key) { return }
        guard opening.children[key] == nil else { opening.ambiguous = true; return }
        opening.children[key] = session
        if opening.children.count == 1 {
            onPageChange?()
            Task { [weak self,weak group,weak opening] in
                try? await Task.sleep(nanoseconds:3_100_000_000)
                guard let self, self.active, let group, let opening, group.opening === opening else { return }
                group.opening = nil
                self.onSkip?("各窗口打开的新页未能一一对应。请切回原页继续同步。")
            }
        }
        guard opening.children.count == browsers.count else { return }
        let child = Group()
        for browser in browsers {
            guard let session = opening.children[ObjectIdentifier(browser)],
                  browser.managedPages[session] != nil else { return }
            child.tabs.append(Tab(browser,session))
        }
        group.opening = nil
        child.parent = group
        child.redirectUntil = ProcessInfo.processInfo.systemUptime + 8
        groups.append(child)
        join(child)
    }

    // Wait through about:blank and search redirects. Every browser navigates
    // independently. Never send a URL from one environment to another.
    private func join(_ group: Group) {
        guard active, !group.joining else { return }
        group.joining = true
        group.opening = nil
        for tab in group.tabs {
            tab.queue.removeAll()
            tab.repair?.cancel()
        }
        onPageChange?()
        Task {
            let first = group.origin.isEmpty
            if first {
                for tab in group.tabs where !tab.retired {
                    _ = try? await tab.chrome.send("Page.enable",to:tab.session)
                }
            }
            for attempt in 0..<65 {
                guard active, groups.contains(where:{ $0 === group }) else { return }
                if attempt > 0 { try? await Task.sleep(nanoseconds:100_000_000) }
                do {
                    let revisions = group.tabs.map(\.revision)
                    var frames = [String](), origins = Set<String>()
                    for tab in group.tabs {
                        guard active, !tab.retired else { return }
                        let tree = try await tab.chrome.send("Page.getFrameTree",to:tab.session)
                        guard let root = tree["frameTree"] as? [String:Any], let frame = root["frame"] as? [String:Any],
                              let id = frame["id"] as? String, let site = frame["securityOrigin"] as? String,
                              let url = frame["url"] as? String,
                              url.hasPrefix("https://") || url.hasPrefix("http://"),
                              site.hasPrefix("https://") || site.hasPrefix("http://") else { throw unavailable }
                        origins.insert(site)
                        frames.append(id)
                    }
                    guard origins.count == 1, let origin = origins.first,
                          revisions == group.tabs.map(\.revision) else { continue }
                    group.origin = origin
                    for index in group.tabs.indices.reversed() {
                        let tab = group.tabs[index]
                        guard tab.object == nil else { continue }
                        let context = try await isolatedWorld(tab,frame:frames[index])
                        try await install(tab,origin:origin,context:context,revision:revisions[index])
                    }
                    guard active, revisions == group.tabs.map(\.revision) else { continue }
                    group.joining = false
                    if first && current === group.parent { activate(group) }
                    else { onPageChange?() }
                    return
                } catch { continue }
            }
            guard active, groups.contains(where:{ $0 === group }) else { return }
            discard(group)
            onSkip?("新页面加载超时或网站不一致，已保留原页同步。")
        }
    }

    private func activate(_ group: Group, fromLeader: Bool = false) {
        guard active, current !== group, !group.joining else { return }
        activation += 1
        let ticket = activation
        current?.opening = nil
        current?.tabs.forEach { $0.queue.removeAll(); $0.repair?.cancel() }
        current = group
        onPageChange?()
        Task {
            // Raise the source last. Keep all previously opened pages intact.
            for tab in group.tabs.reversed() {
                guard active, activation == ticket, current === group, !tab.retired else { return }
                if fromLeader && tab === group.tabs.first {
                    // A later tab switch may already be visible in Chrome while
                    // its focus event is still on the way to the app.
                    let result = try? await tab.chrome.send("Runtime.evaluate", [
                        "expression":"!document.hidden", "returnByValue":true
                    ],to:tab.session)
                    guard active, activation == ticket, current === group, !tab.retired,
                          (result?["result"] as? [String:Any])?["value"] as? Bool == true else { return }
                }
                _ = try? await tab.chrome.send("Page.bringToFront",to:tab.session)
            }
        }
    }

    private func discard(_ group: Group) {
        guard groups.contains(where:{ $0 === group }) else { return }
        if current === group, let parent = group.parent { activate(parent) }
        for child in groups where child.parent === group { child.parent = group.parent }
        groups.removeAll { $0 === group }
        retire(group)
        onPageChange?()
    }

    func disconnected(_ chrome: ChromeSettings, session: String? = nil) {
        guard let group = groups.first(where:{ group in
            group.tabs.contains { $0.chrome === chrome && (session == nil || $0.session == session) }
        }) else { return }
        if session == nil || group.parent == nil {
            onFailure?("参与同步的初始标签页已关闭，同步已停止。")
        } else {
            discard(group)
        }
    }

    func receive(_ chrome: ChromeSettings, _ session: String, _ method: String, _ params: [String:Any]) {
        guard !stopped, method == "Page.windowOpen" || method == "Page.frameNavigated" || method == "Runtime.bindingCalled",
              let group = groups.first(where:{ group in
            group.tabs.contains { $0.chrome === chrome && $0.session == session }
        }), let tab = group.tabs.first(where:{ $0.chrome === chrome }) else { return }
        if method == "Page.windowOpen", let opening = group.opening, tab.opening === opening, opening.recent {
            opening.announced.insert(ObjectIdentifier(chrome))
            return
        }
        if method == "Page.frameNavigated", let frame = params["frame"] as? [String:Any], frame["parentId"] == nil {
            // Never replay buffered input into a replacement document.
            tab.revision += 1
            tab.context = nil
            tab.object = nil
            tab.queue.removeAll()
            tab.repair?.cancel()
            setStatus(nil,for:tab)
            if group.joining { return }
            if group.parent != nil && frame["securityOrigin"] as? String != group.origin {
                if ProcessInfo.processInfo.systemUptime < group.redirectUntil { join(group) }
                else {
                    discard(group)
                    onSkip?("结果页已切换网站，已保留原页同步。")
                }
                return
            }
            guard active, frame["securityOrigin"] as? String == group.origin, let id = frame["id"] as? String else {
                onFailure?("页面已切换网站或正在跳转，同步已停止。")
                return
            }
            let revision = tab.revision
            Task {
                do {
                    let context = try await isolatedWorld(tab,frame:id)
                    try await install(tab,origin:group.origin,context:context,revision:revision)
                } catch {
                    guard !stopped, !tab.retired, !group.joining, revision == tab.revision else { return }
                    if group.parent != nil { join(group) }
                    else { onFailure?("页面重新加载失败，同步已停止。") }
                }
            }
            return
        }
        guard active, !group.joining, method == "Runtime.bindingCalled", tab === group.tabs.first,
              params["name"] as? String == binding, let context = tab.context,
              params["executionContextId"] as? Int == context,
              let value = params["payload"] as? String, value.utf8.count <= 65_536,
              let event = try? JSONSerialization.jsonObject(with:Data(value.utf8)) as? [String:Any],
              let kind = event["kind"] as? String else { return }
        if kind == "focus" {
            activate(group,fromLeader:true)
            return
        }
        guard (kind == "click" && plan.clicks) || (kind == "scroll" && plan.scroll) || (kind == "text" && plan.text)
               || (kind == "search" && plan.text && plan.clicks)
        else { return }
        // A blur or an IME commit from the old document may arrive after the
        // new tab gained focus. It must not pull the group back to the old page.
        guard group === current || kind == "click" || kind == "search" else { return }
        activate(group,fromLeader:true)
        let opening: Opening? = kind == "click" || kind == "search" ? Opening() : nil
        if let opening {
            let wasWaiting = group.opening?.children.isEmpty == false
            group.opening = opening
            tab.opening = opening
            if wasWaiting { onPageChange?() }
        }
        for destination in group.tabs.dropFirst() {
            if kind != "scroll" { destination.repair?.cancel() }
            guard destination.object != nil else {
                if kind == "text" { setStatus(.loading,for:destination) }
                onSkip?("有跟随页面正在加载，已跳过该页本次操作。")
                continue
            }
            guard destination.queue.count < 64 else {
                onFailure?("跟随页面未及时响应，同步已停止。请对齐页面后重新开始。")
                return
            }
            if kind == "scroll" || kind == "text", let last = destination.queue.last?.event, last["kind"] as? String == kind,
               last["root"] as? Bool == event["root"] as? Bool,
               last["searchPart"] as? String == event["searchPart"] as? String,
               last["path"] as? [Int] == event["path"] as? [Int] {
                destination.queue.removeLast()
            }
            destination.queue.append(Delivery(event:event,opening:opening))
            if !destination.sending {
                destination.sending = true
                Task { await drain(destination) }
            }
        }
    }

    private func deliver(_ event: [String:Any], to tab: Tab, object: String, gesture: Bool) async -> Any? {
        var payload = event
        // Bound parent/child tabs may leave a covered window marked hidden. An
        // unrelated background tab must not make that exception applicable.
        let tracked = Set(groups.compactMap { $0.tabs.first(where:{ $0.chrome === tab.chrome })?.session })
        payload["onlyTab"] = tracked.isSuperset(of:tab.chrome.managedPages.keys)
        let response = try? await tab.chrome.send("Runtime.callFunctionOn",[
            "objectId":object, "functionDeclaration":"function(event){ return this(event) }",
            "arguments":[["value":payload]], "returnByValue":true, "userGesture":gesture
        ],to:tab.session)
        return (response?["result"] as? [String:Any])?["value"]
    }

    private func textOutcome(_ value: Any?) -> TextStatus {
        if value as? Bool == true { return .synced }
        return (value as? String).flatMap(TextStatus.init(rawValue:)) ?? .unavailable
    }

    // Different renderers can mount or replace their search fields independently.
    // Only the latest edit is eligible for repair. Never retry a click or submit.
    private func checkText(_ event: [String:Any], in tab: Tab, object: String, revision: Int) {
        tab.repair?.cancel()
        tab.repair = Task {
            var check = event
            let checks: [(UInt64,String)] = [(80,"repair"),(225,"repair"),(390,"repair"),(120,"verify")]
            for (delay,mode) in checks {
                do { try await Task.sleep(nanoseconds:delay*1_000_000) } catch { return }
                guard active, !tab.retired, revision == tab.revision, tab.object == object,
                      current?.tabs.contains(where:{ $0 === tab }) == true else { return }
                check["check"] = mode
                let value = await deliver(check,to:tab,object:object,gesture:false)
                guard !Task.isCancelled, active, revision == tab.revision else { return }
                let status = textOutcome(value)
                if mode == "verify" || status == .edited || status == .hidden || status == .unavailable {
                    setStatus(status,for:tab)
                    return
                }
            }
        }
    }

    // Preserve order within each window without letting a slow renderer block the others.
    private func drain(_ tab: Tab) async {
        defer { tab.sending = false }
        while active, !tab.retired, let object = tab.object, !tab.queue.isEmpty {
            let next = tab.queue.removeFirst()
            if let opening = next.opening { tab.opening = opening }
            let revision = tab.revision
            let value = await deliver(next.event,to:tab,object:object,gesture:next.opening != nil)
            guard active, !tab.retired, revision == tab.revision else { continue }
            if let kind = next.event["kind"] as? String, kind == "text" || kind == "search" {
                let status = textOutcome(value)
                if kind == "text", tab.queue.allSatisfy({ $0.event["kind"] as? String == "scroll" }),
                   status == .synced || status == .unmatched || status == .notRetained {
                    checkText(next.event,in:tab,object:object,revision:revision)
                } else {
                    setStatus(status,for:tab)
                }
                continue
            }
            if let reason = value as? String, reason == "unmatched" || reason == "hidden" {
                onSkip?(reason == "hidden" ? "跟随标签页不可见，已跳过该页本次操作。请切回原标签页。"
                                          : "部分页面未找到对应控件，已跳过本次操作。其他操作仍会同步。")
                continue
            }
            guard value as? Bool == true else {
                if let group = groups.first(where:{ $0.tabs.contains(where:{ $0 === tab }) }),
                   group.parent != nil {
                    join(group)
                    return
                }
                onFailure?("跟随页面连接已失效，同步已停止。请检查页面后重新开始。")
                return
            }
        }
    }

    private func release(_ tab: Tab, object: String) async {
        guard tab.chrome.managedPages[tab.session] != nil else { return }
        _ = try? await tab.chrome.send("Runtime.callFunctionOn",[
            "objectId":object,"functionDeclaration":"function(){ this() }"
        ],to:tab.session)
        _ = try? await tab.chrome.send("Runtime.releaseObject",["objectId":object],to:tab.session)
    }

    private func retire(_ group: Group) {
        for tab in group.tabs {
            tab.retired = true
            tab.revision += 1
            tab.repair?.cancel()
            tab.queue.removeAll()
            Task {
                if let object = tab.object { await release(tab,object:object) }
                guard tab.chrome.managedPages[tab.session] != nil else { return }
                if tab.chrome === browsers.first {
                    _ = try? await tab.chrome.send("Runtime.removeBinding",["name":binding],to:tab.session)
                }
                if tab.chrome.windowSync == nil || tab.chrome.windowSync === self {
                    _ = try? await tab.chrome.send("Page.disable",to:tab.session)
                }
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        active = false
        onFailure = nil
        onSkip = nil
        onPageChange = nil
        onTextStatusChange = nil
        for browser in browsers where browser.windowSync === self { browser.windowSync = nil }
        for group in groups { retire(group) }
        current = nil
        groups.removeAll()
    }
}
