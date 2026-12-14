import AppKit
import WebKit
import Carbon.HIToolbox

/// Register only the requested combinations. No keyboard event tap or
/// Accessibility/Screen Recording permission is needed for normal operation.
private final class WindowHotKeys {
    private let signature: OSType = 0x4D42574B
    private var handler: EventHandlerRef?
    private var refs = [EventHotKeyRef]()
    var action: ((Int) -> Void)?
    private let codes: [String:Int] = [
        "A":0,"S":1,"D":2,"F":3,"H":4,"G":5,"Z":6,"X":7,"C":8,"V":9,"B":11,"Q":12,"W":13,
        "E":14,"R":15,"Y":16,"T":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"9":25,
        "7":26,"8":28,"0":29,"O":31,"U":32,"I":34,"P":35,"L":37,"J":38,"K":40,"N":45,"M":46
    ]
    init() {
        var spec = EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event = event, let context = context else { return OSStatus(eventNotHandledErr) }
            let keys = Unmanaged<WindowHotKeys>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID(signature:0,id:0)
            guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                                    nil,MemoryLayout<EventHotKeyID>.size,nil,&id) == noErr,
                  id.signature == keys.signature else { return OSStatus(eventNotHandledErr) }
            keys.action?(Int(id.id))
            return noErr
        },1,&spec,Unmanaged.passUnretained(self).toOpaque(),&handler)
    }
    deinit {
        clear()
        if let handler = handler { RemoveEventHandler(handler) }
    }
    private func clear() {
        for ref in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
    }
    static func prefix(_ value: String) -> String {
        ["controlOption":"⌃⌥","optionCommand":"⌥⌘","controlShift":"⌃⇧","controlCommand":"⌃⌘"][value] ?? "⌥"
    }
    func bind(_ options: WindowOptions, slots: Set<Int>) -> [String] {
        clear()
        guard options.shortcuts, !slots.isEmpty else { return [] }
        let mask = ["controlOption":controlKey|optionKey,"optionCommand":optionKey|cmdKey,
                    "controlShift":controlKey|shiftKey,"controlCommand":controlKey|cmdKey][options.modifier] ?? optionKey
        var unavailable = [String]()
        for (index,key) in options.keys.enumerated() where index >= 9 || slots.contains(index+1) {
            guard let code = codes[key] else { continue }
            let id = EventHotKeyID(signature:signature,id:UInt32(index))
            var ref: EventHotKeyRef?
            if handler != nil, RegisterEventHotKey(UInt32(code),UInt32(mask),id,GetApplicationEventTarget(),0,&ref) == noErr,
               let ref = ref { refs.append(ref) }
            else { unavailable.append(Self.prefix(options.modifier)+key) }
        }
        return unavailable
    }
    #if CHROME_TEST
    func verifyRegistration() throws {
        let prior = action
        defer { clear(); action = prior }
        var prefs = WindowOptions()
        prefs.modifier = "controlOption"
        prefs.keys = Array(repeating:"",count:13)
        prefs.keys[0] = "8"
        guard bind(prefs,slots:[1]).isEmpty, refs.count == 1 else { throw Notice("hotkey.registration") }
        var received: Int?
        action = { received = $0 }
        var simulated: EventRef?
        guard CreateEvent(nil,OSType(kEventClassKeyboard),UInt32(kEventHotKeyPressed),GetCurrentEventTime(),
                          EventAttributes(kEventAttributeUserEvent),&simulated) == noErr, let event = simulated else {
            throw Notice("hotkey.event")
        }
        defer { ReleaseEvent(event) }
        var key = EventHotKeyID(signature:signature,id:0)
        guard SetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                                MemoryLayout<EventHotKeyID>.size,&key) == noErr,
              SendEventToEventTarget(event,GetApplicationEventTarget()) == noErr, received == 0 else {
            throw Notice("hotkey.dispatch")
        }
        _ = bind(prefs,slots:[])
        guard refs.isEmpty else { throw Notice("hotkey.release") }
        print("PASS hotkey registration app.dispatch release")
    }
    #endif
}

private final class BarButton: NSButton {
    var hit: (() -> Void)?
    init(frame: NSRect, text: String, help: String, action: @escaping () -> Void) {
        super.init(frame:frame)
        hit = action
        title = text
        toolTip = help
        target = self
        self.action = #selector(clicked)
        isBordered = false
        setButtonType(.momentaryChange)
        font = .systemFont(ofSize:12,weight:.medium)
        setAccessibilityLabel(help)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
    @objc private func clicked() { hit?() }
}

private final class BarSurface: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with:event) }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is BarButton ? hit : self
    }
}

@MainActor
final class WindowPanel: NSObject {
    private weak var manager: NSWindow?
    private let controller: Controller
    private var settings: WindowOptions { controller.windows.options }
    private let hotKeys = WindowHotKeys()
    private let bar = NSPanel(contentRect:NSRect(x:0,y:0,width:244,height:44),
                              styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
    private var tags = [NSPanel]()
    private var timer: Timer?
    private var lastSlots = Set<Int>()
    private var lastOptions: WindowOptions?
    private var lastActive: UUID?
    private var lastCapture = Date.distantPast
    private var positioned = false
    private var displayTask: Task<Void,Never>?
    private var statusTask: Task<Void,Never>?
    private var status: String?
    private var lastSyncNotice: String?
    private var items = [WindowItem]()

    init(controller: Controller, manager: NSWindow) {
        self.controller = controller
        self.manager = manager
        super.init()
        bar.isOpaque = false
        bar.backgroundColor = .clear
        bar.hasShadow = true
        bar.isMovableByWindowBackground = true
        bar.hidesOnDeactivate = false
        bar.isReleasedWhenClosed = false
        bar.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        hotKeys.action = { [weak self] key in self?.shortcut(key) }
        controller.windowEvents = { [weak self] in self?.refresh() }
        controller.windows.changed = { [weak self] in self?.refresh() }
        NotificationCenter.default.addObserver(self,selector:#selector(screensChanged),
            name:NSApplication.didChangeScreenParametersNotification,object:nil)
        refresh()
    }

    func openManager(showSettings: Bool = false) {
        manager?.deminiaturize(nil)
        NSApp.activate(ignoringOtherApps:true)
        manager?.makeKeyAndOrderFront(nil)
        if showSettings {
            (manager?.contentView as? WKWebView)?.evaluateJavaScript("window.openWindowTools?.()")
        }
    }
    func toggle() { modify { $0.floatingBar.toggle() } }
    private func modify(_ change: (inout WindowOptions) -> Void) {
        var next = settings
        change(&next)
        do { try controller.windows.update(next) }
        catch { inform("窗口设置保存失败") }
    }
    private func inform(_ message: String) {
        statusTask?.cancel()
        status = message
        render()
        statusTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds:3_000_000_000) } catch { return }
            self?.status = nil
            self?.render()
        }
    }
    private func shortcut(_ index: Int) {
        if index < 9, let item = items.first(where:{ $0.slot == index + 1 }) { activate(item.id); return }
        switch index {
        case 9: openManager()
        case 10: perform(.arrange)
        case 11: perform(.minimize)
        case 12: perform(.restore)
        default: break
        }
    }
    private func activate(_ id: UUID) {
        Task { @MainActor in
            do { try await controller.focus(id) }
            catch { inform("窗口暂不可用") }
        }
    }
    private func perform(_ command: WindowCommand) {
        Task { @MainActor in
            do { inform(try await controller.windowAction(command)) }
            catch { inform((error as? Notice)?.message ?? "窗口操作未完成") }
        }
    }
    private func refresh() {
        items = controller.windowItems()
        let slots = Set(items.filter { $0.phase == "running" }.map(\.slot))
        if slots != lastSlots || settings != lastOptions {
            controller.windows.conflicts = hotKeys.bind(settings,slots:slots)
            lastSlots = slots
            lastOptions = settings
        }
        if items.isEmpty {
            timer?.invalidate()
            timer = nil
            bar.orderOut(nil)
            clearTags()
            return
        }
        if timer == nil {
            let t = Timer(timeInterval:0.25,repeats:true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            timer = t
            RunLoop.main.add(t,forMode:.common)
        }
        lastActive = items.first(where:\.active)?.id
        if let note = controller.syncNotice, note != lastSyncNotice {
            inform(controller.windowSync == nil ? "同步已停止 · 查看窗口管理" : "有操作跳过 · 查看窗口管理")
        }
        lastSyncNotice = controller.syncNotice
        render()
        if !settings.badges { clearTags() }
    }
    private func tick() {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let active = items.first(where:{ $0.pid != nil && $0.pid == front })?.id
        if active != lastActive {
            lastActive = active
            items = controller.windowItems()
            render()
        }
        if settings.badges { updateTags() }
        if Date().timeIntervalSince(lastCapture) > 2 {
            lastCapture = Date()
            Task { await controller.windows.capture() }
        }
    }
    @objc private func screensChanged() {
        displayTask?.cancel()
        displayTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds:500_000_000) } catch { return }
            self?.render()
            await self?.controller.windows.recoverDisplays()
        }
    }
    private func render() {
        let sync = controller.windowSync?.activePlan
        guard !items.isEmpty, settings.floatingBar || sync != nil else { bar.orderOut(nil); return }
        let compact = settings.collapsed || !settings.floatingBar
        let width: CGFloat = compact && sync == nil ? 204 : 254
        let syncHeight: CGFloat = sync == nil ? 0 : 36
        let height = (compact ? 42 : 88 + 35*CGFloat(items.count)) + syncHeight
        let surface = BarSurface(frame:NSRect(x:0,y:0,width:width,height:height))
        surface.material = .popover
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 14
        surface.layer?.masksToBounds = true
        let screen = (bar.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:900,height:650)
        let origin = positioned ? bar.frame.maxX : screen.maxX-18
        let upper = positioned ? bar.frame.maxY : screen.maxY-65
        let x = max(screen.minX,min(origin,screen.maxX)-width)
        let y = max(screen.minY,min(upper,screen.maxY)-height)
        bar.setFrame(NSRect(x:x,y:y,width:width,height:height),display:false)
        bar.contentView = surface
        positioned = true
        bar.level = settings.pinned || !settings.floatingBar ? .floating : .normal
        func button(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ title:String,_ help:String,_ action:@escaping ()->Void) -> BarButton {
            let b = BarButton(frame:NSRect(x:x,y:y,width:w,height:28),text:title,help:help,action:action)
            surface.addSubview(b)
            return b
        }
        let active = items.first(where:\.active)
        let paused = items.filter(\.paused).count
        let summary = paused > 0 ? "\(paused) 个已暂停" : "窗口  \(items.count) / \(Browser.maxCount)"
        let current = active.map { "#\($0.label) \($0.name)" }
        let tracking = controller.windowSync?.pageLabel.map { "同步中 · " + $0 }
        let heading = NSTextField(labelWithString:status ?? tracking ?? (compact && paused == 0 ? (current ?? summary) : summary))
        heading.frame = NSRect(x:14,y:height-30,width:width-111,height:18)
        heading.lineBreakMode = .byTruncatingTail
        heading.font = .systemFont(ofSize:12,weight:.semibold)
        heading.toolTip = status
        heading.textColor = paused > 0 ? .systemOrange : .labelColor
        surface.addSubview(heading)
        _ = button(width-95,height-35,32,"管理","返回管理器") { [weak self] in self?.openManager() }
        let pin = button(width-62,height-35,28,"",settings.pinned ? "取消置顶" : "置顶") { [weak self] in
            self?.modify { $0.pinned.toggle() }
        }
        pin.image = NSImage(systemSymbolName:settings.pinned ? "pin.fill" : "pin",accessibilityDescription:"置顶")
        let fold = button(width-34,height-35,26,"",compact ? "展开" : "折叠") { [weak self] in
            self?.modify { $0.collapsed.toggle() }
        }
        fold.image = NSImage(systemSymbolName:compact ? "chevron.down":"chevron.up",accessibilityDescription:"折叠或展开")
        pin.isHidden = !settings.floatingBar
        fold.isHidden = !settings.floatingBar
        if let sync, let leader = items.first(where:{ $0.id == sync.leader }) {
            let issue = items.first { $0.textStatus?.needsAttention == true }
            let summary = issue.map { "#\($0.label) 文字未同步" } ?? "主控 #\(leader.label) → \(sync.followers.count) 个跟随"
            let text = NSTextField(labelWithString:summary)
            text.frame = NSRect(x:14,y:12,width:155,height:18)
            text.font = .systemFont(ofSize:12,weight:.semibold)
            text.textColor = issue == nil ? .systemGreen : .systemOrange
            if issue != nil { text.toolTip = "在「窗口同步」中查看各窗口的输入状态" }
            surface.addSubview(text)
            let stop = button(width-82,7,74,"停止同步","立即停止窗口同步") { [weak self] in
                self?.controller.stopSync()
            }
            stop.contentTintColor = .systemRed
        }
        if !compact {
            for (index,item) in items.enumerated() {
                let row = button(8,height-72-CGFloat(index)*35,width-16,"",item.name) { [weak self] in self?.activate(item.id) }
                row.isEnabled = item.phase == "running"
                row.wantsLayer = true
                let color = NSColor.profileColor(item.color)
                row.layer?.backgroundColor = (item.active ? color.withAlphaComponent(0.18) : NSColor.labelColor.withAlphaComponent(0.045)).cgColor
                row.layer?.cornerRadius = 7
                let tag = NSTextField(labelWithString:item.label)
                tag.frame = NSRect(x:5,y:5,width:40,height:18)
                tag.textColor = color
                tag.font = .monospacedDigitSystemFont(ofSize:12,weight:.bold)
                tag.alignment = .center
                let label = NSTextField(labelWithString:item.name)
                label.frame = NSRect(x:47,y:5,width:132,height:18)
                label.lineBreakMode = .byTruncatingTail
                label.font = .systemFont(ofSize:12,weight:item.active ? .semibold : .regular)
                let key = (1...9).contains(item.slot) && settings.shortcuts ? settings.keys[item.slot-1] : ""
                let shortcut = key.isEmpty ? "" : WindowHotKeys.prefix(settings.modifier)+key
                let hint = item.paused ? "暂停" : item.warning ? "异常" : item.phase != "running" ? "…" :
                    controller.windows.conflicts.contains(shortcut) ? "冲突" : shortcut
                let state = NSTextField(labelWithString:(item.active ? "● " : "")+hint)
                state.frame = NSRect(x:174,y:5,width:56,height:17)
                state.font = .systemFont(ofSize:11)
                state.alignment = .right
                state.textColor = item.paused || item.warning ? .systemOrange : item.active ? color : .secondaryLabelColor
                [tag,label,state].forEach { row.addSubview($0) }
            }
            let y = 8 + syncHeight
            _ = button(7,y,52,"排列","按当前布局排列") { [weak self] in self?.perform(.arrange) }
            _ = button(62,y,62,"最小化","最小化全部") { [weak self] in self?.perform(.minimize) }
            _ = button(126,y,54,"恢复","恢复全部") { [weak self] in self?.perform(.restore) }
            _ = button(181,y,66,"布局…","打开窗口管理") { [weak self] in self?.openManager(showSettings:true) }
        }
        if !bar.isVisible || settings.pinned { bar.orderFrontRegardless() }
    }
    private func clearTags() {
        tags.forEach { $0.orderOut(nil) }
        tags.removeAll()
    }

    /// Read only geometry, layer and owner PID. Never capture pixels or window titles.
    /// Earlier rectangles in the window server's front-to-back list occlude later ones.
    private func updateTags() {
        guard let ceiling = NSScreen.screens.first?.frame.maxY,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]]
        else { clearTags(); return }
        var covers = [CGRect]()
        var count = 0
        for win in list {
            guard let layer = win[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = win[kCGWindowOwnerPID as String] as? Int32,
                  let bounds = win[kCGWindowBounds as String] as? [String:Any],
                  let rect = CGRect(dictionaryRepresentation:bounds as CFDictionary), !rect.isEmpty else { continue }
            defer { covers.append(rect) }
            guard rect.width > 300,rect.height > 160,
                  let item = items.first(where:{ $0.pid == pid && $0.phase == "running" }) else { continue }
            let width = min(148,max(80,CGFloat(item.name.count)*12+52))
            let box = CGRect(x:rect.maxX-width-55,y:rect.minY+7,width:width,height:20)
            if covers.contains(where:{ $0.intersects(box) }) { continue }
            if count == tags.count {
                let tag = NSPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                tag.level = .floating
                tag.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
                tag.hidesOnDeactivate = false
                tag.ignoresMouseEvents = true
                tag.hasShadow = false
                tag.isOpaque = false
                tag.backgroundColor = .clear
                let label = NSTextField(labelWithString:"")
                label.font = .monospacedDigitSystemFont(ofSize:11,weight:.semibold)
                label.textColor = .white
                label.alignment = .center
                label.lineBreakMode = .byTruncatingTail
                label.wantsLayer = true
                label.layer?.cornerRadius = 6
                label.layer?.masksToBounds = true
                tag.contentView = label
                tags.append(tag)
            }
            let tag = tags[count]
            count += 1
            let frame = NSRect(x:box.minX,y:ceiling-box.maxY,width:box.width,height:box.height)
            if tag.frame != frame { tag.setFrame(frame,display:false) }
            if let field = tag.contentView as? NSTextField {
                let text = "#\(item.label) \(item.paused ? "暂停" : item.name)"
                if field.stringValue != text {
                    field.stringValue = text
                    field.layer?.backgroundColor = NSColor.profileColor(item.color).cgColor
                }
            }
            if bar.isVisible && bar.frame.intersects(frame) {
                tag.orderOut(nil)
            } else if !tag.isVisible { tag.orderFrontRegardless() }
        }
        while tags.count > count { tags.removeLast().orderOut(nil) }
    }
    #if CHROME_TEST
    func verifySyncStop() throws {
        defer {
            timer?.invalidate()
            bar.orderOut(nil)
            clearTags()
            controller.windows.changed = nil
            controller.windowEvents = nil
        }
        guard bar.isVisible, let stop = bar.contentView?.subviews.compactMap({ $0 as? BarButton })
            .first(where:{ $0.title == "停止同步" }) else { throw Notice("sync.panel") }
        stop.performClick(nil)
        guard controller.windowSync == nil else { throw Notice("sync.panel.stop") }
    }

    func verifyPanel() throws {
        defer {
            timer?.invalidate()
            clearTags()
            bar.orderOut(nil)
            controller.windows.changed = nil
            controller.windowEvents = nil
        }
        refresh()
        try hotKeys.verifyRegistration()
        guard bar.isVisible, let surface = bar.contentView,
              let row = surface.subviews.compactMap({ $0 as? BarButton }).first(where:{ $0.frame.width > 150 }),
              surface.hitTest(NSPoint(x:row.frame.midX,y:row.frame.midY)) === row else { throw Notice("panel.row") }
        let height = bar.frame.height
        modify { $0.collapsed = true }
        guard bar.frame.height < height else { throw Notice("panel.fold") }
        modify { $0.collapsed = false; $0.pinned = false }
        guard bar.level == .normal else { throw Notice("panel.pin") }
        modify { $0.pinned = true }
        updateTags()
        print("CHECK panel.visible tags=\(tags.count) rows=\(items.count)")
        guard !tags.isEmpty && tags.allSatisfy({ $0.ignoresMouseEvents }) else { throw Notice("panel.tags") }
        toggle()
        guard !bar.isVisible else { throw Notice("panel.toggle") }
        toggle()
    }
    #endif
}
