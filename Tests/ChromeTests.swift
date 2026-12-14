import Foundation
import AppKit
import Network
import SQLite3

private final class FakeVault: Vault {
    var values = [UUID: Credentials]()
    func save(_ secret: Credentials, as key: UUID) throws { values[key] = secret }
    func get(_ key: UUID) throws -> Credentials { guard let v = values[key] else {throw Notice("missing")}; return v }
    func remove(_ key: UUID) throws { values[key] = nil }
}
private actor Counts {
    var hits = Set<Int>()
    var errors = 0
    var starts = 0
    var callbacks = 0
    var positions = 0
    var popups = 0
    var rejectProxy = false
    func outage(_ down: Bool) { rejectProxy = down }
    func position(){positions += 1}
    func popup(){popups += 1}
    func verified(_ target: Int) -> Bool { positions == target && popups == target }
    func start(){starts += 1}
    func callback(){callbacks += 1}
    func report(){print("CHECK pages=\(starts) callbacks=\(callbacks) geo=\(positions) popups=\(popups)")}
    func accept(_ id:Int) {hits.insert(id)}
    func reject() {errors += 1}
    func totals() -> (Int,Int) {(hits.count,errors)}
}

private func fakeWebsite(_ stream: Stream, _ index:Int, _ auth:Credentials?, _ socks:Bool, _ counts:Counts,
                         _ region: ProxyRegion, _ fingerprint: BrowserFingerprint) async throws {
    if socks, let auth = auth {
        let hello = try await stream.take(3)
        guard hello == Data([5,1,2]) else {return}
        try await stream.send(Data([5,2]))
        let login = try await stream.take(2)
        let name = try await stream.take(Int(login[1]))
        let size = try await stream.take(1)
        let pass = try await stream.take(Int(size[0]))
        guard name == Data(auth.username.utf8), pass == Data(auth.password.utf8) else {return}
        try await stream.send(Data([1,0]))
        let frame = try await ProxyHandshake.socksFrame(stream)
        let probe = Data("example.com".utf8)
        if frame == Data([5,1,0,3,UInt8(probe.count)]) + probe + Data([1,187]) {
            try await stream.send(fakeAck)
            return
        }
        let domain = Data("browser.test".utf8)
        guard frame == Data([5,1,0,3,UInt8(domain.count)]) + domain + Data([0,80]) else {return}
        try await stream.send(fakeAck)
    }
    let raw = try await stream.header()
    let lines = String(decoding:raw, as:UTF8.self).components(separatedBy:"\r\n")
    if let auth = auth, !socks, !lines.contains("Proxy-Authorization: Basic \(auth.basic)") {return}
    let parts = lines[0].split(separator:" ")
    if lines[0].hasPrefix("CONNECT example.com:443 ") {
        if await counts.rejectProxy { return }
        try await stream.send(Data("HTTP/1.1 200 OK\r\n\r\n".utf8))
        return
    }
    guard parts.count==3, parts[0]=="GET" else {return}
    var path = String(parts[1])
    if !socks {
        guard let origin = ["http://browser.test","http://result.test"].first(where:{ path.hasPrefix($0+"/") }) else {return}
        path.removeFirst(origin.count)
    }
    var body = "ok"
    let match = """
        if (Intl.DateTimeFormat().resolvedOptions().timeZone !== '\(region.timeZone)') fetch('/wrong/zone')
        if (Intl.NumberFormat().resolvedOptions().locale !== '\(region.language)') fetch('/wrong/locale')
        if (navigator.language !== '\(region.language)') fetch('/wrong/language')
        if (!matchMedia('(prefers-color-scheme: \(fingerprint.scheme.rawValue))').matches) fetch('/wrong/scheme')
        """
    if path == "/sync" || path == "/sync-modern" || path == "/next" {
        body = """
        <!doctype html><style>body{margin:0;height:4000px}button{width:120px;height:50px}</style>
        <button onclick="this.textContent=Number(this.textContent)+1">0</button>
        <input id="query" type="search"><input id="protected" type="password">
        <input id="otp" autocomplete="one-time-code"><a href="/next" style="position:fixed;top:0;left:125px;width:75px;height:50px">Next</a>
        <label style="position:fixed;top:0;left:215px;width:150px;height:50px">Check <input type="checkbox" id="choice"></label>
        <style>
        .field,.submit,#stable{position:fixed;top:72px;height:34px;box-sizing:border-box}
        .field{left:10px;width:175px}.submit{left:195px;width:95px}#stable{left:310px;width:90px}
        </style>
        <form id="classic"><input id="kw" name="wd" class="field" autocomplete="off"><input type="submit" id="su" class="submit"></form>
        <div id="modern"><textarea id="chat-textarea" class="field"></textarea><button id="chat-submit-button" class="submit"><span>Search</span></button></div>
        <button id="stable" onclick="this.textContent='done'">Test</button>
        <div id="content_left" style="position:fixed;left:10px;top:120px">
          <h3 style="margin:0"><a href="/hop" target="_blank" rel="noopener" style="display:block;width:110px;height:40px">Result</a></h3>
        </div>
        <button id="single" style="position:fixed;left:180px;top:120px"
            onclick="if(\(index)===0)window.open('/item','_blank')">Single</button>
        <script>
        // Two public search layouts, with different visibility and extra siblings.
        const modernLayout = \(index) === \(path == "/sync-modern" ? 0 : 1)
        document.querySelector('#classic').hidden=modernLayout
        document.querySelector('#modern').hidden=!modernLayout
        const field=document.querySelector(modernLayout?'#chat-textarea':'#kw')
        if(\(index)===2) {
          // On the third page, focusing the visible classic box mounts a
          // second, transparent layout. Its elements still have client rects.
          field.addEventListener('focus',()=>{
            const background=document.querySelector('#modern')
            background.style.cssText='opacity:0;pointer-events:none'
            background.hidden=false
          },{once:true})
          field.addEventListener('input',e=>{
            if(window.rejectEdit)field.value=''
            if(e.isTrusted)window.nativeEdit=true
          })
        }
        window.searchCount=0
        function search(e){ e.preventDefault(); window.searchCount++; window.searched=field.value }
        document.querySelector('#classic').onsubmit=search
        document.querySelector('#chat-submit-button').onclick=search
        if(modernLayout)field.onkeydown=e=>{if(e.key==='Enter'&&!e.isComposing)search(e)}
        if(\(index)!==0) document.querySelector('#classic').before(document.createElement('aside'))
        </script>
        """
    } else if path == "/hop" {
        body = "<!doctype html><script>setTimeout(()=>location.replace('http://result.test/item'),120)</script>"
    } else if path == "/item" || path == "/deeper" {
        body = """
        <!doctype html><style>body{margin:0;height:3100px}button{width:110px;height:45px}</style>
        <button id="counter" onclick="this.textContent=Number(this.textContent)+1">0</button>
        <button id="more" onclick="window.open('/deeper','_blank','popup,width=620,height=460')">More</button>
        <input id="editor" type="text" style="position:fixed;top:60px;left:5px;height:35px">
        <script>
        window.configured=Intl.DateTimeFormat().resolvedOptions().timeZone==='\(region.timeZone)' &&
          Intl.NumberFormat().resolvedOptions().locale==='\(region.language)' &&
          matchMedia('(prefers-color-scheme: \(fingerprint.scheme.rawValue))').matches
        let reset=true
        editor.addEventListener('input',e=>{
          if(!e.isTrusted && reset){reset=false;editor.value=''}
        })
        </script>
        """
    } else if path == "/start/\(index)" {
        await counts.start()
        if !lines.contains(where: { $0.lowercased().hasPrefix("accept-language: " + region.language.lowercased()) }) {
            print("CHECK mismatch header")
            await counts.reject()
        }
        body = """
        <!doctype html><title>Fixture</title>
        <script>
        \(match)
        // The outer window can still be zero-sized before the first paint.
        const popup = (tries=0) => {
          if (outerWidth !== \(fingerprint.width) || outerHeight !== \(fingerprint.height)) {
            if (tries < 20) return setTimeout(() => popup(tries + 1), 100)
            const reason = (!outerWidth || !outerHeight) ? 'zero' :
              outerWidth === \(fingerprint.width) ? 'height' : outerHeight === \(fingerprint.height) ? 'width' :
              innerWidth === \(fingerprint.width) ? 'inner' : 'both'
            return fetch('/wrong/' + reason)
          }
          if (!window.open('/new-tab', '_blank')) fetch('/wrong/popup')
        }
        if (\(index)===1) {
          Promise.all(['geolocation','camera','microphone','notifications'].map(name=>navigator.permissions.query({name}))).then(results=>{
            fetch(results.every(r=>r.state==='denied')?'/location':'/wrong/privacy')
            popup()
          }).catch(()=>fetch('/wrong/privacy'))
        } else navigator.geolocation.getCurrentPosition(({coords}) => {
          fetch(Math.abs(coords.latitude - \(region.latitude)) < 0.00001 &&
                Math.abs(coords.longitude - \(region.longitude)) < 0.00001
            ? (coords.accuracy === 10000 ? '/location' : '/wrong/accuracy') : '/wrong/geo')
          popup()
        }, e => fetch('/wrong/' + ['geo','denied','unavailable','timeout'][e.code]), {timeout:5000})
        const saved=localStorage.getItem('k'), marker='m\(index)';
        const previous=document.cookie;
        const fresh=saved===null && previous==='';
        const resumed=saved===marker && previous==='mark='+marker;
        const tabOk=sessionStorage.getItem('isolation')===null;
        sessionStorage.setItem('isolation',marker);
        if(fresh){
          document.cookie='mark='+marker+'; Max-Age=3600; Path=/';
          localStorage.setItem('k',marker);
        }
        const fail=()=>fetch('/wrong');
        const req=indexedDB.open('browser-test',1);
        req.onupgradeneeded=()=>req.result.createObjectStore('checks');
        req.onerror=fail;
        req.onsuccess=()=>{
          const db=req.result, tx=db.transaction('checks','readwrite');
          const store=tx.objectStore('checks'), read=store.get('k');
          let valid=false;
          read.onsuccess=()=>{
            valid=(fresh&&read.result===undefined)||(resumed&&read.result===marker);
            if(valid&&fresh)store.put(marker,'k');
          };
          tx.onabort=fail;
          tx.oncomplete=()=>{
            db.close();
            if(valid&&tabOk&&sessionStorage.getItem('isolation')===marker)
              fetch(fresh?'/first':'/again');
            else fail();
          };
        };
        </script>
        """
    } else if path=="/new-tab" {
        body = "<!doctype html><script>\(match)\nfetch('/popup')</script>"
    } else if path=="/location" {
        await counts.position()
    } else if path=="/popup" {
        await counts.popup()
    } else if path=="/first" || path=="/again" {
        await counts.callback()
        let expected = "cookie: mark=m\(index)"
        if lines.contains(where:{ $0.lowercased()==expected }) {await counts.accept(index + (path=="/again" ? 100 : 0))}
        else {await counts.reject()}
    } else if path.hasPrefix("/wrong") || path.hasPrefix("/start/") {
        for label in ["zone","locale","language","scheme","geo","popup","zero","height","width","inner","both","accuracy","denied","unavailable","timeout"] where path == "/wrong/" + label {
            print("CHECK mismatch \(label)")
        }
        await counts.reject()
    }
    let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"+body
    try await stream.send(Data(answer.utf8))
}

@main
struct ChromeTests {
    // A Chrome helper can finish writing a cache just after the browser exits.
    private static func removeFixture(_ root: URL) async throws {
        let fm = FileManager.default
        for _ in 0..<5 {
            if !fm.fileExists(atPath: root.path) { return }
            do { try fm.removeItem(at: root); return }
            catch { try await Task.sleep(nanoseconds: 250_000_000) }
        }
        if fm.fileExists(atPath: root.path) { throw Notice("cleanup") }
    }

    @MainActor
    static func testLibrary(download: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:root) }
        let library = EngineLibrary(root:root)
        var phase = "discovery"
        do {
            guard let stable = library.defaultBuild else { throw Notice("engine.missing") }
            phase = "system.verify"
            let check = try await library.validate(stable)
            guard check.passed && check.protocolVersion != nil else { throw Notice("engine.system") }
            print("PASS engine.system protocol launch local.page")
            phase = "copy"
            let key = try await library.install(source:stable.bundle)
            guard let saved = library.resolve(key), saved.managed, saved.version == stable.version else { throw Notice("engine.copy") }
            phase = "copy.probe"
            _ = try await library.validate(saved)
            try library.choose(key)
            guard EngineLibrary(root:root).defaultBuild?.key == key else { throw Notice("engine.default") }
            print("PASS engine.copy pin default.reload")
            guard download else { return }
            phase = "online.catalog"
            let feed = try await EngineInstaller.releases()
            guard let chosen = feed.first, chosen.channel == "Stable" else { throw Notice("engine.feed") }
            phase = "online.download"
            let picked = try await library.download(chosen)
            guard let testing = library.resolve(picked), testing.managed, testing.family == .testing else { throw Notice("engine.official") }
            print("PASS engine.official.install")
            phase = "online.probe"
            _ = try await library.validate(testing)
            phase = "online.integrity"
            let extra = testing.bundle.appendingPathComponent("test-changed")
            try Data("synthetic".utf8).write(to:extra,options:.withoutOverwriting)
            guard (try? testing.verify()) == nil else { throw Notice("engine.tamper") }
            print("PASS engine.official.probe digest.tamper")
        } catch {
            print("CHECK engine.phase \(phase)")
            throw error
        }
    }
    @MainActor
    static func checkSync(_ app: Controller, _ ids: [UUID], visible: Bool) async throws {
        try await app.start(ids)
        if visible {
            _ = try await app.windowAction(.arrange,ids:ids,plan:TilePlan(style:.four))
            try await app.focus(ids[0])
        }
        var pages = try ids.map { id -> (ChromeSettings,String) in
            guard let chrome = app.testChrome(id), chrome.managedPages.count == 1,
                  let session = chrome.managedPages.keys.first else { throw Notice("sync.target") }
            return (chrome,session)
        }
        func matches(_ i:Int,_ script:String) async throws -> Bool {
            let (chrome,session) = pages[i]
            let reply = try await chrome.send("Runtime.evaluate",["expression":script,"returnByValue":true],to:session)
            return (reply["result"] as? [String:Any])?["value"] as? Bool == true
        }
        func expect(_ indexes:[Int],_ expression:String,_ label:String) async throws {
            for i in indexes {
                var ok = false
                for _ in 0..<60 {
                    if (try? await matches(i,expression)) == true { ok = true; break }
                    try await Task.sleep(nanoseconds:40_000_000)
                }
                if !ok {
                    print("CHECK sync failed.page=\(i) active=\(app.windowSync?.activePlan != nil) notice=\(app.syncNotice != nil)")
                    let focus = (try? await matches(i,"document.hasFocus()")) == true
                    let shown = (try? await matches(i,"!document.hidden")) == true
                    let hit = (try? await matches(i,"document.elementFromPoint(20,20)===document.querySelector('button')")) == true
                    print("CHECK sync focused=\(focus) visible=\(shown) hit=\(hit) front=\(app.windowItems().contains{ $0.id==ids[i] && $0.active })")
                    throw Notice("sync."+label)
                }
            }
        }
        func click(_ i:Int, x:Int = 20, y:Int = 20) async throws {
            let (chrome,session) = pages[i]
            for type in ["mousePressed","mouseReleased"] {
                try await chrome.send("Input.dispatchMouseEvent",
                    ["type":type,"x":x,"y":y,"button":"left","clickCount":1],to:session)
            }
        }
        func type(_ selector:String) async throws {
            _ = try await matches(0,"document.getElementById('\(selector)').focus()")
            try await pages[0].0.send("Input.insertText",["text":"测试 abc"],to:pages[0].1)
        }
        let followers = [1,2]
        func expectTextStatus(_ i: Int, _ expected: WindowSync.TextStatus) async throws {
            for _ in 0..<55 {
                if app.windowSync?.textStatus(ids[i]) == expected { return }
                try await Task.sleep(nanoseconds:40_000_000)
            }
            throw Notice("sync.text.status."+expected.rawValue)
        }
        let plan = SyncPlan(leader:ids[0],followers:[ids[1],ids[2]],clicks:true,scroll:true,text:true)
        try await expect([0,1,2],"!!document.querySelector('button') && !!field","ready")
        if visible, let front = await pages[0].0.primaryBounds(), let back = await pages[2].0.primaryBounds() {
            _ = try await pages[2].0.move(back.id,to:front.frame)
            try await app.focus(ids[0])
        }
        try await app.startSync(plan)
        let button = "document.querySelector('button')"
        try await click(0)
        try await expect([0],"document.hasFocus()","active")
        try await expect(followers,button+".textContent==='1'","click")
        try await click(0,x:230)
        try await expect([0,1,2],"choice.checked","label")
        try await click(1)
        if visible { try await app.focus(ids[0]) }
        _ = try await matches(0,button+".click()")
        try await type("protected")
        try await type("otp")
        try await type("query")
        try await expect(followers,"query.value==='测试 abc' && !protected.value && !otp.value && choice.checked","field")
        guard try await matches(0,button+".textContent==='2'"),
              try await matches(2,button+".textContent==='1'") else { throw Notice("sync.feedback") }
        try await click(0,x:325,y:85)
        try await expect(followers,"document.getElementById('stable').textContent==='done'","anchor")
        try await click(0,x:60,y:85)
        try await expect(followers,"document.activeElement===field","search.focus")
        _ = try await matches(0,"field.value='ignored';field.dispatchEvent(new CompositionEvent('compositionend',{bubbles:true}));field.value=''")
        let (source,session) = pages[0]
        try await source.send("Input.imeSetComposition",["text":"ce","selectionStart":2,"selectionEnd":2],to:session)
        try await expect(followers,"field.value===''","search.composition")
        try await source.send("Input.insertText",["text":"测试"],to:session)
        try await expect([0,1],"field.value==='测试'","search.input")
        try await expect([2],"field.value==='测试' && document.querySelector('#chat-textarea').value===''","third.visible.field")
        try await expect([2],"window.nativeEdit===true","third.native")
        // A late page redraw used to happen after the previous one-shot check.
        try await Task.sleep(nanoseconds:185_000_000)
        _ = try await matches(2,"field.value=''")
        try await expect([2],"field.value==='测试'","third.late.redraw")
        try await expectTextStatus(1,.synced)
        try await expectTextStatus(2,.synced)
        _ = try await matches(2,"window.rejectEdit=true")
        try await source.send("Input.insertText",["text":"123"],to:session)
        try await expect([1],"field.value==='测试123'","second.unaffected")
        try await expectTextStatus(2,.notRetained)
        guard app.windowStatus().items.first(where: { $0.id==ids[1] })?.textStatus == .synced else {
            throw Notice("sync.third.isolation")
        }
        _ = try await matches(2,"window.rejectEdit=false")
        _ = try await matches(0,"field.select()")
        try await source.send("Input.insertText",["text":"测试"],to:session)
        try await expect([0,1,2],"field.value==='测试'","third.recover")
        try await expectTextStatus(2,.synced)
        print("PASS sync third.visible native.input redraw independent.status recovery")
        try await source.send("Input.dispatchKeyEvent",["type":"keyDown","key":"Enter","code":"Enter",
            "windowsVirtualKeyCode":13,"text":"\r"],to:session)
        try await source.send("Input.dispatchKeyEvent",["type":"keyUp","key":"Enter","code":"Enter",
            "windowsVirtualKeyCode":13],to:session)
        try await expect([0,1,2],"window.searchCount===1 && window.searched==='测试'","search.enter")
        try await click(0,x:235,y:85)
        try await expect([0,1,2],"window.searchCount===2 && window.searched==='测试'","search.button")
        print("PASS sync search layouts ime enter button stable.anchor")
        let roots = pages.map { $0.1 }
        func waitGroup(_ label:String, from old:[String], matching expected:[String]? = nil) async throws {
            for _ in 0..<200 {
                if let sessions = app.windowSync?.testSessions, sessions.count == ids.count,
                   sessions != old, expected == nil || sessions == expected {
                    for i in pages.indices { pages[i].1 = sessions[i] }
                    try await expect([0],"document.hasFocus() && !document.hidden",label+".focus")
                    return
                }
                try await Task.sleep(nanoseconds:40_000_000)
            }
            print("CHECK sync targets=\(pages.map { $0.0.managedPages.count }.reduce(0,+)) active=\(app.windowSync != nil) notice=\(app.syncNotice != nil)")
            throw Notice("sync."+label)
        }
        func closeSource() async throws {
            guard let target = source.managedPages[pages[0].1] else { throw Notice("sync.close.source") }
            try await source.send("Target.closeTarget",["targetId":target])
        }
        try await click(0,x:30,y:130)
        try await waitGroup("result",from:roots)
        try await expect([0,1,2],"location.hostname==='result.test' && !!document.getElementById('counter')","redirect")
        try await expect([0,1,2],"window.configured","result.settings")
        try await Task.sleep(nanoseconds:220_000_000)
        guard app.windowStatus().syncPage == "新页 · 第 1 层" else { throw Notice("sync.result.state") }
        let resultSessions = pages.map { $0.1 }
        try await click(0)
        try await expect([0,1,2],"counter.textContent==='1'","result.click")
        try await click(0,x:30,y:75)
        for word in ["中文","连续","输入"] {
            try await source.send("Input.imeSetComposition",["text":"abc","selectionStart":3,"selectionEnd":3],to:pages[0].1)
            _ = try await matches(0,"window.dispatchEvent(new FocusEvent('blur'))")
            try await source.send("Input.insertText",["text":word],to:pages[0].1)
            // The fixture discards the first mirrored value during a redraw.
            if word == "中文" { try await expect(followers,"editor.value==='中文'","result.repair") }
        }
        try await expect([0,1,2],"editor.value==='中文连续输入'","result.ime")
        // Switch again as soon as the source is visible. An older asynchronous
        // focus request must not bring the previous tab back over the new one.
        for _ in 0..<3 {
            try await source.send("Page.bringToFront",to:roots[0])
            try await waitGroup("switch.back",from:resultSessions,matching:roots)
            try await source.send("Page.bringToFront",to:resultSessions[0])
            try await waitGroup("switch.result",from:roots,matching:resultSessions)
        }
        try await expect(followers,"!document.hidden","switch.followers")
        try await expect([0],"document.hasFocus() && !document.hidden","switch.stable")
        try await click(0,x:150)
        try await waitGroup("popup",from:resultSessions)
        let popupSessions = pages.map { $0.1 }
        try await expect([0,1,2],"location.pathname==='/deeper' && !!document.getElementById('counter')","popup.ready")
        try await expect([0,1,2],"window.configured","popup.settings")
        guard app.windowStatus().syncPage == "新页 · 第 2 层" else { throw Notice("sync.popup.state") }
        try await click(0)
        try await expect([0,1,2],"counter.textContent==='1'","popup.click")
        try await closeSource()
        try await waitGroup("close.popup",from:popupSessions,matching:resultSessions)
        try await click(0)
        try await expect([0,1,2],"counter.textContent==='2'","popup.return")
        try await closeSource()
        try await waitGroup("close.result",from:resultSessions,matching:roots)
        guard app.windowStatus().syncPage == "原页" else { throw Notice("sync.root.state") }
        print("PASS sync result redirect repeat.ime switch nested.popup return")
        let originalSessions = Set(source.managedPages.keys)
        try await click(0,x:195,y:135)
        for _ in 0..<100 where app.syncNotice == nil { try await Task.sleep(nanoseconds:50_000_000) }
        let opened = Set(source.managedPages.keys).subtracting(originalSessions)
        guard opened.count == 1, let unpaired = opened.first, app.syncNotice != nil,
              app.windowSync?.testSessions == roots else { throw Notice("sync.partial") }
        pages[0].1 = unpaired
        try await expect([0],"!!document.getElementById('editor')","partial.open")
        try await type("editor")
        try await expect(followers,"field.value==='测试' && window.searchCount===2","partial.isolated")
        try await closeSource()
        pages[0].1 = roots[0]
        try await source.send("Page.bringToFront",to:roots[0])
        try await expect([0],"document.hasFocus()","partial.return")
        print("PASS sync unpaired excluded original group retained")
        _ = try await matches(0,"scrollTo(0,document.documentElement.scrollHeight)")
        try await expect(followers,"scrollY>0 && scrollY+innerHeight>=document.documentElement.scrollHeight-1","scroll")
        print("PASS sync two.followers click input sensitive.skip scroll no.feedback")
        if visible {
            var options = app.windows.options
            options.floatingBar = false
            options.shortcuts = false
            try app.windows.update(options)
            let manager = NSWindow(contentRect:.zero,styleMask:.borderless,backing:.buffered,defer:false)
            manager.isReleasedWhenClosed = false
            let panel = WindowPanel(controller:app,manager:manager)
            try panel.verifySyncStop()
            print("PASS sync visible.windows floating.stop")
        } else { app.stopSync() }
        _ = try await matches(0,"scrollTo(0,0)")
        try await Task.sleep(nanoseconds:120_000_000)
        try await click(0)
        try await Task.sleep(nanoseconds:120_000_000)
        guard try await matches(2,button+".textContent==='1'") else { throw Notice("sync.stop") }
        print("PASS sync stopped.no.forward")
        let clicksOnly = SyncPlan(leader:ids[0],followers:[ids[2]],clicks:true,scroll:false,text:false)
        try await app.startSync(clicksOnly)
        if visible { try await app.focus(ids[0]) }
        try await type("query")
        try await click(0)
        try await expect([2],button+".textContent==='2' && query.value==='测试 abc'","restart")
        try await expect([1],button+".textContent==='2'","scope")
        try await click(0,x:150)
        try await expect([0,2],"location.pathname==='/next' && !!document.querySelector('button')","navigation")
        try await Task.sleep(nanoseconds:150_000_000)
        guard app.windowSync?.activePlan != nil else { throw Notice("sync.attach") }
        try await expect([0],"document.hasFocus() && document.elementFromPoint(20,20) === document.querySelector('button')","focus")
        try await click(0)
        try await expect([0],button+".textContent==='1'","local.click")
        try await expect([2],button+".textContent==='1'","new.document")
        print("PASS sync same.origin navigation reattach")
        _ = try await matches(2,button+".hidden=true")
        try await click(0)
        for _ in 0..<50 where app.syncNotice == nil { try await Task.sleep(nanoseconds:40_000_000) }
        guard app.windowStatus().syncPlan == clicksOnly, app.syncNotice != nil else { throw Notice("sync.mismatch") }
        _ = try await matches(2,button+".hidden=false")
        try await click(0)
        try await expect([2],button+".textContent==='2'","mismatch.recovery")
        try await pages[2].0.send("Page.navigate",["url":"about:blank"],to:pages[2].1)
        for _ in 0..<50 where app.windowStatus().syncPlan != nil { try await Task.sleep(nanoseconds:40_000_000) }
        guard app.windowStatus().syncPlan == nil else { throw Notice("sync.origin") }
        do {
            try await app.startSync(clicksOnly)
            throw Notice("sync.internal")
        } catch {
            guard app.windowSync == nil else { throw Notice("sync.internal") }
        }
        print("PASS sync mismatch protected.page disconnect")
        try await app.startSync(SyncPlan(leader:ids[0],followers:[ids[1]],clicks:true,scroll:false,text:false))
        app.stop([ids[1]])
        guard app.windowStatus().syncPlan == nil, app.windowStatus().syncNotice != nil else { throw Notice("sync.exit") }
        print("PASS sync stop restart subset options shutdown")
    }

    @MainActor
    static func run() async throws {
        if CommandLine.arguments.contains("--engines") {
            try await testLibrary(download:CommandLine.arguments.contains("--official"))
            return
        }
        guard Browser.executable() != nil else {throw Notice("no.chrome")}
        let pair = CommandLine.arguments.contains("--window-pair")
        let sync = CommandLine.arguments.contains("--sync")
        let window = pair || CommandLine.arguments.contains("--window")
        if window { NSApplication.shared.setActivationPolicy(.accessory) }
        let count = sync ? 3 : pair ? 2 : window ? 1 : CommandLine.arguments.contains("--small") ? 4 :
            (ProcessInfo.processInfo.physicalMemory >= 12*1024*1024*1024 ? 10 : 4)
        let root = URL(fileURLWithPath:"work",isDirectory:true).appendingPathComponent(UUID().uuidString)
        let catalog = try Catalog(directory:root,vault:FakeVault())
        let counts = Counts()
        var servers = [MockListener]()
        let tokyo = try ProxyRegion(country: "JP", timeZone: "Asia/Tokyo", latitude: 35.7, longitude: 139.7)
        let paris = try ProxyRegion(country: "FR", timeZone: "Europe/Paris", latitude: 48.9, longitude: 2.4)
        let plan = NodeSettings(multiplier:731,key:String(repeating:"b",count:32))
        let fixed = ["线路 A", "🌍 线路 B"]
        var auto = 0
        defer {servers.forEach{$0.stop()}}
        for index in 0..<count {
            let pinned = index==4 || index==5 ? fixed[index-4] : nil
            let mapping = pinned.map {plan.map($0)}
            let auth = index < 2 ? nil : (mapping?.1 ?? Credentials(username:"fixture\(index)", password:"generated\(index)"))
            let kind: Route = index < 2 || pinned != nil ? .clash : index % 2 == 0 ? .http : .socks5
            let mock = try MockListener(port:mapping?.0.port)
            let region = index == 0 || index == 1 ? tokyo : paris
            let port = try await mock.start { stream in
                let fingerprint = await MainActor.run { catalog.items[index].fingerprint! }
                try await fakeWebsite(stream,index,auth,kind == .socks5 || pinned != nil,counts,region,fingerprint)
            }
            servers.append(mock)
            if index == 0 {auto = Int(port)}
            try catalog.save([Draft(name:"T\(index)", group:"test",kind:kind,host:"127.0.0.1",port:index == 0 || pinned != nil ? 0:Int(port),
                                    auth:auth == nil || pinned != nil ? "none":"replace",username:pinned == nil ? auth?.username:nil,
                                    password:pinned == nil ? auth?.password:nil,node:pinned,
                                    options:index==1 ? ProfileOptions(preset:.japan,blocked:Set(SiteRestriction.allCases)) : nil)])
        }
        let app = Controller(catalog:catalog,detect:{Detection(port:auto,source:"fixture")},options:{dir,ep in
            let args = Browser.arguments(directory:dir,proxy:ep)
            // macOS can occlude the fixture window while a test runs. Keep its
            // page callbacks scheduled without changing production launch flags.
            let display = window && sync ? [] : window
                ? ["--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
                   "--disable-background-timer-throttling"]
                : ["--headless=new"]
            return args + display + (sync ? [] : ["--disable-popup-blocking"]) + ["--use-mock-keychain","--no-pings","--disable-background-networking",
                           "--disable-sync","--disable-component-update","--disable-default-apps","--disable-extensions",
                           "--disable-gpu","--disable-domain-reliability","--password-store=basic",
                           "--unsafely-treat-insecure-origin-as-secure=http://browser.test",
                           "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"]
        },nodeSource:NodeSource(list:{fixed},settings:{plan}), lookup: { endpoint in
            endpoint.port == auto ? tokyo : paris
        }, startPage: { dir in
            if sync { return URL(string:window ? "http://browser.test/sync-modern" : "http://browser.test/sync")! }
            let index = catalog.items.firstIndex { catalog.profile($0.id) == dir }!
            return URL(string: "http://browser.test/start/\(index == count ? 0 : index)")!
        })
        let ids = catalog.items.map(\.id)
        let fingerprints = catalog.items.map(\.fingerprint)
        guard let key = app.engines.defaultBuild?.key else { throw Notice("engine.default") }
        try app.configure([ids[0]],options:ProfileOptions(engine:key),group:nil)
        do {
            if sync {
                try await checkSync(app,ids,visible:window)
                app.shutdown()
                for _ in 0..<280 where app.isActive { try await Task.sleep(nanoseconds:100_000_000) }
                guard !app.isActive else { throw Notice("sync.close") }
                try await removeFixture(root)
                print("PASS sync fixture.closed")
                return
            }
            for round in 1...2 {
                var current = round==1 ? ids : Array(ids.prefix(6))
                if round == 2 {
                    let archive = root.appendingPathComponent("test.mbak")
                    let password = UUID().uuidString
                    try ProfileBackup.export([.init(row:catalog.items[0], folder:catalog.profile(ids[0]))],
                                             to:archive,password:password)
                    try catalog.restore(ProfileBackup.unpack(archive,into:root,password:password))
                    current[0] = catalog.items[count].id
                    guard current[0] != ids[0], catalog.items[count].record?.device != nil else { throw Notice("migration") }
                    let origin = catalog.profile(ids[0])
                    let copy = catalog.profile(current[0])
                    for (label,subpath) in [("cookie","Default/Cookies"),("prefs","Default/Preferences"),("state","Local State"),
                                            ("local","Default/Local Storage/leveldb/CURRENT"),("index","Default/IndexedDB")] {
                        let from = origin.appendingPathComponent(subpath), to = copy.appendingPathComponent(subpath)
                        guard FileManager.default.fileExists(atPath:from.path),
                              FileManager.default.contentsEqual(atPath:from.path,andPath:to.path) else {
                            throw Notice("migration.file." + label)
                        }
                    }
                }
                let target = round==1 ? count: count+current.count
                try await app.start(current)
                for profile in app.snapshot().profiles where current.contains(profile.id) {
                    guard profile.engine.key == key, profile.engine.protocolVersion != nil,
                          try catalog.find(profile.id).lastEngine == key else { throw Notice("engine.runtime") }
                }
                guard try catalog.find(current[0]).engine == key else { throw Notice("engine.restored.pin") }
                print("PASS engine full.version protocol pin")
                guard catalog.items.prefix(count).map(\.fingerprint) == fingerprints else { throw Notice("fingerprint.changed") }
                for profile in app.snapshot().profiles where current.contains(profile.id) {
                    guard let report = profile.report, !report.needsReview else {
                        let states = profile.report?.rows.map { $0.state }.joined(separator: " ") ?? "missing"
                        print("CHECK startup.report \(states)")
                        throw Notice("startup.report")
                    }
                }
                for _ in 0..<160 {
                    let (n,bad) = await counts.totals()
                    let regional = await counts.verified(target)
                    if (n>=target && regional) || bad>0 || !app.isActive {break}
                    try await Task.sleep(nanoseconds:120_000_000)
                }
                let (n,bad) = await counts.totals()
                let live = app.snapshot().profiles.filter{$0.state=="running"}.count
                print("CHECK chrome round=\(round) active=\(live) marks=\(n) mismatch=\(bad)")
                await counts.report()
                let regional = await counts.verified(target)
                if n != target || live != current.count || bad != 0 || !regional ||
                    app.snapshot().profiles.contains(where: { $0.problem != nil }) {
                    for (i,p) in app.snapshot().profiles.enumerated() where current.contains(p.id) {
                        print("CHECK idx=\(i) state=\(p.state) marked=\(await counts.hits.contains(i+(round==2 ? 100:0))) problem=\(p.problem != nil)")
                    }
                    throw Notice("marks")
                }
                try await Task.sleep(nanoseconds:1_500_000_000)
                if round == 1 {
                    await counts.outage(true)
                    do {
                        try await app.test(current[0])
                        throw Notice("missed.disconnect")
                    } catch {
                        let snapshot = app.snapshot().profiles
                        guard snapshot[0].state == "running", snapshot[0].health?.paused == true,
                              !snapshot.dropFirst().contains(where: { $0.health?.paused == true }) else {
                            throw Notice("missed.disconnect")
                        }
                    }
                    await counts.outage(false)
                }
                do { try await app.inspectFingerprint(current[0], location: round == 2, resume: round == 1) }
                catch {
                    let health = app.snapshot().profiles.first { $0.id == current[0] }?.health
                    print("CHECK inspection paused=\(health?.paused == true) monitoring=\(health?.checking == true)")
                    throw error
                }
                let first = app.snapshot().profiles.first { $0.id == current[0] }
                guard first?.health?.paused == false else { throw Notice("resume") }
                let inspection = first?.report
                let samples = await app.resources(refresh:true)
                guard let sample = samples.first(where: { $0.id == current[0] }), sample.processes > 1,
                      sample.cpu != nil, (sample.memory ?? 0) > 0, (sample.disk ?? 0) > 0 else { throw Notice("resource.sample") }
                print("PASS chrome resource.tree cpu memory")
                let info = inspection?.rows.filter { $0.state == "info" }.count
                guard inspection?.needsReview == false, info == (round == 2 ? 0 : 1) else {
                    let states = inspection?.rows.map { $0.state }.joined(separator: " ") ?? "missing"
                    print("CHECK manual.report \(states)")
                    throw Notice("manual.report")
                }
                print("CHECK manual.report passed")
                if round == 1 && CommandLine.arguments.contains("--stress") {
                    for id in current {
                        try await app.inspectFingerprint(id)
                        let p = app.snapshot().profiles.first { $0.id == id }
                        guard p?.report?.needsReview == false else { throw Notice("background.inspect") }
                    }
                    print("PASS background.probe all.profiles")
                }
                let check = app.inspectIsolation().filter{current.contains($0.id)}
                if window {
                    let initial = await app.windows.testWindows(current[0])
                    guard !initial.isEmpty else {throw Notice("window.missing")}
                    print("CHECK window.dock=\(app.windows.marked(current[0]) == true) windows=\(initial.count)")
                    _ = try await app.windowAction(.arrange,plan:TilePlan(style:.two))
                    let tiled = await app.windows.testWindows(current[0])
                    guard app.windows.canUndo, let frame=tiled.first, !frame.frame.near(initial[0].frame) else { throw Notice("window.arrange") }
                    if pair, let other = await app.windows.testWindows(current[1]).first {
                        guard other.frame.left != frame.frame.left || other.frame.top != frame.frame.top else { throw Notice("window.pair") }
                    }
                    _ = try await app.windowAction(.minimize)
                    let mini = await app.windows.testWindows(current[0])
                    guard !mini.isEmpty,mini.allSatisfy({ $0.state == "minimized" }) else { throw Notice("window.minimize") }
                    try await app.focus(current[0])
                    guard await app.windows.testWindows(current[0]).contains(where: { $0.state == "normal" }) else {throw Notice("window.focus")}
                    _ = try await app.windowAction(.restore)
                    if pair && round == 1 {
                        var preferences = app.windows.options
                        preferences.shortcuts = false
                        try app.windows.update(preferences)
                        let manager = NSWindow(contentRect:.zero,styleMask:.borderless,backing:.buffered,defer:false)
                        let panel = WindowPanel(controller:app,manager:manager)
                        try await Task.sleep(nanoseconds:500_000_000)
                        try panel.verifyPanel()
                        print("PASS window panel title.tags drag.hit toggle pin")
                    }
                    _ = try await app.windowAction(.undo)
                    guard !app.windows.canUndo, catalog.items.prefix(count).map(\.fingerprint) == fingerprints else { throw Notice("window.undo") }
                    print("PASS window layout minimize focus restore undo")
                }
                let verified = check.filter{$0.state=="live"}.count
                let caches=Set(current.map{Isolation.cache(catalog.profile($0))})
                let downloads=Set(current.map{Isolation.downloads(catalog.profile($0))})
                print("CHECK live=\(verified) caches=\(caches.count) downloads=\(downloads.count)")
                if verified != current.count {
                    for row in check where row.state != "live" {
                        let reason = row.reason.contains("目录锁") ? "lock" : row.reason.contains("缓存") ? "prefs" :
                            row.reason.contains("参数") ? "flags" : row.reason.contains("链接") ? "links" : "other"
                        print("CHECK audit=\(reason)")
                    }
                }
                guard verified==current.count,caches.count==current.count,downloads.count==current.count else {
                    throw Notice("audit")
                }
                app.stop(current)
                for _ in 0..<280 where app.isActive {try await Task.sleep(nanoseconds:100_000_000)}
                if app.isActive {print("FAIL open.count=\(app.snapshot().profiles.filter{$0.state != "idle"}.count)"); throw Notice("close")}
                let persistent = current.map{catalog.profile($0).appendingPathComponent("Default")}
                let cookies = persistent.filter{FileManager.default.fileExists(atPath:$0.appendingPathComponent("Cookies").path)}
                let storage = persistent.filter{FileManager.default.fileExists(atPath:$0.appendingPathComponent("Local Storage/leveldb").path)}
                var disks = 0
                for path in cookies {
                    var db: OpaquePointer?
                    var stmt: OpaquePointer?
                    let file = path.appendingPathComponent("Cookies").path
                    defer {sqlite3_finalize(stmt);sqlite3_close(db)}
                    if sqlite3_open_v2(file,&db,SQLITE_OPEN_READONLY,nil) == SQLITE_OK &&
                        sqlite3_prepare_v2(db,"SELECT 1 FROM cookies WHERE host_key='browser.test' AND name='mark' LIMIT 1",-1,&stmt,nil)==SQLITE_OK &&
                        sqlite3_step(stmt)==SQLITE_ROW {disks += 1}
                }
                print("CHECK cookie.rows=\(disks)")
                print("CHECK cookies=\(cookies.count) storage=\(storage.count)")
                let off=app.inspectIsolation().filter{current.contains($0.id) && $0.state=="ready"}.count
                guard disks==current.count,off==current.count else { throw Notice("offline.audit") }
                print("PASS indexedDB localStorage sessionStorage cookie isolation=\(off)")
                if round==1 {try await Task.sleep(nanoseconds:1_200_000_000)}
            }
        } catch {
            app.shutdown()
            for _ in 0..<280 where app.isActive {try? await Task.sleep(nanoseconds:100_000_000)}
            if !app.isActive {try? await removeFixture(root)}
            throw error
        }
        try await removeFixture(root)
        print("PASS fingerprint window scheme language locale timezone geolocation popup")
        print("PASS encrypted.profile.migration history")
        print("PASS chrome.live=\(count) cookies storage auth.http auth.socks5 clash.auto clash.manual dedicated=\(count>=6 ? 2:0) reopen=\(min(count,6))")
    }
    // Keep the AppKit event loop running through the panel click and the
    // asynchronous close of all three fixture windows.
    @MainActor
    private static func runVisibleSync() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        DispatchQueue.main.async {
            Task { @MainActor in
                await execute()
                exit(EXIT_SUCCESS)
            }
        }
        application.run()
        print("FAIL chrome sync.eventloop")
        exit(EXIT_FAILURE)
    }

    @MainActor
    static func main() async {
        if CommandLine.arguments.contains("--sync") && CommandLine.arguments.contains("--window") {
            runVisibleSync()
        } else {
            await execute()
        }
    }
    private static func execute() async {
        do {try await run()} catch let e as Notice {
            print("FAIL chrome",e.message.allSatisfy{$0.isASCII} ? e.message : "setup")
            exit(1)
        } catch {print("FAIL chrome general");exit(1)}
    }
}
