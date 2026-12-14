import Foundation
import Darwin

@main
struct Install {
    static func free(_ port:UInt16) -> Bool {
        let fd=socket(AF_INET,SOCK_STREAM,0)
        guard fd>=0 else { return false }
        defer {Darwin.close(fd)}
        var address=sockaddr_in()
        address.sin_len=UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family=sa_family_t(AF_INET)
        address.sin_port=port.bigEndian
        address.sin_addr.s_addr=inet_addr("127.0.0.1")
        return withUnsafePointer(to:&address){ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1){
                Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))==0
            }
        }
    }
    static func safeInstaller(_ template:String,_ body:String,_ settings:NodeSettings) throws -> String {
        guard body.utf8.count < 1024, !body.contains("multiBrowserSettings"),
              body.replacingOccurrences(of:"(?m)^\\s*//.*$",with:"",options:.regularExpression)
                .range(of:#"^\s*function\s+main\s*\(\s*config\s*(?:,\s*profileName\s*)?\)\s*\{\s*return\s+config\s*;?\s*\}\s*;?\s*$"#,options:.regularExpression) != nil,
              body.components(separatedBy:"return config").count==2,
              template.components(separatedBy:"__SETTINGS__").count==2 else {throw Notice("custom-script")}
        let conf=String(decoding:try JSONEncoder().encode(settings),as:UTF8.self)
        return body.replacingOccurrences(of:"return config",with:"return multiBrowserRoutes(config)") + "\n" +
          template.replacingOccurrences(of:"__SETTINGS__",with:conf)
    }
    static func choose(_ names:[String]) throws -> NodeSettings {
        guard !names.isEmpty, names.count <= 256 else { throw Notice("node-count") }
        for _ in 0..<256 {
            let setting = NodeSettings(multiplier:Int.random(in:101...15000),key:UUID().uuidString.replacingOccurrences(of:"-",with:""))
            let ports=Set(names.map{setting.map($0).0.port})
            if ports.count==names.count && ports.allSatisfy(free) {return setting}
        }
        throw Notice("no-ports")
    }
    static func run() async throws {
        let path=NodeDirectory.script
        let backup=path.deletingLastPathComponent().appendingPathComponent("Script.js.before-multibrowser")
        let fm=FileManager.default
        let mode=CommandLine.arguments.last
        if mode=="--restore" {
            guard (try? NodeSettings.current()) != nil, fm.fileExists(atPath:backup.path) else {throw Notice("rollback")}
            let old=try String(contentsOf:backup,encoding:.utf8)
            let template=try String(contentsOfFile:"Integration/Clash.js",encoding:.utf8)
            let reconstructed=try safeInstaller(template,old,NodeSettings.current())
            let current=try String(contentsOf:path,encoding:.utf8)
            let stripped:(String)->String = { $0.split(separator:"\n",omittingEmptySubsequences:false).filter{!$0.hasPrefix(NodeSettings.marker)}.joined(separator:"\n") }
            guard stripped(reconstructed)==stripped(current) else {throw Notice("custom-script")}
            try Data(old.utf8).write(to:path,options:.atomic)
            print("PASS restored")
            return
        }
        let nodes=try NodeDirectory.read()
        print("CHECK selectable=\(nodes.count)")
        guard !nodes.isEmpty else {throw Notice("no-nodes")}
        if mode=="--verify" {
            let config=try NodeSettings.current()
            var verified=0
            try await withThrowingTaskGroup(of:Bool.self){group in
                for name in nodes {
                    let (ep,c)=config.map(name)
                    group.addTask{
                        do {try await NodeSource.verify(ep,c);return true} catch {return false}
                    }
                }
                for try await ok in group {if ok {verified+=1}}
            }
            print("CHECK ready=\(verified)")
            guard verified==nodes.count else {throw Notice("reload-needed")}
            return
        }
        let old=try String(contentsOf:path,encoding:.utf8)
        let template=try String(contentsOfFile:"Integration/Clash.js",encoding:.utf8)
        let cfg=try choose(nodes)
        let merged=try safeInstaller(template,old,cfg)
        print("PASS original.default unique.ports loopback")
        guard mode=="--install" else {return}
        guard (try path.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])).isRegularFile==true,
              path.resolvingSymlinksInPath()==path.standardizedFileURL,
              old == (try String(contentsOf:path,encoding:.utf8)) else {throw Notice("changed")}
        if fm.fileExists(atPath:backup.path) {
            guard old == (try String(contentsOf:backup,encoding:.utf8)) else {throw Notice("previous-backup")}
        } else {
            try Data(old.utf8).write(to:backup,options:.withoutOverwriting)
            _=chmod(backup.path,0o600)
        }
        guard old == (try String(contentsOf:backup,encoding:.utf8)) else {throw Notice("backup")}
        try Data(merged.utf8).write(to:path,options:.atomic)
        guard chmod(path.path,0o600)==0, (try? NodeSettings.current())?.key == cfg.key else {
            try Data(old.utf8).write(to:path,options:.atomic)
            throw Notice("verify")
        }
        print("PASS installed backup.verified")
    }
    static func main() async {
        _ = umask(0o077)
        do {try await run()} catch let error as Notice {
            print("FAIL install", error.message.allSatisfy{$0.isASCII} ? error.message : "api-or-script")
            exit(1)
        } catch {print("FAIL install read-write");exit(1)}
    }
}
