import AppKit

@MainActor
protocol WindowEndpoint: AnyObject {
    func windowList() async -> [WindowSnapshot]
    func primaryBounds() async -> WindowSnapshot?
    func setState(_ id: Int, _ state: String) async throws
    func move(_ id: Int, to frame: WindowBox) async throws -> WindowSnapshot
    func setDock(number: String, image: Data?) async -> Bool
    func reopen(_ page: URL) async throws
}

struct WindowItem: Encodable {
    let id: UUID
    let number, slot: Int
    let name, color, phase: String
    let paused, warning, active: Bool
    let dockMarked: Bool?
    let textStatus: WindowSync.TextStatus?
    let pid: pid_t?
    enum CodingKeys: CodingKey { case id,number,slot,name,color,phase,paused,warning,active,dockMarked,textStatus }
    var label: String { String(format:"%03d",number) }
}

struct WindowStatus: Encodable {
    let options: WindowOptions
    let items: [WindowItem]
    let screens: [WindowBox]
    let canUndo: Bool
    let conflicts: [String]
    let notice: String?
    let syncPlan: SyncPlan?
    let syncNotice: String?
    let syncPage: String?
}

extension NSColor {
    static func profileColor(_ hex: String) -> NSColor {
        let rgb = Int(hex.dropFirst(),radix:16) ?? 0x2861CC
        return NSColor(srgbRed:CGFloat((rgb >> 16) & 255)/255,green:CGFloat((rgb >> 8) & 255)/255,
                       blue:CGFloat(rgb & 255)/255,alpha:1)
    }
}

@MainActor
final class WindowManager {
    private final class Binding {
        let endpoint: WindowEndpoint
        let number, color: String
        let fingerprint: BrowserFingerprint
        let application: URL?
        var before = [Int:WindowSnapshot]()
        var marked: Bool?
        init(_ endpoint: WindowEndpoint, _ row: Environment, _ fp: BrowserFingerprint, _ app: URL?) {
            self.endpoint = endpoint
            application = app
            number = row.numberText
            color = row.color
            fingerprint = fp
        }
    }
    private let folder: URL
    private let screens: @MainActor () -> WindowScreens
    private var optionsURL: URL { folder.appendingPathComponent("window-options.json") }
    private var positionsURL: URL { folder.appendingPathComponent("window-positions.json") }
    private var bindings = [UUID:Binding]()
    private var saved = [String:SavedWindow]()
    private var adjusting = false
    private var sampling = false
    private(set) var options = WindowOptions()
    private(set) var notice: String?
    var conflicts = [String]()
    var changed: (() -> Void)?
    var canUndo: Bool { bindings.values.contains { !$0.before.isEmpty } }
    func marked(_ id: UUID) -> Bool? { bindings[id]?.marked }
    #if CHROME_TEST
    func testWindows(_ id:UUID) async -> [WindowSnapshot] { await bindings[id]?.endpoint.windowList() ?? [] }
    #endif

    init(directory: URL, screens: @escaping @MainActor () -> WindowScreens = { WindowScreens.desktop() }) {
        self.folder = directory
        self.screens = screens
        if FileManager.default.fileExists(atPath:optionsURL.path) {
            do {
                let value = try JSONDecoder().decode(WindowOptions.self,from:Data(contentsOf:optionsURL))
                try value.validate()
                options = value
            } catch { notice = "无法读取窗口设置，暂用默认值。" }
        }
        if let data = try? Data(contentsOf:positionsURL),
           let stored = try? JSONDecoder().decode([String:SavedWindow].self,from:data) {
            saved = stored.filter { UUID(uuidString:$0.key) != nil && $0.value.frame.valid }
        }
    }
    func update(_ value: WindowOptions) throws {
        try value.validate()
        try ProfileFile.save(value,to:optionsURL)
        let refresh = value.dock != options.dock
        options = value
        notice = nil
        if refresh {
            for binding in bindings.values {
                Task { await mark(binding) }
            }
        }
        changed?()
    }

    private static func dockImage(_ label: String, color: String) -> Data? {
        let image = NSImage(size:NSSize(width:256,height:256))
        image.lockFocus()
        let tile = NSBezierPath(roundedRect:NSRect(x:17,y:17,width:222,height:222),xRadius:51,yRadius:51)
        let base = NSColor.profileColor(color)
        NSGradient(starting:base.blended(withFraction:0.17,of:.white) ?? base,
                   ending:base.blended(withFraction:0.12,of:.black) ?? base)?.draw(in:tile,angle:-90)
        NSColor.white.withAlphaComponent(0.88).setFill()
        for i in 0..<3 { NSBezierPath(ovalIn:NSRect(x:51+19*i,y:189,width:11,height:11)).fill() }
        NSColor.white.withAlphaComponent(0.30).setFill()
        NSBezierPath(rect:NSRect(x:39,y:169,width:178,height:3)).fill()
        let text = NSAttributedString(string:label,attributes:[.font:NSFont.monospacedDigitSystemFont(
            ofSize:min(89,278/CGFloat(label.count)),weight:.bold),.foregroundColor:NSColor.white])
        text.draw(at:NSPoint(x:(256-text.size().width)/2,y:104-text.size().height/2))
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data:tiff) else { return nil }
        return bitmap.representation(using:.png,properties:[:])
    }
    private func mark(_ binding: Binding) async {
        let on = options.dock
        var image: Data?
        if on { image = Self.dockImage(binding.number,color:binding.color) }
        else if let app = binding.application,
                let tiff = NSWorkspace.shared.icon(forFile:app.path).tiffRepresentation {
            image = NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:])
        }
        let accepted = await binding.endpoint.setDock(number:on ? binding.number : "",image:image)
        binding.marked = on ? accepted : nil
    }
    func attach(_ row: Environment, _ endpoint: WindowEndpoint, application: URL? = nil) async {
        guard let fp = row.fingerprint else { return }
        let binding = Binding(endpoint,row,fp,application)
        bindings[row.id] = binding
        if options.dock { await mark(binding) }
        await restoreSaved(row.id,binding)
    }
    private func restoreSaved(_ id: UUID,_ binding: Binding) async {
        guard options.remember, let position = saved[id.uuidString],
              let current = await binding.endpoint.primaryBounds(), bindings[id] === binding else { return }
        let frame = position.restored(for:binding.fingerprint,screens:screens().areas)
        do { _ = try await binding.endpoint.move(current.id,to:frame) }
        catch { notice = "部分窗口无法恢复位置，可手动重新排列。" }
    }
    func detach(_ id: UUID) { bindings[id] = nil }
    func forget(_ id: UUID) {
        if saved.removeValue(forKey:id.uuidString) != nil { flush() }
    }
    private func flush() {
        do { try ProfileFile.save(saved,to:positionsURL) }
        catch { notice = "窗口位置保存失败，请检查磁盘空间。" }
    }
    private func save(_ box: WindowBox, _ id: UUID, _ binding: Binding) -> Bool {
        let fp = binding.fingerprint
        let next = SavedWindow(frame:box,baseWidth:fp.width,baseHeight:fp.height)
        guard saved[id.uuidString] != next else { return false }
        saved[id.uuidString] = next
        return true
    }
    /// Remember the primary window of each environment. Never persist a
    /// temporary tile or the bounds of a minimized/full-screen window.
    func capture(_ only: UUID? = nil) async {
        guard options.remember, !adjusting, !sampling || only != nil else { return }
        if only == nil { sampling = true }
        defer { if only == nil { sampling = false } }
        var dirty = false
        for (id,binding) in bindings where only == nil || only == id {
            guard binding.before.isEmpty, let current = await binding.endpoint.primaryBounds(),
                  current.state == "normal", bindings[id] === binding, binding.before.isEmpty,
                  options.remember, !adjusting else { continue }
            if save(current.frame,id,binding) { dirty = true }
        }
        if dirty { flush() }
    }
    func focus(_ id: UUID, startPage: URL) async throws {
        guard let binding = bindings[id] else { return }
        let windows = await binding.endpoint.windowList()
        if windows.isEmpty {
            try await binding.endpoint.reopen(startPage)
            await restoreSaved(id,binding)
        } else if windows.allSatisfy({ $0.state == "minimized" }), let first = windows.first {
            try await binding.endpoint.setState(first.id,"normal")
        }
    }
    func recoverDisplays() async {
        guard !adjusting else { return }
        adjusting = true
        defer { adjusting = false }
        let areas = screens().areas
        for binding in bindings.values {
            for window in await binding.endpoint.windowList() where window.state != "fullscreen" {
                let fitted = window.frame.recovered(areas)
                guard !fitted.near(window.frame) else { continue }
                _ = try? await binding.endpoint.move(window.id,to:fitted)
                if window.state == "minimized" { try? await binding.endpoint.setState(window.id,"minimized") }
            }
        }
    }

    func perform(_ command: WindowCommand, ids: [UUID], plan: TilePlan? = nil) async throws -> String {
        guard !adjusting else { throw Notice("窗口调整中，请稍候。") }
        adjusting = true
        defer { adjusting = false }
        var work = [(UUID,Binding,WindowSnapshot)]()
        var seen = Set<UUID>()
        for id in ids where seen.insert(id).inserted {
            guard let binding = bindings[id] else { continue }
            let list = await binding.endpoint.windowList()
            guard bindings[id] === binding else { continue }
            let existing = Set(list.map(\.id))
            binding.before = binding.before.filter { existing.contains($0.key) }
            for item in list where command != .undo || binding.before[item.id] != nil {
                work.append((id,binding,item))
                if command == .remember || command == .reset { break }
            }
        }
        guard !work.isEmpty else { throw Notice(command == .undo ? "没有可还原的排列。" : "请选择有可用窗口的运行中环境。") }
        let desktop = screens()
        let frames = command == .arrange ? try (plan ?? options.plan).frames(count:work.count,on:desktop) : []
        var failed = 0, constrained = 0, dirty = false
        for (index,entry) in work.enumerated() {
            let (id,binding,w) = entry
            guard bindings[id] === binding else { failed += 1; continue }
            do {
                switch command {
                case .minimize:
                    try await binding.endpoint.setState(w.id,"minimized")
                case .restore:
                    if w.state == "minimized" { try await binding.endpoint.setState(w.id,"normal") }
                case .arrange:
                    if binding.before[w.id] == nil {
                        if options.remember, binding.before.isEmpty, w.state == "normal", save(w.frame,id,binding) { dirty = true }
                        binding.before[w.id] = w
                    }
                    let requested = frames[index]
                    let actual = try await binding.endpoint.move(w.id,to:requested)
                    if !actual.frame.near(requested) {
                        constrained += 1
                        let fitted = actual.frame.recovered(desktop.areas)
                        if !fitted.near(actual.frame) { _ = try await binding.endpoint.move(w.id,to:fitted) }
                    }
                case .undo:
                    guard let prior = binding.before[w.id] else { continue }
                    _ = try await binding.endpoint.move(w.id,to:prior.frame.recovered(desktop.areas))
                    if prior.state != "normal" { try await binding.endpoint.setState(w.id,prior.state) }
                    binding.before[w.id] = nil
                case .remember:
                    guard w.state == "normal" else { throw Notice("请先恢复窗口。") }
                    if save(w.frame,id,binding) { dirty = true }
                    binding.before.removeAll()
                case .reset:
                    guard !desktop.areas.isEmpty else { throw Notice("显示器不可用。") }
                    let area = desktop.areas[desktop.current], fp = binding.fingerprint
                    let base = WindowBox(left:area.left+(area.width-fp.width)/2,top:area.top+(area.height-fp.height)/2,
                                         width:fp.width,height:fp.height).fitted(in:area)
                    _ = try await binding.endpoint.move(w.id,to:base)
                    binding.before.removeAll()
                    saved[id.uuidString] = nil
                    dirty = true
                }
            } catch { failed += 1 }
        }
        if dirty { flush() }
        changed?()
        guard failed < work.count else { throw Notice("未能调整窗口。请检查全屏状态和内核支持后重试。") }
        var result = "已处理 \(work.count-failed) 个窗口"
        if failed > 0 { result += "，\(failed) 个未完成" }
        if constrained > 0 { result += "。部分窗口受浏览器最小尺寸限制，可能重叠" }
        return result
    }
}
