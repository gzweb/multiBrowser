import Foundation

@MainActor
private final class WindowStub: WindowEndpoint {
    var values: [WindowSnapshot]
    init(_ frames:[WindowBox]) {
        values = frames.enumerated().map { WindowSnapshot(id:$0.offset,frame:$0.element,state:"normal") }
    }
    func windowList() async -> [WindowSnapshot] { values }
    func primaryBounds() async -> WindowSnapshot? { values.first }
    func setState(_ id:Int,_ state:String) async throws {
        values[id] = WindowSnapshot(id:id,frame:values[id].frame,state:state)
    }
    func move(_ id:Int,to frame:WindowBox) async throws -> WindowSnapshot {
        values[id] = WindowSnapshot(id:id,frame:frame,state:"normal")
        return values[id]
    }
    func setDock(number:String,image:Data?) async -> Bool { true }
    func reopen(_ page:URL) async throws {}
}

@MainActor
func testWindowManagement(root: URL, vault: Vault) async throws {
    func check(_ ok: Bool, _ label: String) {
        if !ok { print("FAIL window."+label); exit(1) }
    }
    let drafts = (1...4).map { Draft(name:"Window \($0)",group:"",kind:.clash,host:"",port:0,auth:"none") }
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    let legacy = try drafts.prefix(3).map { try $0.resolved(previous:nil).0 }
    try ProfileFile.save(legacy,to:root.appendingPathComponent("environments.json"))
    do {
        let first = try Catalog(directory:root,vault:vault)
        check(first.items.map(\.number) == [1,2,3],"legacy")
        let color = first.items[1].color
        try first.delete(first.items[2].id)
        try first.delete(first.items[0].id)
        check(first.items[0].number == 2 && first.items[0].color == color,"stable")
    }
    let catalog = try Catalog(directory:root,vault:vault)
    try catalog.save([drafts[3]])
    check(catalog.items.map(\.number) == [2,4],"highwater")
    var edited = drafts[1]
    edited.id = catalog.items[0].id
    edited.tagColor = 5
    try catalog.save([edited])
    check(catalog.items[0].numberText == "002" && catalog.items[0].colorIndex == 5,"colour")
    edited.tagColor = 77
    check((try? catalog.save([edited])) == nil,"invalid.colour")
    let main = WindowBox(left:0,top:26,width:1680,height:980)
    let left = WindowBox(left:-1440,top:-99,width:1440,height:850)
    let above = WindowBox(left:10,top:-920,width:1280,height:900)
    let desktop = WindowScreens(areas:[main,left,above],current:1)
    for style:TileStyle in [.smart,.two,.four,.six,.nine,.cascade,.main,.custom] {
        for n in 1...10 {
            let plan = TilePlan(style:style,columns:3,rows:2,gap:9,display:0)
            let boxes = try plan.frames(count:n,on:desktop)
            check(boxes.count == n && boxes.allSatisfy { $0.valid && $0.fitted(in:main) == $0 },"layout")
            if style != .cascade {
                for i in boxes.indices {
                    for j in boxes.indices where i<j { check(boxes[i].intersection(boxes[j]) == 0,"overlap") }
                }
            }
        }
    }
    let distributed = try TilePlan(display:-2).frames(count:7,on:desktop)
    check(distributed.filter { $0.left < 0 }.count == 2 && distributed.filter { $0.bottom < 0 }.count == 2,"distributed")
    let pair = try TilePlan(style:.two,display:-1).frames(count:2,on:desktop)
    check(pair.allSatisfy { $0.right <= 0 },"active.screen")
    let smaller = WindowScreens(areas:[main],current:0)
    check(pair[0].recovered(smaller.areas).left >= 0,"unplug")
    var settings = WindowOptions()
    settings.keys[0] = settings.keys[1]
    check((try? settings.validate()) == nil,"duplicate.keys")
    settings.keys[0] = ""
    settings.dock = false
    settings.plan = TilePlan(style:.four,display:0)
    let row = catalog.items[0], other = catalog.items[1]
    func plan(_ followers:[UUID], enabled:Bool = true) -> SyncPlan {
        SyncPlan(leader:row.id,followers:followers,clicks:enabled,scroll:false,text:false)
    }
    try plan([other.id]).validate()
    for invalid in [plan([]),plan([row.id]),plan([other.id,other.id]),plan([other.id],enabled:false),
                    plan((0..<Browser.maxCount).map { _ in UUID() })] {
        check((try? invalid.validate()) == nil,"sync.invalid")
    }
    let controller = Controller(catalog:catalog)
    do {
        try await controller.startSync(plan([other.id]))
        check(false,"sync.idle")
    } catch { check(controller.windowSync == nil,"sync.cleanup") }
    print("PASS sync scope validation idle")
    let a = WindowBox(left:140,top:80,width:940,height:600)
    let b = WindowBox(left:240,top:150,width:850,height:660)
    let first = WindowStub([a,b]), second = WindowStub([left])
    let windows = WindowManager(directory:root,screens:{ desktop })
    try windows.update(settings)
    await windows.attach(row,first)
    await windows.attach(other,second)
    await windows.capture()
    _ = try await windows.perform(.arrange,ids:[row.id,row.id])
    check(windows.canUndo && first.values[0].frame != a && first.values[1].frame != b && second.values[0].frame == left,"selected")
    await windows.capture()
    let again = WindowManager(directory:root,screens:{smaller})
    check(again.options == settings,"preferences")
    let stub = WindowStub([b])
    await again.attach(row,stub)
    check(stub.values[0].frame == a,"temporary.layout")
    _ = try await windows.perform(.undo,ids:[row.id])
    check(!windows.canUndo && first.values.map(\.frame) == [a,b],"undo")
    _ = try await windows.perform(.minimize,ids:[row.id,other.id])
    check(first.values.allSatisfy { $0.state == "minimized" } && second.values[0].state == "minimized","minimize")
    _ = try await windows.perform(.restore,ids:[row.id,other.id])
    check(first.values.allSatisfy { $0.state == "normal" } && second.values[0].state == "normal","restore")
    _ = try await windows.perform(.arrange,ids:[row.id])
    _ = try await windows.perform(.remember,ids:[row.id])
    let manual = WindowManager(directory:root,screens:{desktop})
    let restored = WindowStub([a])
    await manual.attach(row,restored)
    check(restored.values[0].frame == first.values[0].frame,"save.tile")
    check(try catalog.find(row.id).fingerprint == row.fingerprint,"fingerprint")
    let moved = WindowStub([left])
    await again.attach(other,moved)
    check(moved.values[0].frame == left.recovered(smaller.areas),"fallback.screen")
    print("PASS window numbers colours layouts=8 multi.display keys moves undo restore remember unchanged.fingerprint")
}
