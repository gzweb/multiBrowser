import Foundation
import CryptoKit
import Darwin

struct EngineRelease: Encodable, Equatable {
    let channel: String
    let version: String
    var key: String { "testing@" + version }
    static var platform: String {
        #if arch(arm64)
        return "mac-arm64"
        #else
        return "mac-x64"
        #endif
    }
    var url: URL? {
        guard EngineVersion(version) != nil else { return nil }
        let platform = Self.platform
        return URL(string:"https://storage.googleapis.com/chrome-for-testing-public/\(version)/\(platform)/chrome-\(platform).zip")
    }
    static func parse(_ data: Data, milestones: Data? = nil) throws -> [Self] {
        struct Item: Decodable { let version: String }
        struct Channels: Decodable { let channels: [String:Item] }
        struct History: Decodable { let milestones: [String:Item] }
        guard data.count <= 1_000_000, let feed = try? JSONDecoder().decode(Channels.self,from:data) else {
            throw Notice("无法读取官方版本清单。")
        }
        var result = [Self](), seen = Set<String>()
        for channel in ["Stable","Beta","Dev","Canary"] {
            if let text = feed.channels[channel]?.version, EngineVersion(text) != nil, seen.insert(text).inserted {
                result.append(Self(channel:channel,version:text))
            }
        }
        guard let stable = result.first, stable.channel == "Stable", let current = EngineVersion(stable.version) else {
            throw Notice("官方清单中没有可用的稳定版。")
        }
        if let bytes = milestones, bytes.count <= 1_000_000,
           let history = try? JSONDecoder().decode(History.self,from:bytes) {
            let older = history.milestones.values.compactMap { EngineVersion($0.version) }.filter { $0.major < current.major }
            for value in older.sorted(by:>).prefix(8) where seen.insert(value.string).inserted {
                result.append(Self(channel:"历史版本",version:value.string))
            }
        }
        return result
    }
}

/// These two endpoints are fixed in native code. The web view cannot supply
/// a URL, an executable path, flags or a signing requirement.
private final class OfficialSource: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 900
        return URLSession(configuration:config,delegate:OfficialSource(),delegateQueue:nil)
    }
}

enum EngineInstaller {
    private static let fm = FileManager.default
    static func releases() async throws -> [EngineRelease] {
        let session = OfficialSource.session()
        defer { session.invalidateAndCancel() }
        @Sendable func feed(_ file: String) async throws -> Data {
            let url = URL(string:"https://googlechromelabs.github.io/chrome-for-testing/" + file + ".json")!
            let (data,response) = try await session.data(from:url)
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200 else { throw Notice("版本查询失败。") }
            return data
        }
        do {
            async let history = try? feed("latest-versions-per-milestone")
            let data = try await feed("last-known-good-versions")
            return try await EngineRelease.parse(data,milestones:history)
        } catch { throw Notice("无法获取官方清单，请检查网络。仍可使用已安装的内核。") }
    }
    private static func staging(_ root: URL) throws -> URL {
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let attrs = try fm.attributesOfItem(atPath:root.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw Notice("内核目录不安全。") }
        let workspace = root.appendingPathComponent(".stage-\(UUID().uuidString)",isDirectory:true)
        try fm.createDirectory(at:workspace,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        return workspace
    }
    private static func destination(_ root: URL, key: String) throws -> URL {
        guard EnginePolicy.parse(key) != nil else { throw Notice("内核名称无效。") }
        let target = root.appendingPathComponent(key,isDirectory:true)
        guard !fm.fileExists(atPath:target.path), !EngineBuild.isLink(target) else { throw Notice("内核库中已有此版本。") }
        return target
    }
    static func copy(_ source: URL, into directory: URL) throws -> String {
        let build = try EngineBuild.inspect(source,managed:false)
        guard build.family != .testing else { throw Notice("请使用官方版本清单安装 Chrome for Testing，以核验下载来源。") }
        try build.verify()
        let workspace = try staging(directory)
        defer { try? fm.removeItem(at:workspace) }
        let target = try destination(directory,key:build.key)
        let copy = workspace.appendingPathComponent(build.family.appName + ".app",isDirectory:true)
        try fm.copyItem(at:source,to:copy)
        let installed = try EngineBuild.inspect(copy,managed:true)
        guard installed.key == build.key else { throw Notice("复制期间版本发生变化。") }
        try installed.verify()
        try fm.moveItem(at:workspace,to:target)
        return build.key
    }

    /// Chrome for Testing on macOS can be ad-hoc signed. Its trust source is the
    /// fixed HTTPS release endpoint. This tree digest detects later local changes;
    /// it is not a substitute for a vendor signature.
    private static func digest(_ root: URL) throws -> Data {
        let invalid = Notice("测试内核文件异常，未启动。")
        var hash = SHA256()
        let prefix = root.resolvingSymlinksInPath().path + "/"
        func add(_ text: String) { hash.update(data:Data((text + "\0").utf8)) }
        func walk(_ directory: URL, _ relative: String) throws {
            for name in try fm.contentsOfDirectory(atPath:directory.path).sorted() {
                try Task.checkCancellation()
                let url = directory.appendingPathComponent(name)
                let path = relative + "/" + name
                var info = stat()
                guard lstat(url.path,&info) == 0 else { throw invalid }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    add("D"+path)
                    try walk(url,path)
                case S_IFREG:
                    add("F"+path)
                    add(String(info.st_size))
                    let fd = open(url.path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                    guard fd >= 0 else { throw invalid }
                    let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
                    defer { try? file.close() }
                    var total: Int64 = 0
                    while try autoreleasepool(invoking: { () throws -> Bool in
                        guard let chunk = try file.read(upToCount:1_048_576), !chunk.isEmpty else { return false }
                        total += Int64(chunk.count)
                        hash.update(data:chunk)
                        return true
                    }) {}
                    guard total == info.st_size else { throw invalid }
                case S_IFLNK:
                    let dest = try fm.destinationOfSymbolicLink(atPath:url.path)
                    guard !dest.hasPrefix("/"), url.resolvingSymlinksInPath().path.hasPrefix(prefix) else { throw invalid }
                    add("L"+path)
                    add(dest)
                default: throw invalid
                }
            }
        }
        try walk(root,"")
        return Data(hash.finalize())
    }
    static func verifyReceipt(_ build: EngineBuild) throws {
        let file = build.bundle.deletingLastPathComponent().appendingPathComponent("official.sha256")
        guard !EngineBuild.isLink(file), let expected = try? Data(contentsOf:file), expected.count == 32,
              try digest(build.bundle) == expected else { throw Notice("测试内核与安装时的摘要不符，请重新下载。") }
    }
    static func download(_ release: EngineRelease, into directory: URL,
                         progress: @MainActor @escaping (Int64,Int64) -> Void) async throws -> String {
        guard let url = release.url else { throw Notice("无效的下载版本。") }
        let target = try destination(directory,key:release.key)
        let workspace = try staging(directory)
        defer { try? fm.removeItem(at:workspace) }
        let session = OfficialSource.session()
        defer { session.invalidateAndCancel() }
        let observer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds:500_000_000) } catch { return }
                if let transfer = await session.allTasks.first, !Task.isCancelled {
                    if transfer.countOfBytesReceived > 500_000_000 { transfer.cancel(); return }
                    await progress(transfer.countOfBytesReceived,transfer.countOfBytesExpectedToReceive)
                }
            }
        }
        defer { observer.cancel() }
        let (zip,response): (URL,URLResponse)
        do { (zip,response) = try await session.download(from:url) }
        catch {
            try Task.checkCancellation()
            throw Notice("无法下载官方内核。请检查网络和磁盘空间后重试。")
        }
        observer.cancel()
        defer { try? fm.removeItem(at:zip) }
        try Task.checkCancellation()
        await progress(-1,-1)
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              let bytes = try zip.resourceValues(forKeys:[.fileSizeKey]).fileSize,
              (1...500_000_000).contains(bytes), response.expectedContentLength < 0 || response.expectedContentLength == bytes else {
            throw Notice("下载未完成或文件异常，内核未安装。")
        }
        let platform = EngineRelease.platform
        let extracted = workspace.appendingPathComponent("chrome-" + platform,isDirectory:true)
        try EngineBuild.run("/usr/bin/ditto",["-x","-k",zip.path,workspace.path],failure:"无法解开内核包，请检查磁盘空间。")
        try Task.checkCancellation()
        let appName = EngineFamily.testing.appName + ".app"
        let bundle = extracted.appendingPathComponent(appName,isDirectory:true)
        guard !EngineBuild.isLink(extracted), !EngineBuild.isLink(bundle) else { throw Notice("安装包结构无效。") }
        let build = try EngineBuild.inspect(bundle,managed:true)
        guard build.key == release.key else { throw Notice("安装包与所选版本不符。") }
        let ready = workspace.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:ready,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        try fm.moveItem(at:bundle,to:ready.appendingPathComponent(appName))
        let installed = try EngineBuild.inspect(ready.appendingPathComponent(appName),managed:true)
        let hash = try digest(installed.bundle)
        try hash.write(to:ready.appendingPathComponent("official.sha256"),options:.withoutOverwriting)
        try installed.verify()
        try Task.checkCancellation()
        try fm.moveItem(at:ready,to:target)
        return installed.key
    }
}
