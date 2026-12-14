import Foundation
import Darwin
import CryptoKit
import CommonCrypto

/// MBARCH01: magic + fresh salt, then length-prefixed AES-GCM records.
/// Authentication binds each record to this archive and its position. A sealed
/// end marker and an EOF check reject truncation and trailing data.
private final class ArchiveStream {
    static let chunk = 1024 * 1024
    private static let magic = Data("MBARCH01".utf8)
    static let invalid = Notice("备份口令错误、文件损坏或格式不受支持。")
    private let handle: FileHandle
    private let header: Data
    private let key: SymmetricKey
    private var counter: UInt64 = 0
    private static func bytes<T:FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of:value.bigEndian) { Data($0) }
    }

    init(_ file: FileHandle, password: String, writing: Bool) throws {
        guard password.count >= 12, password.utf8.count <= 1024 else { throw Notice("备份口令至少 12 个字符，最长 1024 字节。") }
        handle = file
        let salt: Data
        if writing {
            salt = SymmetricKey(size:.bits128).withUnsafeBytes { Data($0) }
            header = Self.magic + salt
            try file.write(contentsOf:header)
        } else {
            header = try Self.exact(file, Self.magic.count + 16)
            guard header.prefix(Self.magic.count) == Self.magic else { throw Self.invalid }
            salt = Data(header.suffix(16))
        }
        var derived = Data(count:32)
        defer { derived.resetBytes(in:0..<32) }
        let status = derived.withUnsafeMutableBytes { dest in
            salt.withUnsafeBytes { raw in
                password.withCString { chars in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), chars, password.utf8.count,
                        raw.bindMemory(to:UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                        dest.bindMemory(to:UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw Self.invalid }
        key = SymmetricKey(data: derived)
    }

    static func exact(_ file: FileHandle, _ count: Int) throws -> Data {
        var value = Data()
        while value.count < count {
            guard let part = try file.read(upToCount:count-value.count), !part.isEmpty else { throw invalid }
            value.append(part)
        }
        return value
    }
    func put(_ type: UInt8, _ data: Data = Data()) throws {
        guard data.count <= Self.chunk,
              let bytes = try AES.GCM.seal(Data([type]) + data, using:key,
                  authenticating:header + Self.bytes(counter)).combined else { throw Self.invalid }
        try handle.write(contentsOf:Self.bytes(UInt32(bytes.count)))
        try handle.write(contentsOf:bytes)
        counter += 1
    }
    func next() throws -> (UInt8,Data) {
        let count = try Self.exact(handle,4).reduce(0) { $0 * 256 + Int($1) }
        guard (29...(Self.chunk + 29)).contains(count) else { throw Self.invalid }
        let box = try AES.GCM.SealedBox(combined:Self.exact(handle,count))
        guard let raw = try? AES.GCM.open(box,using:key,authenticating:header + Self.bytes(counter)),
              let type = raw.first else { throw Self.invalid }
        counter += 1
        return (type,Data(raw.dropFirst()))
    }
}

enum ProfileBackup {
    struct Source {
        let row: Environment
        let folder: URL
    }
    struct Restore {
        let root: URL
        let sources: [Source]
    }
    private struct Entry: Codable {
        let path: String
        let size: Int64
    }
    private static let fm = FileManager.default
    private static let ignored: Set<String> = [
        "Cache","Code Cache","GPUCache","DawnCache","DawnGraphiteCache","DawnWebGPUCache",
        "ShaderCache","GrShaderCache","Media Cache","CacheStorage","Crashpad"
    ]

    static func allowed(_ relative: String) -> Bool {
        if relative == "Local State" || relative == "Last Version" { return true }
        let parts = relative.split(separator:"/",omittingEmptySubsequences:false)
        guard parts.first == "Default", parts.count > 1, relative.utf8.count < 4096,
              !relative.contains("\\"), !relative.contains("\0") else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !ignored.contains(String($0)) }
    }

    private static func newFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Notice("无法新建备份或恢复文件，请检查空间与目录权限。") }
        return FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    }
    private static func input(_ url: URL, internalFile: Bool) throws -> (FileHandle,stat) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Notice("无法安全读取文件。") }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !internalFile || (info.st_nlink == 1 && info.st_uid == getuid()) else {
            throw Notice("发现非普通文件或共享文件，操作已停止。")
        }
        return (file,info)
    }

    static func export(_ sources: [Source], to destination: URL, password: String) throws {
        guard !sources.isEmpty else { throw Notice("没有可备份的已关闭环境。") }
        let folder = destination.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).partial")
        let handle = try newFile(temporary)
        defer { try? handle.close(); try? fm.removeItem(at:temporary) }
        let stream = try ArchiveStream(handle,password:password,writing:true)
        for source in sources {
            let root = source.folder
            try Isolation.validate(root)
            guard Isolation.lockPID(root) == nil else { throw Notice("备份前请关闭对应的 Chrome 环境。") }
            var row = source.row
            if row.credentialID != nil { row.needsAuthentication = true }
            row.credentialID = nil
            try stream.put(1,JSONEncoder().encode(row))
            if !fm.fileExists(atPath:root.path) { continue }
            // Enumerate only the two durable Chrome roots. Walk each directory
            // explicitly so skipping a cache or a link never skips a sibling.
            func copyItem(_ relative: String) throws {
                try Task.checkCancellation()
                let path = root.appendingPathComponent(relative)
                var meta = stat()
                guard lstat(path.path,&meta) == 0 else { throw Notice("环境文件在备份中变动或无法读取。") }
                if meta.st_mode & S_IFMT == S_IFLNK { return }
                if meta.st_mode & S_IFMT == S_IFDIR {
                    guard meta.st_uid == getuid(), relative.utf8.count < 4096 else { throw Notice("环境子目录不安全。") }
                    for name in try fm.contentsOfDirectory(atPath:path.path) where !ignored.contains(name) {
                        try copyItem(relative + "/" + name)
                    }
                    return
                }
                guard meta.st_mode & S_IFMT == S_IFREG else { return }
                guard allowed(relative) else { throw Notice("环境文件路径无效。") }
                try autoreleasepool {
                    let (file,info) = try input(path,internalFile:true)
                    defer { try? file.close() }
                    try stream.put(2, JSONEncoder().encode(Entry(path:relative,size:info.st_size)))
                    var remaining = info.st_size
                    while remaining > 0 {
                        let size = min(ArchiveStream.chunk,Int(remaining))
                        try autoreleasepool { try stream.put(3, ArchiveStream.exact(file,size)) }
                        remaining -= Int64(size)
                    }
                    var end = stat()
                    guard fstat(file.fileDescriptor,&end) == 0, end.st_size == info.st_size,
                          end.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                          end.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
                        throw Notice("环境文件在备份中发生变化，请关闭对应进程后重试。")
                    }
                }
            }
            for name in ["Local State","Last Version","Default"] where fm.fileExists(atPath:root.appendingPathComponent(name).path) {
                try copyItem(name)
            }
            guard Isolation.lockPID(root) == nil else { throw Notice("环境正在使用，备份未发布。") }
        }
        try stream.put(4)
        try handle.synchronize()
        try handle.close()
        try fm.moveItem(at:temporary,to:destination)
    }

    static func unpack(_ archive: URL, into directory: URL, password: String) throws -> Restore {
        let (file,_) = try input(archive,internalFile:false)
        defer { try? file.close() }
        let stream = try ArchiveStream(file,password:password,writing:false)
        let root = directory.appendingPathComponent(".restore-\(UUID().uuidString)",isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        var complete = false
        defer { if !complete { try? fm.removeItem(at:root) } }
        var sources: [Source] = []
        while true {
            try Task.checkCancellation()
            let (kind,data) = try stream.next()
            switch kind {
            case 1:
                let row = try JSONDecoder().decode(Environment.self,from:data)
                try row.validate()
                guard row.credentialID == nil, row.fingerprint != nil else { throw ArchiveStream.invalid }
                let profile = root.appendingPathComponent("Profiles/\(UUID().uuidString)",isDirectory:true)
                try fm.createDirectory(at:profile,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                sources.append(Source(row:row,folder:profile))
            case 2:
                let entry = try JSONDecoder().decode(Entry.self,from:data)
                guard let profile = sources.last?.folder, allowed(entry.path), entry.size >= 0 else { throw ArchiveStream.invalid }
                let output = profile.appendingPathComponent(entry.path)
                guard output.standardizedFileURL.path.hasPrefix(profile.path + "/") else { throw ArchiveStream.invalid }
                try fm.createDirectory(at:output.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                let destination = try newFile(output)
                defer { try? destination.close() }
                var remaining = entry.size
                while remaining > 0 {
                    try autoreleasepool {
                        let (type,block) = try stream.next()
                        guard type == 3, !block.isEmpty, Int64(block.count) <= remaining else { throw ArchiveStream.invalid }
                        try destination.write(contentsOf:block)
                        remaining -= Int64(block.count)
                    }
                }
                try destination.close()
            case 4:
                guard !sources.isEmpty, data.isEmpty, (try file.read(upToCount:1) ?? Data()).isEmpty else { throw ArchiveStream.invalid }
                for source in sources {
                    try Isolation.validate(source.folder)
                    _ = try Isolation.preferences(source.folder)
                }
                complete = true
                return Restore(root:root,sources:sources)
            default: throw ArchiveStream.invalid
            }
        }
    }
}

extension Catalog {
    /// Always restore to new directories. A colliding fingerprint gets a new
    /// manager ID but keeps the original window and colour settings.
    func restore(_ restore: ProfileBackup.Restore) throws {
        let fm = FileManager.default
        var names = Set(items.map { $0.name.lowercased() })
        var fingerprints = Set(items.compactMap { $0.fingerprint?.id })
        var rows: [Environment] = [], moved: [URL] = []
        defer { try? fm.removeItem(at:restore.root) }
        do {
            for entry in restore.sources {
                var row = entry.row
                guard let fp = row.fingerprint else { throw Notice("备份缺少指纹。") }
                var index = 1
                while !names.insert(row.name.lowercased()).inserted {
                    let suffix = " · 恢复 \(index)"
                    row.name = String(entry.row.name.prefix(60 - suffix.count)) + suffix
                    index += 1
                }
                if !fingerprints.insert(fp.id).inserted {
                    let fresh = UUID()
                    row.fingerprint = BrowserFingerprint(id:fresh,width:fp.width,height:fp.height,scheme:fp.scheme)
                    fingerprints.insert(fresh)
                }
                guard let id = UUID(uuidString:entry.folder.lastPathComponent) else { throw Notice("无效的恢复目录。") }
                row.id = id
                if row.record == nil { row.record = .make(legacy:true) }
                row.record?.add("从加密备份恢复为独立环境")
                let destination = profile(id)
                try Isolation.validate(destination)
                try fm.createDirectory(at:destination.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                try fm.moveItem(at:entry.folder,to:destination)
                moved.append(destination)
                rows.append(row)
            }
            try appendRestored(rows)
        } catch {
            for url in moved { try? fm.removeItem(at:url) }
            throw error
        }
    }
}
