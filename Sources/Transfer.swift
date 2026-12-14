import Foundation
import AppKit
import UniformTypeIdentifiers

struct BackupStatus: Encodable {
    let days: Int
    let last, next: Double?
    let waiting: Int
    let busy: Bool
    let message: String?
}

@MainActor
final class Transfer {
    private struct Plan: Codable {
        let key: UUID
        let days: Int
        var next: Double
        var last: Double?
        var waiting = [UUID]()
    }
    private let controller: Controller
    private let secrets: Vault
    private var catalog: Catalog { controller.catalog }
    private var planURL: URL { catalog.directory.appendingPathComponent("backup-plan.json") }
    private var folder: URL { catalog.directory.appendingPathComponent("Backups",isDirectory:true) }
    private var timer: Timer?
    private var plan: Plan?
    private var warning: String?
    private var retryAfter = 0.0
    private var dialogOpen = false
    init(_ controller: Controller, secrets: Vault = Keychain(forBackups:true)) {
        self.controller = controller
        self.secrets = secrets
        if FileManager.default.fileExists(atPath:planURL.path) {
            plan = try? JSONDecoder().decode(Plan.self,from:Data(contentsOf:planURL))
            if ![1,7].contains(plan?.days ?? 0) {
                plan = nil
                warning = "自动备份计划无法读取，请重新设置。"
            }
        }
    }
    var status: BackupStatus {
        BackupStatus(days:plan?.days ?? 0,last:plan?.last,next:plan?.next,waiting:plan?.waiting.count ?? 0,
                     busy:controller.backupBusy,message:warning)
    }
    func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval:60,repeats:true) { [weak self] _ in
            Task { @MainActor in await self?.runDue() }
        }
        Task { await self.runDue() }
    }
    private func prepareFolder() throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath:folder.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw Notice("备份目录不可用。") }
    }
    func schedule(days: Int, password: String?) throws {
        guard !controller.backupBusy, [0,1,7].contains(days) else { throw Notice("备份任务正在运行或周期无效。") }
        let old = plan?.key
        if days == 0 {
            if FileManager.default.fileExists(atPath:planURL.path) { try FileManager.default.removeItem(at:planURL) }
            plan = nil
        } else {
            guard let password = password, password.count >= 12, password.utf8.count <= 1024 else {
                throw Notice("请输入有效的备份口令。")
            }
            try prepareFolder()
            let next = Plan(key:UUID(),days:days,next:Date().timeIntervalSince1970 + Double(days)*86400)
            try secrets.save(Credentials(username:"backup",password:password),as:next.key)
            do { try ProfileFile.save(next,to:planURL) }
            catch { try? secrets.remove(next.key); throw error }
            plan = next
        }
        retryAfter = 0
        warning = nil
        if let old = old { try secrets.remove(old) }
    }
    func runDue(now: Double = Date().timeIntervalSince1970) async {
        guard !dialogOpen, !controller.backupBusy, var current = plan, now >= retryAfter,
              now >= current.next || !current.waiting.isEmpty else { return }
        do {
            let ids = catalog.items.map(\.id)
            if now >= current.next {
                current.next = now + Double(current.days)*86400
                current.waiting = ids
            }
            let pending = Set(current.waiting)
            let remaining = ids.filter { pending.contains($0) }
            let ready = remaining.filter { controller.availableForBackup($0) }
            if !ready.isEmpty {
                try prepareFolder()
                let password = try secrets.get(current.key).password
                try await export(ids:ready,to:folder,password:password)
                current.last = now
            }
            let saved = Set(ready)
            current.waiting = remaining.filter { !saved.contains($0) }
            if current.next != plan?.next || current.waiting != plan?.waiting {
                try ProfileFile.save(current,to:planURL)
            }
            plan = current
            warning = nil
        } catch {
            warning = "自动备份未完成。请检查磁盘空间、环境状态和本机钥匙串，15 分钟后重试。"
            retryAfter = now + 900
        }
        controller.changed?()
    }

    func export(ids: [UUID], to folder: URL, password: String) async throws {
        guard !ids.isEmpty, Set(ids).count == ids.count else { throw Notice("请选择要备份的环境。") }
        try controller.beginTransfer(ids)
        defer { controller.finishTransfer() }
        let profiles = catalog.directory.appendingPathComponent("Profiles").resolvingSymlinksInPath().path
        let resolved = folder.resolvingSymlinksInPath().path
        guard resolved != profiles, !resolved.hasPrefix(profiles + "/") else { throw Notice("请选择浏览器数据目录以外的位置。") }
        let sources = try ids.map { ProfileBackup.Source(row:try catalog.find($0),folder:catalog.profile($0)) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "MultiBrowser-\(formatter.string(from:Date()))-\(UUID().uuidString.prefix(6)).mbak"
        let file = folder.appendingPathComponent(name)
        try await Task.detached(priority:.utility) { try ProfileBackup.export(sources,to:file,password:password) }.value
    }

    private func password(for window: NSWindow, create: Bool, automatic: Bool) async throws -> String? {
        let alert = NSAlert()
        alert.messageText = create ? "设置备份口令" : "输入备份口令"
        alert.informativeText = create
          ? "至少 12 个字符。请妥善保管，遗失后无法恢复备份。" + (automatic ? "自动备份口令会存放在本机钥匙串。" : "本次口令不会保存。")
          : "仅恢复自己信任的备份。浏览器资料可能含登录状态及扩展。"
        let fields = (0..<(create ? 2 : 1)).map { i -> NSSecureTextField in
            let input = NSSecureTextField(frame:NSRect(x:0,y:0,width:310,height:27))
            input.placeholderString = i == 0 ? "备份口令" : "再次输入口令"
            return input
        }
        let stack = NSStackView(views:fields)
        stack.orientation = .vertical
        stack.alignment = .width
        stack.frame = NSRect(x:0,y:0,width:310,height:create ? 64 : 30)
        alert.accessoryView = stack
        alert.window.initialFirstResponder = fields[0]
        alert.addButton(withTitle:"继续")
        alert.addButton(withTitle:"取消")
        defer { fields.forEach { $0.stringValue = "" } }
        guard await alert.beginSheetModal(for:window) == .alertFirstButtonReturn else { return nil }
        let value = fields[0].stringValue
        guard value.count >= 12, value.utf8.count <= 1024, !create || value == fields[1].stringValue else {
            throw Notice("口令需至少 12 个字符且两次输入一致。")
        }
        return value
    }

    /// Paths and passphrases never cross the WebKit bridge.
    func perform(_ action: String, ids: [UUID], days: Int?, window: NSWindow) async throws -> String {
        guard !dialogOpen, !controller.backupBusy else { throw Notice("已有任务进行中，请稍候。") }
        dialogOpen = true
        defer { dialogOpen = false }
        if action == "backupFolder" {
            try prepareFolder()
            guard NSWorkspace.shared.open(folder) else { throw Notice("无法打开备份目录。") }
            return ""
        }
        if action == "backupPlan" {
            guard let days = days else { throw Notice("请选择周期。") }
            var value: String?
            if days > 0 {
                value = try await password(for:window,create:true,automatic:true)
                guard value != nil else { return "" }
            }
            try schedule(days:days,password:value)
            return days == 0 ? "自动备份已关闭，现有文件仍保留。" : "自动备份计划已保存。"
        }
        let writing = action == "backupExport"
        if writing {
            guard !ids.isEmpty, ids.allSatisfy(controller.availableForBackup) else { throw Notice("请先关闭所选环境，再执行备份。") }
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = writing
        panel.canCreateDirectories = writing
        panel.canChooseFiles = !writing
        panel.allowsMultipleSelection = false
        panel.prompt = writing ? "选择备份目录" : "打开备份"
        if !writing, let type = UTType(filenameExtension:"mbak") { panel.allowedContentTypes = [type] }
        guard await panel.beginSheetModal(for:window) == .OK, let url = panel.url,
              let password = try await password(for:window,create:writing,automatic:false) else { return "" }
        if writing {
            try await export(ids:ids,to:url,password:password)
            return "已加密备份 \(ids.count) 个环境。"
        }
        try controller.beginTransfer([])
        defer { controller.finishTransfer() }
        let root = catalog.directory
        let bundle = try await Task.detached(priority:.utility) {
            try ProfileBackup.unpack(url,into:root,password:password)
        }.value
        defer { try? FileManager.default.removeItem(at:bundle.root) }
        let confirm = NSAlert()
        confirm.messageText = "恢复 \(bundle.sources.count) 个环境为独立副本？"
        let auth = bundle.sources.filter { $0.row.needsAuthentication == true }.count
        confirm.informativeText = "保留现有环境，重名时自动改名。\(auth) 个环境需重新设置代理认证。换机后 Chrome 的登录状态可能需要重新验证。"
        confirm.addButton(withTitle:"恢复副本")
        confirm.addButton(withTitle:"取消")
        guard await confirm.beginSheetModal(for:window) == .alertFirstButtonReturn else { return "" }
        try catalog.restore(bundle)
        controller.changed?()
        return "已恢复 \(bundle.sources.count) 个环境。"
    }
}
