import Foundation
import Darwin

/// Compare numeric components (e.g. 120.0.10.1 is newer than 120.0.9.9).
/// Never use an unchecked value from a backup or a web view in a file path.
struct EngineVersion: Comparable, Hashable {
    let parts: [Int]
    var string: String { parts.map(String.init).joined(separator: ".") }
    var major: Int { parts[0] }
    init?(_ text: String) {
        let tokens = text.split(separator: ".", omittingEmptySubsequences: false)
        guard tokens.count == 4, tokens.allSatisfy({ !$0.isEmpty && $0.count <= 8 &&
            $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        parts = tokens.compactMap { Int($0) }
        guard parts.count == 4, major > 0, string == text else { return nil }
    }
    static func < (a: EngineVersion, b: EngineVersion) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

enum EngineFamily: String, CaseIterable, Codable {
    case stable, beta, dev, canary, testing, chromium
    var title: String {
        switch self {
        case .stable: return "Chrome 稳定版"
        case .beta: return "Chrome Beta"
        case .dev: return "Chrome Dev"
        case .canary: return "Chrome Canary"
        case .testing: return "Chrome for Testing"
        case .chromium: return "Chromium"
        }
    }
    var appName: String {
        switch self {
        case .stable: return "Google Chrome"
        case .chromium: return "Chromium"
        default: return "Google " + title
        }
    }
    func key(_ version: EngineVersion) -> String { rawValue + "@" + version.string }
}

/// "default" follows this machine's preference, "stable" follows installed
/// Chrome, and family@version requires an exact build, including its patch.
enum EnginePolicy {
    static func parse(_ key: String) -> (EngineFamily,EngineVersion)? {
        let parts = key.split(separator:"@",omittingEmptySubsequences:false)
        guard parts.count == 2, let family = EngineFamily(rawValue:String(parts[0])),
              let version = EngineVersion(String(parts[1])) else { return nil }
        return (family,version)
    }
    static func validate(_ key: String) throws {
        guard key == "default" || key == "stable" || parse(key) != nil else { throw Notice("内核选择无效，请重新选择版本。") }
    }
    static func title(_ key: String) -> String {
        if key == "default" { return "跟随管理器默认" }
        if key == "stable" { return "跟随系统 Chrome" }
        guard let (family,version) = parse(key) else { return "无效内核" }
        return "\(family.title) \(version.string)"
    }
    static func storedFloor(_ row: Environment) -> EngineVersion? {
        [row.lastEngine.flatMap { parse($0)?.1 },row.record?.device.flatMap { EngineVersion($0.browser) }]
            .compactMap { $0 }.max()
    }
    static func floor(_ row: Environment, folder: URL) throws -> EngineVersion? {
        let stored = storedFloor(row)
        let file = folder.appendingPathComponent("Last Version")
        let fd = open(file.path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return stored }
            throw Notice("无法安全读取浏览器资料版本。")
        }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, (1...128).contains(info.st_size),
              let bytes = try handle.read(upToCount:129),
              let onDisk = EngineVersion(String(decoding:bytes,as:UTF8.self).trimmed) else {
            throw Notice("浏览器资料版本记录异常。已保留原目录并阻止启动，请复查备份。")
        }
        return max(stored ?? onDisk,onDisk)
    }
    static func check(_ candidate: EngineVersion, floor: EngineVersion?) throws {
        if let required = floor, candidate < required {
            throw Notice("资料已使用 \(required.string)，不能用较旧的 \(candidate.string) 打开。请选择相同或更新版本，或恢复升级前的备份。")
        }
    }
}
