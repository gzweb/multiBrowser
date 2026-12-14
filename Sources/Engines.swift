import Foundation
import Darwin

struct EngineBuild: Equatable {
    let family: EngineFamily
    let version: EngineVersion
    let bundle: URL
    let managed: Bool
    var key: String { family.key(version) }
    var executable: URL { bundle.appendingPathComponent("Contents/MacOS/" + family.appName) }
    var title: String { EnginePolicy.title(key) }

    static func inspect(_ url: URL, managed: Bool) throws -> Self {
        let fm = FileManager.default
        let failure = Notice("请选择完整的 Chrome 或 Chromium 应用包。")
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard url.pathExtension == "app", !isLink(url), !isLink(plist),
              let bytes = try? Data(contentsOf:plist), bytes.count < 4_000_000,
              let info = try? PropertyListSerialization.propertyList(from:bytes,format:nil) as? [String:Any],
              let name = info["CFBundleExecutable"] as? String,
              let family = EngineFamily.allCases.first(where: { $0.appName == name }),
              let identifier = info["CFBundleIdentifier"] as? String,
              family.identifiers.contains(identifier),
              let label = info["CFBundleShortVersionString"] as? String,
              let version = EngineVersion(label) else { throw failure }
        if let min = info["LSMinimumSystemVersion"] as? String {
            let parts = min.split(separator:".").compactMap { Int($0) } + [0,0,0]
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion:parts[0],minorVersion:parts[1],patchVersion:parts[2]))
                else { throw Notice("该内核要求更高的 macOS 版本。") }
        }
        let value = EngineBuild(family:family,version:version,bundle:url,managed:managed)
        let binary = value.executable
        guard fm.isExecutableFile(atPath:binary.path), !isLink(binary),
              binary.resolvingSymlinksInPath().path.hasPrefix(url.resolvingSymlinksInPath().path + "/") else { throw failure }
        return value
    }
    static func isLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == true
    }
    static func run(_ program: String,_ arguments: [String], failure: String) throws {
        let command = Process()
        command.executableURL = URL(fileURLWithPath:program)
        command.arguments = arguments
        command.standardOutput = FileHandle.nullDevice
        command.standardInput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        do { try command.run() } catch { throw Notice(failure) }
        command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw Notice(failure) }
    }

    func verify() throws {
        guard try Self.inspect(bundle,managed:managed) == self else { throw Notice("内核版本已变化，请刷新后重试。") }
        #if arch(arm64)
        let native = CPU_TYPE_ARM64
        #else
        let native = CPU_TYPE_X86_64
        #endif
        guard let archs = Bundle(url:bundle)?.executableArchitectures,
              archs.contains(where: { $0.int32Value == native }) else { throw Notice("当前 Mac 不支持此内核架构。") }
        if family == .testing && managed {
            try EngineInstaller.verifyReceipt(self)
            return
        }
        let identities = family.identifiers.map { "identifier \"\($0)\"" }.joined(separator:" or ")
        let requirement = "anchor apple generic and (" + identities + ")" +
            (family == .chromium ? " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" :
             " and certificate leaf[subject.OU] = \"EQHXZ8M8AV\"")
        try Self.run("/usr/bin/codesign",["--verify","--deep","-R=" + requirement,bundle.path],
                     failure:"内核发布者或嵌套组件签名校验失败，请重新安装可信版本。")
    }
}

extension EngineFamily {
    var identifiers: [String] {
        switch self {
        case .stable: return ["com.google.Chrome"]
        case .beta: return ["com.google.Chrome.beta"]
        case .dev: return ["com.google.Chrome.dev"]
        case .canary: return ["com.google.Chrome.canary"]
        case .testing: return ["com.google.chrome.for.testing"]
        case .chromium: return ["org.chromium.Chromium"]
        }
    }
}

struct EngineCheck: Encodable {
    let passed: Bool
    let message: String
    let checkedAt = Date().timeIntervalSince1970
    var protocolVersion: String?
    var adjustments: [String] = []
}

struct EngineDescription: Encodable {
    let key, family, title, version: String
    let managed, system: Bool
    let check: EngineCheck?
}

struct EngineState: Encodable {
    var key: String?
    var title: String
    var problem: String?
    var previous: String?
    var protocolVersion: String?
    var adjustments: [String] = []
}

struct EngineAudit: Encodable {
    let id: UUID
    let state, title, detail: String
}

@MainActor
final class EngineLibrary {
    private let directory: URL
    private let systemRoots: [URL]
    private let preference: URL
    private(set) var installed = [EngineBuild]()
    private(set) var selection = "stable"
    private(set) var warnings: [String] = []
    private var checks = [URL: (EngineBuild,EngineCheck)]()
    private var validating = [URL:Task<EngineCheck,Never>]()
    private var downloading: Task<String,Error>?
    private(set) var progress = [Int64]()
    private(set) var modifying = false
    var busy: Bool { modifying || !validating.isEmpty }
    var defaultBuild: EngineBuild? { resolve("default") }
    var inventory: [EngineDescription] {
        var seen = Set<String>()
        return installed.compactMap { build in
            guard seen.insert(build.key).inserted else { return nil }
            let copies = installed.filter { $0.key == build.key }
            let result = checks[build.bundle]
            return EngineDescription(key:build.key,family:build.family.rawValue,title:build.family.title,
                version:build.version.string,managed:copies.contains { $0.managed },system:copies.contains { !$0.managed },
                check:result?.0 == build ? result?.1 : nil)
        }
    }

    init(root: URL, systemRoots: [URL] = [URL(fileURLWithPath:"/Applications"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]) {
        self.systemRoots = systemRoots
        directory = root.appendingPathComponent("Engines",isDirectory:true)
        preference = root.appendingPathComponent("engine-default.json")
        if let data = try? Data(contentsOf:preference), let value = try? JSONDecoder().decode(String.self,from:data),
           value == "stable" || EnginePolicy.parse(value) != nil { selection = value }
        refresh()
    }
    func refresh() {
        var found = [EngineBuild]()
        warnings.removeAll()
        let fm = FileManager.default
        for root in systemRoots {
            for family in EngineFamily.allCases {
                let url = root.appendingPathComponent(family.appName + ".app", isDirectory:true)
                guard fm.fileExists(atPath:url.path) else { continue }
                do { found.append(try EngineBuild.inspect(url,managed:false)) }
                catch { warnings.append("\(family.title) 无法读取或不支持当前系统。") }
            }
        }
        if !EngineBuild.isLink(directory), let paths = try? fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil) {
            for root in paths where EnginePolicy.parse(root.lastPathComponent) != nil {
                guard !EngineBuild.isLink(root), let (family,_) = EnginePolicy.parse(root.lastPathComponent) else { continue }
                let url = root.appendingPathComponent(family.appName + ".app",isDirectory:true)
                guard let build = try? EngineBuild.inspect(url,managed:true), build.key == root.lastPathComponent else {
                    warnings.append("一个本机内核副本不完整，请重新导入。")
                    continue
                }
                found.append(build)
            }
        }
        installed = found.sorted { lhs,rhs in
            if lhs.version != rhs.version { return lhs.version > rhs.version }
            if lhs.family != rhs.family { return lhs.family.rawValue < rhs.family.rawValue }
            return lhs.managed && !rhs.managed
        }
        checks = checks.filter { installed.contains($0.value.0) }
    }
    func resolve(_ key: String) -> EngineBuild? {
        let target = key == "default" ? selection : key
        if target == "stable" { return installed.first { !$0.managed && $0.family == .stable } }
        return installed.first { $0.key == target }
    }
    func state(_ row: Environment) -> EngineState {
        let key = row.engine ?? "default"
        let previous = EnginePolicy.storedFloor(row)
        guard let build = resolve(key) else {
            let title = EnginePolicy.title(key == "default" ? selection : key)
            return EngineState(title:title,problem:"缺少\(title)，请在内核管理中安装或重新选择。",previous:previous?.string)
        }
        var state = EngineState(key:build.key,title:build.title,previous:previous?.string)
        do { try EnginePolicy.check(build.version,floor:previous) }
        catch { state.problem = error.localizedDescription }
        return state
    }
    func choose(_ key: String) throws {
        guard !busy, key != "default", let build = resolve(key) else { throw Notice("请先安装可用的内核。") }
        guard checks[build.bundle]?.1.passed == true else { throw Notice("请先通过兼容性检测。") }
        try ProfileFile.save(key,to:preference)
        selection = key
    }
    func validate(_ build: EngineBuild, force: Bool = false) async throws -> EngineCheck {
        guard !modifying else { throw Notice("内核管理正在进行中，请稍候。") }
        if let current = validating[build.bundle] {
            let result = await current.value
            guard result.passed, installed.contains(build) else { throw Notice(result.message) }
            return result
        }
        let saved = checks[build.bundle]
        let probe = force || saved?.0 != build || saved?.1.passed != true
        let task = Task { @MainActor () -> EngineCheck in
            do {
                try await Task.detached(priority:.userInitiated) { try build.verify() }.value
                if !probe, let last = saved?.1 { return last }
                return try await EngineProbe.run(build)
            } catch {
                return EngineCheck(passed:false,message:(error as? Notice)?.message ?? "兼容性检测失败，未访问环境资料。")
            }
        }
        validating[build.bundle] = task
        let check = await task.value
        validating[build.bundle] = nil
        checks[build.bundle] = (build,check)
        guard check.passed else { throw Notice(check.message) }
        return check
    }

    func install(source: URL) async throws -> String {
        guard !busy else { throw Notice("已有内核任务正在执行。") }
        modifying = true
        defer { modifying = false; refresh() }
        let directory = self.directory
        return try await Task.detached(priority:.userInitiated) {
            try EngineInstaller.copy(source, into:directory)
        }.value
    }
    func download(_ release: EngineRelease) async throws -> String {
        guard !busy else { throw Notice("已有内核任务正在执行。") }
        modifying = true
        progress = [0,0]
        defer { modifying = false; downloading = nil; progress = []; refresh() }
        let directory = self.directory
        let task = Task {
            try await EngineInstaller.download(release, into:directory) { [weak self] received,total in
                guard let self = self, self.downloading != nil else { return }
                self.progress = [received,total]
            }
        }
        downloading = task
        do { return try await task.value }
        catch is CancellationError { throw Notice("已取消下载，原有内核未改变。") }
    }
    func cancelDownload() { downloading?.cancel() }
    func remove(_ key: String) throws {
        guard !busy, selection != key, let build = installed.first(where:{ $0.key == key && $0.managed }),
              !EngineBuild.isLink(directory), !EngineBuild.isLink(directory.appendingPathComponent(key)),
              build.bundle.deletingLastPathComponent().standardizedFileURL.path == directory.appendingPathComponent(key).path else {
            throw Notice("仅可移除未使用的本机内核副本。")
        }
        try FileManager.default.trashItem(at:build.bundle.deletingLastPathComponent(),resultingItemURL:nil)
        refresh()
    }
}
