import Foundation
import Darwin

struct IsolationRow: Encodable {
    let id: UUID
    let state: String
    let reason: String
}

// Only inspect managed paths and configuration keys. No browsing records or account data
// are read for the audit. Chrome itself creates Singleton* links on macOS.
enum Isolation {
    static func downloads(_ profile: URL) -> URL {
        profile.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Downloads",isDirectory:true)
            .appendingPathComponent(profile.lastPathComponent,isDirectory:true)
    }
    static func cache(_ profile: URL) -> URL {
        profile.appendingPathComponent("BrowserCache",isDirectory:true)
    }
    static func flags(_ profile: URL) -> [String] {
        ["--profile-directory=Default", "--disk-cache-dir=\(cache(profile).path)", "--disable-sync"]
    }
    static func lockPID(_ profile: URL) -> pid_t? {
        let lock=profile.appendingPathComponent("SingletonLock")
        guard let value=try? FileManager.default.destinationOfSymbolicLink(atPath:lock.path),
              let suffix=value.split(separator:"-").last,let pid=Int32(suffix),pid>1 else {return nil}
        return (kill(pid,0)==0 || errno==EPERM) ? pid:nil
    }
    @discardableResult
    private static func inspect(_ path:URL, file:Bool=false) throws -> stat? {
        var info=stat()
        guard lstat(path.path,&info)==0 else {
            if errno==ENOENT {return nil}
            throw Notice("无法检查环境目录权限，已阻止启动。")
        }
        guard info.st_uid==getuid(), (info.st_mode & S_IFMT)==(file ? S_IFREG:S_IFDIR),
              !file || info.st_nlink==1 else {
            throw Notice("发现链接、共享文件或异常目录所有者，请检查环境数据路径。")
        }
        return info
    }

    static func validate(_ profile:URL) throws {
        guard UUID(uuidString:profile.lastPathComponent) != nil,
              profile.deletingLastPathComponent().lastPathComponent=="Profiles" else {
            throw Notice("浏览器目录不属于独立环境。")
        }
        let parent=profile.deletingLastPathComponent()
        try inspect(parent.deletingLastPathComponent())
        try inspect(parent)
        let download=downloads(profile)
        try inspect(download.deletingLastPathComponent())
        try inspect(download)
        guard try inspect(profile) != nil else {return}
        try inspect(profile.appendingPathComponent("Last Version"), file:true)
        for folder in ["Default","BrowserCache","Default/Network","Default/Cache","Default/Code Cache",
                       "Default/Local Storage","Default/Local Storage/leveldb","Default/Session Storage",
                       "Default/IndexedDB","Default/Extensions","Default/Local Extension Settings",
                       "Default/Extension State","Default/Service Worker","Default/Service Worker/CacheStorage",
                       "Default/Service Worker/Database","Default/WebStorage","Default/Sessions","Default/Storage"] {
            try inspect(profile.appendingPathComponent(folder))
        }
        for relative in ["Local State","Start.html","Default/Preferences","Default/Secure Preferences",
                         "Default/Cookies","Default/Network/Cookies","Default/History","Default/Web Data",
                         "Default/Login Data","Default/Login Data For Account","Default/Bookmarks",
                         "Default/Local Storage/leveldb/CURRENT","Default/Session Storage/CURRENT"] {
            try inspect(profile.appendingPathComponent(relative), file:true)
        }
    }

    private static func createDirectory(_ url:URL) throws {
        let fm=FileManager.default
        try fm.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard try inspect(url) != nil else {throw Notice("无法建立独立目录。")}
    }

    static func openDownloads(_ profile:URL) throws -> URL {
        try validate(profile)
        let folder=downloads(profile)
        try createDirectory(folder.deletingLastPathComponent())
        try createDirectory(folder)
        return folder
    }

    static func preferences(_ profile:URL) throws -> [String:Any] {
        let file=profile.appendingPathComponent("Default/Preferences")
        guard let details=try inspect(file,file:true) else {return [:]}
        guard details.st_size>0,details.st_size<64*1024*1024,
              let bytes=try? Data(contentsOf:file),
              let values=try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] else {
            throw Notice("无法安全读取 Chrome 偏好设置，已保留原文件并阻止启动。")
        }
        return values
    }
    static func configured(_ profile:URL) throws -> Bool {
        guard try inspect(cache(profile)) != nil, try inspect(downloads(profile)) != nil else {return false}
        let prefs=try preferences(profile)
        let path=downloads(profile).path
        return ["download","savefile"].allSatisfy { (prefs[$0] as? [String:Any])?["default_directory"] as? String == path }
    }

    // Only patch preference keys while this exact profile is offline. Leave downloads and
    // other existing browser data in place. A user may still choose another Save As path.
    static func prepare(_ profile:URL, region: ProxyRegion? = nil) throws {
        try validate(profile)
        guard lockPID(profile)==nil else {throw Notice("此环境已由 Chrome 占用，请先关闭对应实例。")}
        try createDirectory(profile.deletingLastPathComponent())
        try createDirectory(profile)
        let dir=profile.appendingPathComponent("Default",isDirectory:true)
        try createDirectory(dir)
        try createDirectory(cache(profile))
        let dest=try openDownloads(profile).path
        var values=try preferences(profile)
        var changed=false
        if let region = region {
            try region.validate()
            guard values["intl"] == nil || values["intl"] is [String:Any] else {
                throw Notice("现有语言设置格式异常，已保留原文件并阻止启动。")
            }
            var intl = values["intl"] as? [String:Any] ?? [:]
            for key in ["accept_languages", "selected_languages"] where intl[key] as? String != region.languages {
                intl[key] = region.languages
                changed = true
            }
            values["intl"] = intl
        }
        for key in ["download","savefile"] {
            guard values[key]==nil || values[key] is [String:Any] else {
                throw Notice("现有下载设置格式异常，已保留原文件并阻止启动。")
            }
            var options=values[key] as? [String:Any] ?? [:]
            if options["default_directory"] as? String != dest {
                options["default_directory"]=dest
                values[key]=options
                changed=true
            }
        }
        if changed {
            let bytes=try JSONSerialization.data(withJSONObject:values,options:[.withoutEscapingSlashes])
            let file=dir.appendingPathComponent("Preferences")
            guard lockPID(profile)==nil else {throw Notice("已有 Chrome 实例正在使用该环境。")}
            try bytes.write(to:file,options:.atomic)
            _=chmod(file.path,0o600)
        }
        try validate(profile)
        guard try configured(profile) else {throw Notice("下载目录隔离未生效，已阻止启动。")}
    }

    static func audit(_ row:Environment, _ profile:URL, process:Process?, phase:String?) -> IsolationRow {
        func result(_ state:String,_ reason:String)->IsolationRow {
            IsolationRow(id:row.id,state:state,reason:reason)
        }
        do {
            try validate(profile)
            let lock=lockPID(profile)
            if phase=="starting" || phase=="stopping" {return result("pending","进程状态正在变化，请稍后重新检查。")}
            if let process=process {
                guard process.isRunning,lock==process.processIdentifier else {
                    return result("warning","无法核对 Chrome 进程与目录锁，若刚启动请稍后复检。")
                }
                let expected=flags(profile)+["--user-data-dir=\(profile.path)"]
                let args=process.arguments ?? []
                guard expected.allSatisfy(args.contains),
                      args.filter({$0.hasPrefix("--user-data-dir=")}).count==1,
                      args.filter({$0.hasPrefix("--disk-cache-dir=")}).count==1 else {
                    return result("warning","当前进程未使用全部隔离参数，请关闭后重开。")
                }
                guard try configured(profile) else {
                    return result("warning","当前下载或缓存设置与预期不符，请关闭后重开。")
                }
                return result("live","已核对独立进程、目录锁、缓存和默认下载位置。")
            }
            guard lock==nil else {return result("warning","有其他 Chrome 实例正在使用该目录，已阻止重复启动。")}
            if try inspect(profile)==nil {return result("new","已分配唯一目录，首次启动时创建。")}
            if try !configured(profile) {return result("pending","下次启动时将设置独立缓存和下载位置。")}
            return result("ready","目录检查通过，当前未运行。")
        } catch {
            return result("warning",(error as? Notice)?.message ?? "无法完成目录检查，请检查本机权限。")
        }
    }
}
