import Foundation

private final class FakeVault: Vault {
    var secrets = [UUID: Credentials]()
    var allowance = 200
    func save(_ secret: Credentials, as key: UUID) throws {
        guard allowance > 0 else { throw Notice("denied") }
        secrets[key] = secret
        allowance -= 1
    }
    func get(_ key: UUID) throws -> Credentials {
        guard let secret = secrets[key] else { throw Notice("missing") }
        return secret
    }
    func remove(_ key: UUID) throws { secrets[key] = nil }
}

private func require(_ result: Bool, _ label: String) {
    if !result { print("FAIL",label); exit(1) }
}
private func shouldFail(_ action: () throws -> Void, _ label: String) {
    do { try action(); require(false,label) } catch { }
}

@main
struct CoreTests {
    @MainActor
    static func run() async throws {
        let root = URL(fileURLWithPath:"work",isDirectory:true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let vault = FakeVault()
        let sample = Detection(port:7897,source:"fixture")
        let tokyo = try ProxyRegion(country: "JP", timeZone: "Asia/Tokyo", latitude: 35.68, longitude: 139.69)
        let paris = try ProxyRegion(country: "FR", timeZone: "Europe/Paris", latitude: 48.86, longitude: 2.35)
        require(tokyo.languages == "ja-JP,ja" && tokyo.latitude == 35.7 && paris.language == "fr-FR", "locale")
        let catalogURL = root.appendingPathComponent("environments.json")
        var initial: [BrowserFingerprint] = []
        let names = (1...100).map { Draft(name:"fixture\($0)",group:"example",kind:.clash,host:"",port:0,auth:"none") }
        do {
            let first = try Catalog(directory: root, vault:vault)
            try first.save(names)
            initial = first.items.compactMap(\.fingerprint)
            require(Set(initial.map(\.id)).count == 100, "fingerprints.distinct")
            try first.storeRegion(tokyo, for: first.items[0])
            try first.storeRegion(paris, for: first.items[1])
            require(first.items[0].region == tokyo && first.items[1].region == paris, "region.independent")
            shouldFail({ try first.save([names[0]]) },"duplicate")
            shouldFail({ _ = try Catalog(directory:root,vault:vault) },"lock")
            let fake = root.appendingPathComponent("sample.yml")
            try Data("not_mixed: 1234\n  mixed-port: 6543\nmixed-port: 8787 # ok\n".utf8).write(to:fake)
            require(Detection.scalar(fake,key:"mixed-port")==8787,"port.parser")
        }
        // A mixed catalog is upgraded once without touching existing profiles.
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [[String:Any]]
        legacy[99].removeValue(forKey: "fingerprint")
        legacy[99].removeValue(forKey: "record")
        try JSONSerialization.data(withJSONObject: legacy).write(to: catalogURL)
        do {
            let migrated = try Catalog(directory: root, vault: vault)
            let loaded = migrated.items.compactMap(\.fingerprint)
            require(loaded.count == 100 && loaded.dropLast() == initial.dropLast(), "fingerprint.migration")
            require(migrated.items[99].record?.createdAt == nil && migrated.items[99].record?.version == 1,"record.legacy")
            initial = loaded
        }
        let catalog = try Catalog(directory:root, vault:vault)
        require(catalog.items.count==100,"persist")
        require(catalog.items.compactMap(\.fingerprint) == initial && catalog.items[0].region == tokyo, "fingerprint.persist")
        require(Set(catalog.items.map { catalog.profile($0.id) }).count==100,"directories")
        require(try catalog.items[0].endpoint(detection:sample).port==7897,"auto")
        var p = names[0]
        p.id = catalog.items[0].id
        p.group = "new group"
        try catalog.save([p])
        require(catalog.items[0].fingerprint == initial[0] && catalog.items[0].region == tokyo, "edit.stable")
        p.port = 8111
        try catalog.save([p])
        require(catalog.items[0].fingerprint == initial[0] && catalog.items[0].region == nil, "route.invalidates")
        require(try catalog.items[0].endpoint(detection:sample).port==8111,"manual")
        var withAuth = Draft(name:"one",group:"",kind:.socks5,host:"proxy.example",port:1080,
                             auth:"replace", username:"synthetic-only", password:"test-data-unique")
        var other = withAuth
        other.name="two"
        vault.allowance=1
        shouldFail({try catalog.save([withAuth,other])},"rollback")
        require(vault.secrets.isEmpty && catalog.items.count==100,"atomic")
        vault.allowance=2
        try catalog.save([withAuth])
        let new = catalog.items.last!
        let json = try String(contentsOf:root.appendingPathComponent("environments.json"),encoding:.utf8)
        require(!json.contains("synthetic-only") && !json.contains("test-data-unique"),"disk.secret")
        withAuth.id=new.id
        withAuth.auth="keep"
        withAuth.username=nil
        withAuth.password=nil
        try catalog.storeRegion(paris, for: new)
        withAuth.name="new"
        try catalog.save([withAuth])
        require(catalog.items.last?.fingerprint == new.fingerprint && catalog.items.last?.region == paris, "auth.keep")
        var removed = withAuth
        withAuth.host="other.example"
        shouldFail({try catalog.save([withAuth])},"host.credentials")
        removed.auth = "none"
        try catalog.save([removed])
        require(catalog.items.last?.region == nil && catalog.items.last?.fingerprint == new.fingerprint, "auth.change")
        shouldFail({ try catalog.storeRegion(tokyo, for: new) }, "stale.region")
        removed.auth = "replace"
        removed.username = "fixture"
        removed.password = "fixture"
        try catalog.save([removed])
        require(vault.secrets.count == 1, "auth.replace")
        try catalog.delete(new.id)
        require(vault.secrets.isEmpty,"delete.credentials")
        for bad in ["http://example.com","example.com,direct://","localhost:8888","a b","a/b","", "127.1.1.999"] {
            require(!Environment.validHost(bad),"proxy.input")
        }
        let args=Browser.arguments(directory:root,proxy:try new.endpoint(detection:sample))
        require(args.contains("--proxy-server=socks5://proxy.example:1080") &&
                !args.joined().contains("direct://") && !args.joined().contains("test-data-unique"),"flags")
        print("PASS catalog profiles=100 ids=100 persist lock validation rollback auth.redaction auto.port manual.port")
        let isolated = catalog.profile(catalog.items[80].id)
        let secondary = catalog.profile(catalog.items[81].id)
        let fm = FileManager.default
        try Isolation.prepare(isolated)
        let prefFile = isolated.appendingPathComponent("Default/Preferences")
        try Data("{\"other\": true,\"download\":{\"prompt_for_download\":true}}".utf8).write(to:prefFile)
        try Isolation.prepare(isolated, region: tokyo)
        let prefs = try Isolation.preferences(isolated)
        require((prefs["intl"] as? [String:Any])?["accept_languages"] as? String == "ja-JP,ja", "language.preferences")
        require(prefs["other"] as? Bool==true && (prefs["download"] as? [String:Any])?["prompt_for_download"] as? Bool==true,"keep.preferences")
        try fm.createSymbolicLink(at:secondary,withDestinationURL:isolated)
        shouldFail({try Isolation.prepare(secondary)},"profile.link")
        try fm.removeItem(at:secondary)
        try Isolation.prepare(secondary)
        let linked = secondary.appendingPathComponent("Default/IndexedDB")
        try fm.createSymbolicLink(at:linked,withDestinationURL:isolated)
        shouldFail({try Isolation.prepare(secondary)},"storage.link")
        try fm.removeItem(at:linked)
        let shared = secondary.appendingPathComponent("Default/Cookies")
        try fm.linkItem(at:prefFile,to:shared)
        shouldFail({try Isolation.prepare(secondary)},"cookies.hardlink")
        try fm.removeItem(at:shared)
        let lockfile=secondary.appendingPathComponent("SingletonLock")
        try fm.createSymbolicLink(atPath:lockfile.path,withDestinationPath:"sample-\(getpid())")
        shouldFail({try Isolation.prepare(secondary)},"profile.busy")
        try fm.removeItem(at:lockfile)
        let broken = secondary.appendingPathComponent("Default/Preferences")
        try Data("{".utf8).write(to:broken,options:.atomic)
        shouldFail({try Isolation.prepare(secondary)},"bad.prefs")
        require(try Data(contentsOf:broken)==Data("{".utf8),"corrupt.unchanged")
        print("PASS symlink hardlink lock original.preferences preserved.corrupt")
        var launchDirs = Set<URL>()
        var online = false
        let app = Controller(catalog:catalog,chrome:{URL(fileURLWithPath:"/bin/sleep")},detect:{sample},
                             options:{ dir,_ in launchDirs.insert(dir);return ["15"] },
                             lookup:{ endpoint in
                                 guard online else { throw Notice("offline") }
                                 return endpoint.port == 8111 ? paris : tokyo
                             }, connect: { _ in })
        let ids = catalog.items.prefix(10).map(\.id)
        let extra = catalog.items[10].id
        do {try await app.start(ids+[extra]);require(false,"preflight")} catch {}
        require(!app.isActive,"batch.rejected")
        do { try await app.start([ids[0]]); require(false,"no.region") } catch {}
        require(!app.isActive && launchDirs.isEmpty, "no.host.fallback")
        online = true
        try await app.start(ids)
        require(catalog.items[0].region == paris && catalog.items[1].region == tokyo, "match.on.launch")
        require(Set(catalog.items.map { Isolation.downloads(catalog.profile($0.id)) }).count==100,"downloads.unique")
        require(Set(catalog.items.map { Isolation.cache(catalog.profile($0.id)) }).count==100,"caches.unique")
        require(launchDirs.count==10 && app.snapshot().profiles.filter{$0.state=="running"}.count==10,"ten")
        shouldFail({try app.delete(ids[0])},"live.delete")
        shouldFail({try app.save([p])},"live.edit")
        do {try await app.start([extra]);require(false,"limit")} catch {}
        app.stop(ids)
        for _ in 0..<60 where app.isActive { try await Task.sleep(nanoseconds:50_000_000) }
        require(!app.isActive,"stop")
        online = false
        try await app.start([ids[0]])
        require(app.snapshot().profiles[0].usingCachedRegion && catalog.items[0].region == paris &&
                catalog.items.compactMap(\.fingerprint) == initial, "cache.stable")
        require(launchDirs.count==10,"reopen")
        app.shutdown()
        for _ in 0..<60 where app.isActive { try await Task.sleep(nanoseconds:50_000_000) }
        require(!app.isActive,"shutdown")
        p.strictProxy = true
        try catalog.save([p])
        require(catalog.items[0].strictProxy == true && catalog.items[0].region == paris, "strict.persist")
        var available = true
        var live: ProxyRegion?
        var alerts = 0
        let guarded = Controller(catalog:catalog, chrome:{URL(fileURLWithPath:"/bin/sleep")}, detect:{sample},
            options:{_,_ in ["20"]}, lookup:{ _ in
                guard let result = live else { throw Notice("offline") }
                return result
            }, connect:{ _ in
                if !available { throw Notice("disconnect") }
            }, monitorInterval: 100_000_000)
        guarded.proxyAlert = { alerts += 1 }
        let id = ids[0]
        do { try await guarded.start([id]); require(false,"strict.no.stale") } catch {}
        require(!guarded.isActive, "strict.no.browser")
        live = paris
        available = false
        do { try await guarded.start([id]); require(false,"start.no.proxy") } catch {}
        require(!guarded.isActive,"preflight.no.browser")
        available = true
        try await guarded.start([id])
        live = tokyo
        do { try await guarded.inspectFingerprint(id); require(false,"region.changed") } catch {}
        require(guarded.snapshot().profiles[0].health?.paused == true && alerts == 1 &&
                guarded.isActive && catalog.items[0].region == paris, "drift.pause")
        do { try await guarded.inspectFingerprint(id,resume:true); require(false,"region.still.changed") } catch {}
        require(guarded.snapshot().profiles[0].health?.paused == true && alerts == 1, "drift.no.restore")
        live = paris
        try await guarded.inspectFingerprint(id,resume:true)
        require(guarded.snapshot().profiles[0].health?.paused == false, "region.resume")
        live = nil
        do { try await guarded.inspectFingerprint(id); require(false,"strict.runtime") } catch {}
        require(guarded.snapshot().profiles[0].health?.paused == true && alerts == 2,"strict.pause")
        live = paris
        try await guarded.inspectFingerprint(id,resume:true)
        available = false
        for _ in 0..<25 where guarded.snapshot().profiles[0].health?.paused != true {
            try await Task.sleep(nanoseconds:50_000_000)
        }
        require(guarded.snapshot().profiles[0].health?.paused == true && alerts == 3, "monitor.pause")
        available = true
        try await Task.sleep(nanoseconds: 260_000_000)
        require(guarded.snapshot().profiles[0].health?.paused == true, "monitor.no.auto.resume")
        try await guarded.inspectFingerprint(id,resume:true)
        require(guarded.snapshot().profiles[0].health?.paused == false, "monitor.resume")
        guarded.shutdown()
        for _ in 0..<60 where guarded.isActive { try await Task.sleep(nanoseconds:50_000_000) }
        require(!guarded.isActive, "monitor.stopped")
        let nearby = try ProxyRegion(country:"FR",timeZone:"Europe/Paris",latitude:48.7,longitude:2.4)
        let far = try ProxyRegion(country:"FR",timeZone:"Europe/Paris",latitude:45.8,longitude:4.8)
        require(paris.agrees(with:nearby) && !paris.agrees(with:far), "city.threshold")
        print("PASS protection strict preflight drift cache periodic pause explicit.resume shutdown")
        print("PASS simulated.processes=10 limit=10 live.guard shutdown reopen")
        print("PASS fingerprint generation migration persistence invalidation region language cache")
        try await upgrades(root.appendingPathComponent("upgrade"))
        try await testEngines(root.appendingPathComponent("engines"))
        try await testWindowManagement(root:root.appendingPathComponent("window-test"),vault:FakeVault())
    }
    @MainActor
    static func testEngines(_ root:URL) async throws {
        let old = EngineVersion("120.0.9.99")!, newer = EngineVersion("120.0.10.1")!
        require(old < newer && old.major == 120, "engine.numeric")
        for invalid in ["","12.1","0120.0.1.3","120..1.0","1.2.3.4/..","1.2.3.4\n","1.2.3.-1","0.1.2.3"] {
            require(EngineVersion(invalid) == nil,"engine.version.input")
        }
        for invalid in ["../../bad","random@120.0.0.1","stable@1.0","stable@0.0.0.0","stable@@1.2.3.4"] {
            shouldFail({try EnginePolicy.validate(invalid)},"engine.selection.input")
        }
        let fixture = Data(#"{"channels":{"Stable":{"version":"123.0.0.1"},"Beta":{"version":"124.0.0.1"},"Canary":{"version":"../invalid"}}}"#.utf8)
        let history = Data(#"{"milestones":{"121":{"version":"121.0.0.2"},"122":{"version":"122.0.0.3"},"123":{"version":"123.0.0.2"}}}"#.utf8)
        let releases = try EngineRelease.parse(fixture,milestones:history)
        require(releases.map(\.version)==["123.0.0.1","124.0.0.1","122.0.0.3","121.0.0.2"],"engine.release.feed")
        require(releases.allSatisfy { $0.url?.host == "storage.googleapis.com" && $0.url?.scheme == "https" },"engine.https")
        let key = EngineFamily.testing.key(newer)
        let draft = Draft(name:"Engine test",group:"",kind:.clash,host:"",port:0,auth:"none",
                          options:ProfileOptions(engine:key))
        let vault = FakeVault()
        do {
            let catalog = try Catalog(directory:root,vault:vault)
            try catalog.save([draft])
            let row = catalog.items[0]
            var edit = draft
            edit.id = row.id
            edit.name = "Edited"
            edit.options = nil
            try catalog.save([edit])
            require(catalog.items[0].engine == key && catalog.items[0].fingerprint == row.fingerprint,"engine.edit.keeps.pin")
            try catalog.template(id:nil,name:"Pinned",options:ProfileOptions(engine:key))
            try catalog.noteEngine(row.id,key:key)
            shouldFail({ try catalog.noteEngine(row.id,key:EngineFamily.testing.key(old)) },"engine.no.rollback")
        }
        let catalog = try Catalog(directory:root,vault:vault)
        let row = catalog.items[0]
        require(row.lastEngine==key && row.engine==key && catalog.templates[0].options.engine==key,"engine.persist")
        let library = EngineLibrary(root:root,systemRoots:[])
        require(library.resolve(key)==nil && library.state(row).problem != nil,"engine.no.silent.fallback")
        var contacted = false
        let controller = Controller(catalog:catalog,detect:{Detection(port:0,source:"fixture")},connect:{_ in contacted=true})
        try controller.configure([row.id],options:ProfileOptions(engine:"testing@999999.0.0.1"),group:nil)
        do { try await controller.start([row.id]); require(false,"engine.absent") } catch {}
        require(!controller.isActive && !contacted && !FileManager.default.fileExists(atPath:catalog.profile(row.id).path),"engine.preflight")
        try controller.configure([row.id],options:ProfileOptions(engine:"default"),group:nil)
        require(catalog.items[0].engine==nil && catalog.items[0].lastEngine==key,"engine.unlock")
        let folder = catalog.profile(row.id)
        try Isolation.prepare(folder)
        let marker = folder.appendingPathComponent("Last Version")
        try Data("120.0.8.0".utf8).write(to:marker)
        require(try EnginePolicy.floor(row,folder:folder)==newer,"engine.floor.catalog")
        try Data("999999.0.0.2\n".utf8).write(to:marker)
        let floor = try EnginePolicy.floor(row,folder:folder)
        require(floor?.major==999999,"engine.floor.disk")
        shouldFail({ try EnginePolicy.check(newer,floor:floor) },"engine.refuse.downgrade")
        do { try await controller.start([row.id]);require(false,"engine.rollback") } catch {}
        require(!controller.isActive && !contacted,"engine.rollback.before.network")
        let states = await controller.inspectEngines()
        require(states.first?.state=="blocked","engine.audit.blocked")
        try Data("invalid".utf8).write(to:marker)
        shouldFail({ _ = try EnginePolicy.floor(row,folder:folder) },"engine.marker.invalid")
        try FileManager.default.removeItem(at:marker)
        try FileManager.default.createSymbolicLink(at:marker,withDestinationURL:folder.appendingPathComponent("Default/Preferences"))
        shouldFail({ _ = try EnginePolicy.floor(row,folder:folder) },"engine.marker.link")
        print("PASS engine.numeric catalog pin history batch template no.fallback rollback marker isolation")
    }
    @MainActor
    static func upgrades(_ root:URL) async throws {
        let vault = FakeVault()
        let custom = ProfileOptions(width:1190,height:800,scheme:.dark,preset:.taiwan,
                                     blocked:[.camera,.microphone],strictProxy:true,engine:"testing@125.0.1.2")
        do {
            let initial = try Catalog(directory:root,vault:vault)
            try initial.template(id:nil,name:"Template",options:custom)
            shouldFail({try initial.template(id:nil,name:"Template",options:custom)},"template.unique")
            try initial.save([Draft(name:"SampleOne",group:"",kind:.clash,host:"",port:0,auth:"none"),
                              Draft(name:"SampleTwo",group:"",kind:.http,host:"proxy.example",port:8080,auth:"replace",
                                    username:"fixture",password:UUID().uuidString)])
            let fp = initial.items.map { $0.fingerprint!.id }
            let ids = initial.items.map(\.id)
            try initial.configure(ids:ids,options:custom,group:"sample")
            require(initial.items.allSatisfy { $0.options == custom && $0.record?.version == 2 } &&
                    initial.items.map { $0.fingerprint!.id } == fp,"configure.identity")
            shouldFail({ try initial.configure(ids:ids,options:ProfileOptions(width:12,height:777),group:nil) },"invalid.dimensions")
            let before = initial.items
            shouldFail({ try initial.configure(ids:ids + [UUID()],options:.init(preset:.usa),group:"bad") },"batch.unknown")
            require(initial.items == before,"batch.atomic")
            let first = FingerprintRecord.Device(browser:"1",system:"macOS",screen:"display",hardware:"coarse",
                                                 language:"zh-TW",zone:"Asia/Taipei",scheme:"dark")
            let second = FingerprintRecord.Device(browser:"2",system:"macOS",screen:"display",hardware:"coarse",
                                                  language:"zh-TW",zone:"Asia/Taipei",scheme:"dark")
            require(try !initial.auditRecord(ids[0],device:first,review:false),"first.measure")
            require(try !initial.auditRecord(ids[0],device:first,review:false),"same.measure")
            require(try initial.auditRecord(ids[0],device:second,review:false),"changed.measure")
        }
        let catalog = try Catalog(directory:root,vault:vault)
        require(catalog.templates.first?.options == custom && catalog.items[0].record?.device?.browser == "2" &&
                catalog.items[0].record?.lastChecked != nil, "record.persist")
        print("PASS record migration baseline changes template atomic.batch privacy")
        let ids = catalog.items.map(\.id)
        let folder = catalog.profile(ids[0])
        try Isolation.prepare(folder)
        try catalog.noteEngine(ids[0],key:"testing@125.0.1.2")
        try Data("125.0.1.3".utf8).write(to:folder.appendingPathComponent("Last Version"))
        let fixture = Data(repeating:120,count:2_100_021)
        let path = "Default/fixture.bin"
        try fixture.write(to:folder.appendingPathComponent(path))
        let skip = "BrowserCache/skip.bin"
        try fixture.write(to:folder.appendingPathComponent(skip))
        let app = Controller(catalog:catalog, detect:{Detection(port:0,source:"fixture")})
        let usage = await app.resources(refresh:true)
        require((usage[0].disk ?? 0) > 0 && usage[0].cpu == nil,"disk.resources")
        let transfer=Transfer(app,secrets:vault)
        let password=UUID().uuidString
        let fm=FileManager.default
        try app.beginTransfer([ids[0]])
        shouldFail({try app.configure(ids,options:custom,group:nil)},"transfer.lock")
        app.finishTransfer()
        try await transfer.export(ids:ids,to:root,password:password)
        let files = try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil).filter { $0.pathExtension=="mbak" }
        require(files.count == 1,"encrypted.output")
        let archive=files[0]
        let raw = try Data(contentsOf:archive)
        for plain in ["SampleOne",path,"proxy.example",password] {
            require(raw.range(of:Data(plain.utf8)) == nil,"plaintext")
        }
        shouldFail({_ = try ProfileBackup.unpack(archive,into:root,password:UUID().uuidString)},"bad.password")
        let broken=root.appendingPathComponent("invalid.mbak")
        var corrupt=raw
        corrupt[corrupt.count/2] ^= 1
        try corrupt.write(to:broken)
        shouldFail({_ = try ProfileBackup.unpack(broken,into:root,password:password)},"tamper")
        try raw.dropLast(34).write(to:broken)
        shouldFail({_ = try ProfileBackup.unpack(broken,into:root,password:password)},"truncation")
        for bad in ["/absolute","Default/../file","Default//file","../Default","Default/Cache/file","Default/a\\b"] {
            require(!ProfileBackup.allowed(bad),"path.reject")
        }
        let unchanged = catalog.items
        try catalog.restore(ProfileBackup.unpack(archive,into:root,password:password))
        require(catalog.items.count==4 && Array(catalog.items.prefix(2))==unchanged,"restore.non.destructive")
        let restored=catalog.items[2]
        require(Set(catalog.items.map(\.number)).count == 4 && restored.number != unchanged[0].number,"restore.serial")
        let copy=catalog.profile(restored.id)
        require(restored.fingerprint?.id != unchanged.first?.fingerprint?.id && restored.options == custom,"restore.settings")
        require(try EnginePolicy.floor(restored,folder:copy)?.string=="125.0.1.3" && restored.lastEngine=="testing@125.0.1.2","engine.restore")
        require(try Data(contentsOf:copy.appendingPathComponent(path))==fixture,"restore.chunks")
        require(!fm.fileExists(atPath:copy.appendingPathComponent(skip).path),"restore.cache")
        require(catalog.items[3].credentialID==nil && catalog.items[3].needsAuthentication == true, "restore.auth")
        let other = try Catalog(directory:root.appendingPathComponent("other"),vault:FakeVault())
        try other.restore(ProfileBackup.unpack(archive,into:other.directory,password:password))
        require(other.items[0].fingerprint == unchanged.first?.fingerprint, "migration.id")
        require(other.items[0].number == unchanged.first?.number,"migration.serial")
        try Isolation.prepare(other.profile(other.items[0].id))
        require(try Isolation.configured(other.profile(other.items[0].id)),"migration.downloads")
        print("PASS backup encrypted large.file wrong.password tamper truncation traversal restore copies migration")
        try transfer.schedule(days:1,password:password)
        let due = transfer.status.next!
        let restoredPlan = Transfer(app,secrets:vault)
        require(restoredPlan.status.days==1, "plan.persist")
        await restoredPlan.runDue(now:due+1)
        require(restoredPlan.status.last == due+1 && restoredPlan.status.waiting==0 && restoredPlan.status.message==nil,"plan.export")
        try restoredPlan.schedule(days:0,password:nil)
        require(Transfer(app,secrets:vault).status.days==0 && vault.secrets.count==1,"plan.stop")
        print("PASS automatic.backup schedule persist key.cleanup")
    }
    static func main() async {
        do { try await run() } catch { print("FAIL unexpected"); exit(1) }
    }
}
