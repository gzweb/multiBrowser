import AppKit
import WebKit
import UniformTypeIdentifiers

private struct Action: Decodable {
    var action: String
    var id: UUID?
    var ids: [UUID]?
    var drafts: [Draft]?
    var location: Bool?
    var resume: Bool?
    var refresh: Bool?
    var options: ProfileOptions?
    var name: String?
    var group: String?
    var days: Int?
    var engineKey: String?
    var windowOptions: WindowOptions?
    var layout: TilePlan?
    var command: WindowCommand?
    var syncPlan: SyncPlan?
}

@MainActor
final class Interface: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    let controller: Controller
    lazy var transfer = Transfer(controller)
    private var officialReleases = [EngineRelease]()
    let source: URL
    weak var view: WKWebView?
    var ready: (() -> Void)?

    init(_ controller: Controller, source: URL) {
        self.controller = controller
        self.source = source
    }
    func makeView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "local")
        let page = WKWebView(frame: .zero, configuration: config)
        view = page
        page.navigationDelegate = self
        page.allowsBackForwardNavigationGestures = false
        controller.changed = { [weak page,weak controller] in
            controller?.windowEvents?()
            page?.evaluateJavaScript("window.refreshSoon?.()")
        }
        page.loadFileURL(source, allowingReadAccessTo: source.deletingLastPathComponent())
        return page
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = action.targetFrame?.isMainFrame == true && action.request.url?.standardizedFileURL == source.standardizedFileURL
        decisionHandler(allowed ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready?() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.loadFileURL(source, allowingReadAccessTo: source.deletingLastPathComponent())
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.webView === view,
              message.frameInfo.request.url?.standardizedFileURL == source.standardizedFileURL,
              let json = message.body as? String, json.utf8.count <= 2_000_000,
              let req = try? JSONDecoder().decode(Action.self, from: Data(json.utf8)) else {
            replyHandler(nil, "请求无效或内容过长。")
            return
        }
        Task { @MainActor in
            do {
                func reply<T: Encodable>(_ value: T) throws {
                    replyHandler(String(decoding:try JSONEncoder().encode(value),as:UTF8.self),nil)
                }
                switch req.action {
                case "windowStatus": try reply(controller.windowStatus()); return
                case "startWindowSync":
                    guard let plan = req.syncPlan else { throw Notice("请选择主控和跟随窗口。") }
                    try await controller.startSync(plan)
                    try reply(controller.windowStatus())
                    return
                case "stopWindowSync":
                    controller.stopSync()
                    try reply(controller.windowStatus())
                    return
                case "saveWindows":
                    guard let value = req.windowOptions else { throw Notice("请检查窗口设置。") }
                    try controller.windows.update(value)
                    try reply(controller.windowStatus())
                    return
                case "windowAction":
                    guard let command = req.command else { throw Notice("请选择窗口操作。") }
                    try reply(await controller.windowAction(command,ids:req.ids,plan:req.layout))
                    return
                case "engineProgress": try reply(controller.engines.progress); return
                case "engineCancel": controller.engines.cancelDownload(); try reply(true); return
                case "engineAudit": try reply(await controller.inspectEngines()); return
                case "engineReleases":
                    officialReleases = try await EngineInstaller.releases()
                    try reply(officialReleases)
                    return
                case "profileRecord": try reply(controller.catalog.find(req.id).record); return
                case "resources": try reply(await controller.resources(refresh:req.refresh == true)); return
                case "backupStatus": try reply(transfer.status); return
                case "backupExport","backupImport","backupFolder","backupPlan":
                    guard let window = self.view?.window else { throw Notice("请在管理器窗口中操作。") }
                    let message = try await transfer.perform(req.action,ids:req.ids ?? [],days:req.days,window:window)
                    try reply(message)
                    return
                default: break
                }
                try await self.handle(req)
                var snapshot = controller.snapshot()
                if req.action == "audit" { snapshot.audit = controller.inspectIsolation() }
                let result = try JSONEncoder().encode(snapshot)
                replyHandler(String(decoding: result, as: UTF8.self), nil)
            } catch {
                replyHandler(nil, (error as? Notice)?.message ?? "操作失败，请检查应用权限和数据目录。")
            }
        }
    }

    private func handle(_ req: Action) async throws {
        switch req.action {
        case "state","audit": break
        case "downloads":
            guard let id = req.id else {throw Notice("请选择环境。")}
            try controller.showDownloads(id)
        case "nodes": controller.refreshNodes()
        case "engineRefresh": controller.engines.refresh()
        case "engineImport":
            guard let window = view?.window else { throw Notice("请在管理器窗口操作。") }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.applicationBundle]
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.prompt = "导入内核副本"
            guard await panel.beginSheetModal(for:window) == .OK, let app = panel.url else { return }
            _ = try await controller.engines.install(source:app)
        case "engineDownload","engineTest","engineDefault","engineCopy","engineRemove":
            guard let key = req.engineKey else { throw Notice("请选择内核。") }
            let library = controller.engines
            library.refresh()
            if req.action == "engineDownload" {
                guard let release = officialReleases.first(where:{ $0.key == key }) else {
                    throw Notice("请先刷新官方版本目录。")
                }
                _ = try await library.download(release)
            } else if req.action == "engineRemove" {
                try controller.removeEngine(key)
            } else {
                guard let build = library.resolve(key) else { throw Notice("内核已变化，请刷新列表。") }
                switch req.action {
                case "engineCopy": _ = try await library.install(source:build.bundle)
                case "engineTest": _ = try await library.validate(build,force:true)
                default:
                    _ = try await library.validate(build)
                    try library.choose(key)
                }
            }
        case "save": try controller.save(req.drafts ?? [])
        case "configure":
            guard let options = req.options else { throw Notice("请选择要应用的设置。") }
            try controller.configure(req.ids ?? [],options:options,group:req.group)
        case "saveTemplate":
            guard let options = req.options else { throw Notice("请填写模板设置。") }
            try controller.catalog.template(id:req.id,name:req.name,options:options)
        case "deleteTemplate": try controller.catalog.template(id:req.id,name:nil,options:nil)
        case "start":
            let ids = req.ids ?? []
            let upgrades = controller.upgradeCount(ids)
            if upgrades > 0, let window = view?.window {
                let alert = NSAlert()
                alert.messageText = "\(upgrades) 个环境将升级主版本或更换内核系列"
                alert.informativeText = "新版本可能更新浏览器资料，更换系列后部分网站可能需要重新登录。建议先做加密备份。升级后的资料不能直接用旧版打开。"
                alert.addButton(withTitle:"取消")
                alert.addButton(withTitle:"继续启动")
                guard await alert.beginSheetModal(for:window) == .alertSecondButtonReturn else { return }
            }
            try await controller.start(ids)
        case "inspectFingerprint":
            guard let id = req.id else { throw Notice("请选择要体检的环境。") }
            try await controller.inspectFingerprint(id, location: req.location == true, resume: req.resume == true)
        case "stop":
            let selected = Set(req.ids ?? [])
            let running = controller.windowItems().filter { selected.contains($0.id) && $0.phase != "stopping" }
            if running.count > 1, let window = view?.window {
                let alert = NSAlert()
                alert.messageText = "关闭选中的 \(running.count) 个环境？"
                alert.informativeText = "请先保存未提交的网页内容。若只需收起窗口，可在「窗口管理」中选择最小化。"
                alert.addButton(withTitle:"取消")
                alert.addButton(withTitle:"关闭选中")
                guard await alert.beginSheetModal(for:window) == .alertSecondButtonReturn else { return }
            }
            controller.stop(running.map(\.id))
        case "delete", "focus", "check":
            guard let id = req.id else { throw Notice("请选择环境。") }
            if req.action == "focus" { try await controller.focus(id) }
            else if req.action == "check" { try await controller.test(id) }
            else { try controller.delete(id) }
        default: throw Notice("不支持的操作。")
        }
    }
}

#if !UITEST
@main
@MainActor
final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var interface: Interface?
    var windowPanel: WindowPanel?

    static func main() {
        let app = NSApplication.shared
        let delegate = Application()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let fm = FileManager.default
            let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let catalog = try Catalog(directory: base.appendingPathComponent("MultiBrowser", isDirectory: true), vault: Keychain())
            guard let source = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") else {
                throw Notice("找不到应用界面，请重新构建应用。")
            }
            let ui = Interface(Controller(catalog: catalog), source: source)
            ui.controller.proxyAlert = {
                NSApp.requestUserAttention(.informationalRequest)
            }
            interface = ui
            ui.transfer.startTimer()
            let frame = NSRect(x: 0, y: 0, width: 1140, height: 720)
            window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
            window.title = "MultiBrowser"
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                window.title += " " + version
            }
            window.contentMinSize = NSSize(width: 930, height: 590)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = ui.makeView()
            windowPanel = WindowPanel(controller:ui.controller,manager:window)
            window.center()
            window.setFrameAutosaveName("MultiBrowserWindow")
            installMenu()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法启动 MultiBrowser"
            alert.informativeText = (error as? Notice)?.message ?? "无法读取环境配置。为保护原有数据，应用已停止加载。"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }
    private func installMenu() {
        let bar = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let entry = NSMenuItem()
            bar.addItem(entry)
            let menu = NSMenu(title: name)
            entry.submenu = menu
            return menu
        }
        let app = submenu("MultiBrowser")
        app.addItem(withTitle: "关于 MultiBrowser", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 MultiBrowser", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 MultiBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("编辑")
        for (title, action, key) in [("撤销","undo:","z"), ("重做","redo:","Z"), ("剪切","cut:","x"),
                                      ("复制","copy:","c"), ("粘贴","paste:","v"), ("全选","selectAll:","a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let windows = submenu("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle:"窗口管理…",action:#selector(openWindowManager),keyEquivalent:"j").target = self
        windows.addItem(withTitle:"显示或隐藏悬浮栏",action:#selector(togglePanel),keyEquivalent:"").target = self
        windows.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }
    @objc private func openWindowManager() { windowPanel?.openManager(showSettings:true) }
    @objc private func togglePanel() { windowPanel?.toggle() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(sender)
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if interface?.controller.backupBusy == true || interface?.controller.engines.modifying == true {
            let alert = NSAlert()
            alert.messageText = "文件操作正在进行，请完成后再退出。"
            alert.runModal()
            return .terminateCancel
        }
        guard let controller = interface?.controller, controller.isActive else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "关闭当前管理的 Chrome 环境并退出？"
        alert.informativeText = "请先保存各窗口中的工作。登录数据保留在本机，其他 Chrome 窗口不会被关闭。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "关闭环境并退出")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        controller.whenIdle = { DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) } }
        controller.cancelExit = { DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: false) } }
        controller.shutdown()
        return .terminateLater
    }
}
#endif
