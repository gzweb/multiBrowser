import AppKit
import WebKit

private final class MockVault: Vault {
    var values = [UUID: Credentials]()
    func save(_ secret: Credentials, as key: UUID) throws { values[key] = secret }
    func get(_ key: UUID) throws -> Credentials { guard let v = values[key] else {throw Notice("none")}; return v }
    func remove(_ key: UUID) throws { values.removeValue(forKey:key) }
}

@MainActor @main
final class UITests: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var ui: Interface!
    var page: WKWebView!
    let root = URL(fileURLWithPath:"work",isDirectory:true).appendingPathComponent(UUID().uuidString)
    var step = "init"
    var connected = true
    static func main() {
        let app = NSApplication.shared
        let delegate = UITests()
        app.delegate=delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {app.run()}
    }
    func finish(_ success: Bool) {
        try? FileManager.default.removeItem(at:root)
        if success { print("PASS webkit bulk=100 layout nodes.auto nodes.edit nodes.limit isolation files fingerprint") }
        else { print("FAIL ui",step) }
        exit(success ? 0 : 1)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline:.now()+35) { self.finish(false) }
        do {
            let catalog = try Catalog(directory:root,vault:MockVault())
            let model = Controller(catalog:catalog, chrome:{URL(fileURLWithPath:"/bin/sleep")},
                detect:{Detection(port:7897,source:"fixture")},options:{_,_ in ["20"]},
                nodeSource:NodeSource(list:{["线路 A · 甲区", "线路 B · 乙区", "线路 C · 乙区", "线路 D · 丙区"]},
                                      settings:{NodeSettings(multiplier:997,key:String(repeating:"a",count:32))}),
                lookup:{ _ in try ProxyRegion(country:"JP", timeZone:"Asia/Tokyo", latitude:35.7, longitude:139.7) },
                connect:{ [weak self] _ in if self?.connected != true { throw Notice("offline") } })
            ui = Interface(model,source:URL(fileURLWithPath:"Web/index.html").standardizedFileURL)
            ui.ready = {
                Task { @MainActor in
                    do {try await self.testUI(); self.finish(true)}
                    catch {self.finish(false)}
                }
            }
            window = NSWindow(contentRect:NSRect(x:0,y:0,width:1140,height:720),
                              styleMask:[.borderless],backing:.buffered,defer:false)
            page = ui.makeView()
            window.contentView=page
            page.frame = NSRect(x:0,y:0,width:1140,height:720)
            step = "load"
        } catch {finish(false)}
    }
    func check(_ label: String,_ js: String) async throws {
        step=label
        let good = try await page.evaluateJavaScript("(function(){\(js)})()") as? Bool
        guard good == true else {throw Notice("condition")}
    }
    func wait(_ label: String,_ js: String) async throws {
        step=label
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds:60_000_000)
            let good = try await page.evaluateJavaScript(js) as? Bool
            if good == true {return}
        }
        throw Notice("timeout")
    }
    func shot(_ name:String) async throws {
        step = name
        try await Task.sleep(nanoseconds:200_000_000)
        let image = try await page.takeSnapshot(configuration:nil)
        guard let data = image.tiffRepresentation, let rep = NSBitmapImageRep(data:data),
              let png = rep.representation(using:.png,properties:[:]) else {throw Notice("image")}
        try png.write(to:URL(fileURLWithPath:"work/"+name+".png"))
    }
    func checkFingerprintButton(_ label: String) async throws {
        try await check(label, """
          const button = $('rows').querySelector('.fp-link')
          const rect = button.getBoundingClientRect()
          const cell = button.closest('td').getBoundingClientRect()
          const hit = document.elementFromPoint(rect.left + rect.width/2, rect.top + rect.height/2)
          return button.textContent === '查看指纹' && document.querySelector('thead').textContent.includes('状态 / 指纹')
            && button.contains(hit) && rect.left >= cell.left && rect.right <= cell.right
            && rect.height >= 20 && button.scrollWidth <= button.clientWidth
        """)
    }
    func testUI() async throws {
        try await wait("bridge","document.getElementById('local-port').textContent.includes('7897')")
        try await check("empty","return $('empty').hidden===false && $('rows').children.length===0")
        try await check("windows.open","$('windows').click();return $('utility').open && !$('window-tool').hidden")
        try await wait("windows.ready","!utilityBusy && $('win-arrange').disabled && $('layout-choices').children.length===8 && $('win-key-options').children.length===13")
        try await check("sync.empty","""
            $('window-tabs').querySelector('[data-win=sync]').click()
            return $('sync-help').textContent.includes('不复制搜索词') && !$('window-sync').hidden && !$('sync-toggle').hidden && $('sync-toggle').disabled &&
                   $('window-save').hidden && $('sync-clicks').checked && $('sync-scroll').checked && !$('sync-text').checked
            """)
        try await check("sync.choose","""
            const running=[1,2,3,4].map(n=>({id:String(n),slot:n,number:n,phase:'running',name:'演示 '+n,paused:n===4}))
            const saved=winState.items
            winState.items=running
            syncRows(running,true)
            $('sync-all').click()
            if($('sync-toggle').disabled || syncFollowers.size!==2 || syncFollowers.has('4'))return false
            $('sync-text').click()
            if(!$('sync-help').textContent.includes('回车'))return false
            $('sync-text').click()
            $('sync-leader').value='2'
            $('sync-leader').onchange()
            if(!syncFollowers.has('1') || syncFollowers.has('2'))return false
            $('sync-clicks').click()
            $('sync-scroll').click()
            if(!$('sync-toggle').disabled)return false
            winState.syncPlan={leader:'2',followers:['1'],clicks:true,scroll:true,text:false}
            syncRows(running)
            winState.syncPage='新页 · 第 1 层'
            syncControls()
            const ok=$('sync-state').textContent.includes('第 1 层') && $('sync-leader').disabled && $('sync-toggle').textContent==='停止同步' &&
                     !$('sync-toggle').disabled && $('sync-rows').querySelectorAll('input:enabled').length===0
            winState.syncPlan={leader:'1',followers:['2','3'],clicks:true,scroll:true,text:true}
            running[1].textStatus='synced'
            running[2].textStatus='notRetained'
            syncRows(running)
            const output=$('sync-rows').children
            if(!output[0].textContent.includes('文字已同步') || !output[1].textContent.includes('页面未保留文字') ||
               !output[1].querySelector('.engine-error') || output[2].textContent.includes('文字已同步'))return false
            delete winState.syncPage
            delete winState.syncPlan
            winState.items=saved
            windowRows(true)
            $('window-tabs').firstElementChild.click()
            return ok && $('sync-toggle').hidden && !$('window-save').hidden
            """)
        try await check("windows.layout","$('layout-choices').lastChild.click();$('win-columns').value='3';$('win-rows').value='2';$('window-tabs').lastElementChild.click();const keys=$('win-key-options').querySelectorAll('select');keys[0].value=keys[1].value;$('window-save').click();return !$('win-columns-wrap').hidden")
        try await wait("windows.conflict","!utilityBusy && $('utility-message').textContent.includes('重复')")
        try await check("windows.save","$('win-default-keys').click();$('win-modifier').value='controlOption';$('window-save').click();return true")
        try await wait("windows.saved","!utilityBusy && $('utility-message').textContent.includes('已保存') && winState.options.plan.columns===3 && winState.options.modifier==='controlOption'")
        try await check("windows.close","$('utility-close').click();return true")
        try await wait("windows.closed","tool===''")
        try await shot("empty")
        try await check("new","$('new').click();$('tag-color').value='4';$('strict-proxy').click();$('name').value='客服组';$('group').value='客服';$('submit').click();return true")
        try await wait("create","!$('sheet').open && $('rows').children.length===1")
        try await checkFingerprintButton("fp.visible")
        try await check("fp.strict","return store.profiles[0].strictProxy===true")
        try await check("windows.colour","return store.profiles[0].tagColor===4 && store.profiles[0].number===1 && $('rows').querySelector('.number').textContent==='001'")
        try await check("fp.cache.label","return row({...filtered[0],usingCachedRegion:true}).querySelector('.fp-link').textContent==='指纹缓存'")
        try await check("fp.open","$('rows').querySelector('.fp-link').click();return $('sheet').open && !$('fingerprint-panel').hidden && $('submit').hidden && $('fp-state').textContent.includes('启动时') && $('fp-values').textContent.includes('窗口')")
        try await check("fp.close","$('cancel').click();return true")
        try await wait("fp.idle","!$('sheet').open")
        try await check("fp.start","$('rows').querySelector('.start').click();return true")
        try await wait("fp.region","store.profiles[0].state==='running' && store.profiles[0].region?.language==='ja-JP'")
        try await checkFingerprintButton("fp.running")
        try await check("windows.live.open","$('windows').click();return true")
        try await wait("windows.live","!utilityBusy && !$('win-arrange').disabled && $('window-rows').children.length===1 && $('window-rows').textContent.includes('槽位 1') && $('win-columns').value==='3'")
        try await shot("window-management")
        try await check("windows.live.close","$('utility-close').click();return true")
        try await wait("windows.live.closed","tool===''")
        try await check("fp.detail","$('rows').querySelector('.fp-link').click();return ['Asia/Tokyo','ja-JP','35.7'].every(v=>$('fp-values').textContent.includes(v))")
        try await check("record.open","$('record-tab').click();return !$('record-view').hidden")
        try await wait("record.loaded","$('record-fields').textContent.includes('创建时间') && $('record-history').children.length>=2")
        try await check("record.return","$('report-tab').click();return !$('live-view').hidden")
        try await shot("fingerprint")
        try await check("health.visible","return $('sheet-title').textContent==='指纹体检' && $('health-list').rows.length===11 && $('health-list').querySelector('.missing') && !$('inspect-now').disabled && $('health-mode').textContent==='严格保护'")
        connected = false
        try await check("health.check","$('inspect-now').click();return true")
        try await wait("health.paused","!$('proxy-alert').hidden && $('inspect-now').textContent==='复检并恢复' && !$('inspect-now').disabled && $('health-network').textContent.includes('暂停')")
        connected = true
        try await check("health.resume","$('inspect-now').click();return true")
        try await wait("health.active","$('proxy-alert').hidden && $('inspect-now').textContent==='重新体检' && !$('inspect-now').disabled")
        try await check("fp.stop","$('cancel').click();$('rows').querySelector('[title=关闭环境]').click();return true")
        try await wait("fp.stopped","store.profiles[0].state==='idle' && !$('sheet').open")
        try await check("engine.open","$('engines').click();return $('utility').open && !$('engine-tool').hidden && $('engine-default').value==='stable'")
        try await wait("engine.inventory","!utilityBusy && $('engine-local-list').children.length>0")
        try await check("engine.audit","$('engine-tabs').children[2].click();return !$('engine-compat').hidden")
        try await wait("engine.audit.done","!utilityBusy && $('engine-audit-list').children.length===1")
        try await check("engine.offline","$('engine-tabs').children[1].click();return !$('engine-online').hidden && !$('engine-release-list').children.length")
        try await check("engine.close","$('utility-close').click();return true")
        try await wait("engine.closed","tool===''")
        try await check("template.add","$('templates').click();$('template-name').value='样例';$('setup-engine').value='stable';$('setup-preset').value='taiwan';$('setup-scheme').value='dark';$('setup-options').querySelector('[value=camera]').click();$('utility-save').click();return true")
        try await wait("template.added","!$('utility').open && store.templates.length===1")
        try await check("template.pick","$('new').click();$('form-template').value=store.templates[0].id;$('form-template').onchange();return $('editor-preset').value==='taiwan' && $('editor-options').querySelector('[value=camera]').checked")
        try await check("template.cancel","$('cancel').click();return true")
        try await wait("template.idle","!$('sheet').open && !loadingNodes")
        try await check("bulk","$('bulk').click();$('name').value='运营';$('group').value='运营';$('submit').click();return true")
        try await wait("bulk.100","!$('sheet').open && $('rows').children.length===101")
        try await check("fp.batch","return new Set(store.profiles.map(p=>p.fingerprint.id)).size===101")
        try await check("filter","$('query').value='运营 045';paint();return $('rows').children.length===1")
        try await check("select","$('all').click();return !$('batch').hidden&&selected.size===1")
        try await check("batch.options","$('batch-settings').click();$('tool-template').value=store.templates[0].id;$('tool-template').onchange();$('utility-save').click();return true")
        try await wait("batch.updated","!$('utility').open && filtered[0].options.engine==='stable' && filtered[0].options.preset==='taiwan' && filtered[0].options.blocked.includes('camera') && filtered[0].fingerprint.scheme==='dark'")
        try await check("backup.open","$('backup-chosen').click();return !$('backup-tool').hidden")
        try await wait("backup.ready","$('export-choice').value==='chosen' && $('backup-frequency').value==='0' && $('schedule-state').textContent.includes('尚未启用')")
        try await check("backup.close","$('utility-close').click();return true")
        try await wait("backup.closed","tool===''")
        try await check("edit","$('rows').querySelector('.actions button[title=编辑环境]').click();$('types').children[2].click();$('host').value='proxy.example';$('port').value='1080';$('username').value='dummy';$('pass').value='fixture';return !$('creds').hidden")
        try await shot("editor")
        try await check("auth","$('submit').click();return true")
        try await wait("auth.result","!$('sheet').open&&filtered[0].auth&&filtered[0].kind==='socks5'&&$('pass').value===''")
        try await check("csv","switchView('all');$('bulk').click();$('paste').click();$('data').value='\"示例,导入\",http,proxy.example,8888,u,\"a,b\",测试';$('submit').click();return true")
        try await wait("csv.result","!$('sheet').open&&store.profiles.length===102&&store.profiles[101].auth")
        try await check("delete","$('rows').lastChild.querySelector('[title=删除环境]').click();$('submit').click();return true")
        try await wait("delete.result","!$('sheet').open && store.profiles.length===101")
        try await check("layout","document.querySelector('.tablebox').scrollTop=0;$('toast').hidden=true;return document.body.scrollWidth<=innerWidth&&document.querySelector('.tablebox').scrollWidth===document.querySelector('.tablebox').clientWidth")
        try await shot("list")
        try await check("selfcheck.open","$('audit').click();return true")
        try await wait("selfcheck.live","$('sheet').open && $('audit-list').children.length===101 && !$('audit-panel').hidden && $('submit').hidden && $('rows').querySelectorAll('.files').length===101")
        try await shot("isolation")
        try await check("selfcheck.done","$('cancel').click();return true")
        try await wait("selfcheck.closed","!$('sheet').open")
        window.setContentSize(NSSize(width:930,height:590))
        try await wait("compact","innerWidth===930")
        try await checkFingerprintButton("fp.compact")
        try await check("engine.compact","$('engines').click();return $('engines').getBoundingClientRect().top>=0 && $('utility').scrollWidth<=$('utility').clientWidth")
        try await wait("engine.compact.ready","!utilityBusy")
        try await check("engine.compact.close","$('utility-close').click();return true")
        try await wait("engine.compact.done","tool===''")
        print("PASS webkit engines inventory audit batch template compact")
        try await check("compact.layout","return document.body.scrollWidth===innerWidth&&document.querySelector('.tablebox').scrollWidth===document.querySelector('.tablebox').clientWidth")
        try await check("windows.compact","$('windows').click();return $('windows').getBoundingClientRect().left>=0 && $('new').getBoundingClientRect().right <= innerWidth")
        try await wait("windows.compact.ready","!utilityBusy && $('utility').scrollWidth <= $('utility').clientWidth")
        try await check("sync.compact","$('window-tabs').querySelector('[data-win=sync]').click();return $('utility').scrollWidth<=$('utility').clientWidth && $('sync-toggle').getBoundingClientRect().bottom<=innerHeight")
        try await check("windows.compact.close","$('utility-close').click();return true")
        try await wait("windows.compact.done","tool===''")
        print("PASS webkit window.toolbar settings keys.conflict live.slots colours compact")
        try await check("usage.open","$('resources').click();return $('utility').open && !$('resource-tool').hidden && $('backups').getBoundingClientRect().bottom < innerHeight")
        try await wait("usage.ready","$('usage-list').children.length===101 && !$('usage-refresh').disabled")
        try await check("usage.close","$('utility-close').click();return true")
        try await wait("usage.closed","tool===''")
        print("PASS webkit record template apply permission backup resource compact")
        try await shot("compact")
        try await check("picker","$('rows').querySelector('.node-link').click();return !$('node-area').hidden")
        try await wait("nodes.ready","$('node-list').children.length===4 && !loadingNodes")
        try await check("search.nodes","$('node-filter').value='乙区';drawNodes();$('node-list').children[0].click();return $('node-list').children.length===2&&pickedNode==='线路 B · 乙区'")
        try await shot("nodes")
        try await check("node.save","$('submit').click();return true")
        try await wait("node.saved","!$('sheet').open && store.profiles[0].node==='线路 B · 乙区' && document.querySelector('.pinned')?.textContent==='线路 B · 乙区'")
        try await check("fp.node","return !store.profiles[0].region && !!store.profiles[0].fingerprint")
        try await check("node.unchanged","$('rows').querySelector('.node-link').click();return pickedNode==='线路 B · 乙区'&&!$('node-area').hidden")
        try await check("node.cancel","$('cancel').click();return true")
        try await wait("node.close","!$('sheet').open&&!loadingNodes")
        try await check("auto.open","$('bulk').click();$('assign').click();return true")
        try await wait("auto.ready","!loadingNodes && $('node-list').children.length===3")
        try await check("auto.insufficient","$('submit').click();return !$('form-error').hidden && $('sheet').open")
        try await check("auto.pick","$('name').value='测试自动分配';$('count').value='2';$('count').dispatchEvent(new Event('input'));$('submit').click();return true")
        try await wait("auto.saved","!$('sheet').open && store.profiles.length===103 && store.profiles[101].node==='线路 A · 甲区' && store.profiles[102].node==='线路 C · 乙区'")
    }
}
