import Foundation
import Security
import CFNetwork
import Darwin

struct Notice: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum Route: String, Codable { case clash, http, socks5 }

struct Credentials: Codable, Equatable {
    let username: String
    let password: String

    func validate(for kind: Route) throws {
        guard !username.trimmed.isEmpty, !password.isEmpty,
              !username.contains("\u{0}"), !password.contains("\u{0}") else {
            throw Notice("请同时填写代理用户名和密码。")
        }
        if kind == .socks5 {
            guard username.utf8.count <= 255, password.utf8.count <= 255 else {
                throw Notice("SOCKS5 的用户名和密码分别最多 255 字节。")
            }
        } else if username.contains(":") || username.utf8.count + password.utf8.count > 4096 {
            throw Notice("HTTP 代理的用户名不能包含冒号，认证信息总长上限为 4096 字节。")
        }
    }

    var basic: String {
        Data("\(username):\(password)".utf8).base64EncodedString()
    }
}

struct Environment: Codable, Equatable {
    var id: UUID
    var serialNumber: Int?
    var tagColor: Int?
    static let colors = ["#2861CC","#0A8969","#BC5718","#8243C9","#BF3651",
                         "#097D97","#9B451B","#4C6B22","#B33180","#4853B7"]
    var number: Int { serialNumber ?? 0 }
    var numberText: String { String(format:"%03d",number) }
    var colorIndex: Int { tagColor ?? max(0, number - 1) % Self.colors.count }
    var color: String { Self.colors[colorIndex] }
    var name: String
    var group: String
    var kind: Route
    var host: String
    var port: Int
    var credentialID: UUID?
    var node: String? = nil
    // Older catalogs have neither field. Catalog backfills fingerprints under its lock.
    var fingerprint: BrowserFingerprint?
    var region: ProxyRegion?
    var strictProxy: Bool?
    var record: FingerprintRecord?
    var preset: RegionPreset?
    var blocked: Set<SiteRestriction>?
    var needsAuthentication: Bool?
    var engine: String?
    var lastEngine: String?

    func validate() throws {
        if let n = serialNumber, !(1...999_999_999).contains(n) { throw Notice("环境序号无效。") }
        if let c = tagColor, !Self.colors.indices.contains(c) { throw Notice("环境标记颜色无效。") }
        try fingerprint?.validate()
        try region?.validate()
        try record?.validate()
        try EnginePolicy.validate(engine ?? "default")
        if let key = lastEngine, EnginePolicy.parse(key) == nil { throw Notice("上次内核版本无效。") }
        guard !name.trimmed.isEmpty, name.count <= 60, group.count <= 36,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !group.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw Notice("名称须为 1 到 60 个字符，分组不超过 36 个字符。") }
        if let selected = node {
            guard kind == .clash, port == 0, credentialID == nil, !selected.trimmed.isEmpty,
                  selected.utf8.count <= 512,
                  !selected.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw Notice("节点模式不需要手动端口或额外的代理认证。")
            }
        }
        if kind == .clash {
            guard host == "127.0.0.1", (0...65535).contains(port) else {
                throw Notice("Clash 仅使用本机端口。端口留空自动识别，或填写 1 到 65535。")
            }
        } else {
            guard Self.validHost(host), (1...65535).contains(port) else {
                throw Notice("请检查主机和端口。主机仅填 IP 或域名，端口范围为 1 到 65535。")
            }
        }
    }

    static func validHost(_ host: String) -> Bool {
        var ip6 = in6_addr()
        if inet_pton(AF_INET6, host, &ip6) == 1 { return true }
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var ip = in_addr()
            return inet_pton(AF_INET, host, &ip) == 1
        }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
            $0.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                               (48...57).contains($0) || $0 == 45 }
        }
    }

    func endpoint(detection: Detection) throws -> Endpoint {
        guard node == nil else { throw Notice("请先验证所选节点的专用端口。") }
        let chosen = (kind == .clash && port == 0) ? detection.port : port
        guard let number = UInt16(exactly: chosen), number > 0 else {
            throw Notice("未识别到 Clash 端口。请启动 Clash Verge 或手动填写混合端口。")
        }
        return Endpoint(host: host, port: number, socks: kind == .socks5)
    }
}

struct Endpoint {
    let host: String
    let port: UInt16
    let socks: Bool
    var urlString: String {
        let address = host.contains(":") ? "[\(host)]" : host
        return "\(socks ? "socks5" : "http")://\(address):\(port)"
    }
}

struct Detection: Codable, Equatable {
    let port: Int
    let source: String

    // Accept only the named top-level scalar. Never serialize config contents.
    static func scalar(_ file: URL, key: String) -> Int? {
        guard let stream = fopen(file.path, "r") else { return nil }
        defer { fclose(stream) }
        var buffer = [CChar](repeating: 0, count: 512)
        var continuation = false
        for _ in 0..<4096 {
            guard fgets(&buffer, 512, stream) != nil else { break }
            let part = String(cString: buffer)
            let skip = continuation
            continuation = !part.hasSuffix("\n") && feof(stream) == 0
            if skip || continuation || !part.hasPrefix(key + ":") { continue }
            let raw = part.dropFirst(key.count + 1).prefix(while: { $0 != "#" })
            if let port = UInt16(String(raw).trimmed), port > 0 { return Int(port) }
        }
        return nil
    }

    static func current() -> Detection {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for folder in ["io.github.clash-verge-rev.clash-verge-rev", "io.github.clash-verge-rev.clash-verge",
                       "io.github.zzzgydi.clash-verge"] {
            let url = base.appendingPathComponent(folder)
            if let value = scalar(url.appendingPathComponent("verge.yaml"), key: "verge_mixed_port") ??
                scalar(url.appendingPathComponent("config.yaml"), key: "mixed-port") {
                return Detection(port: value, source: "Clash Verge 配置")
            }
        }
        if let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
           (settings["HTTPEnable"] as? NSNumber)?.boolValue == true,
           let host = settings["HTTPProxy"] as? String, ["localhost", "127.0.0.1"].contains(host),
           let port = settings["HTTPPort"] as? Int, (1...65535).contains(port) {
            return Detection(port: port, source: "系统本地代理")
        }
        return Detection(port: 0, source: "未识别端口")
    }
}

protocol Vault {
    func save(_ secret: Credentials, as key: UUID) throws
    func get(_ key: UUID) throws -> Credentials
    func remove(_ key: UUID) throws
}

final class Keychain: Vault {
    private let forBackups: Bool
    init(forBackups: Bool = false) { self.forBackups = forBackups }
    private func query(_ key: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: forBackups ? "local.multibrowser.backup.v1" : "local.multibrowser.proxy.v1",
         kSecAttrAccount as String: key.uuidString,
         kSecAttrSynchronizable as String: false]
    }
    func save(_ secret: Credentials, as key: UUID) throws {
        var item = query(key)
        item[kSecValueData as String] = try JSONEncoder().encode(secret)
        item[kSecAttrLabel as String] = forBackups ? "MultiBrowser · 自动备份" : "MultiBrowser · 代理认证"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw Notice("无法写入 macOS 钥匙串，请检查登录钥匙串是否已解锁。")
        }
    }
    func get(_ key: UUID) throws -> Credentials {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let secret = try? JSONDecoder().decode(Credentials.self, from: data) else {
            throw Notice("无法读取代理认证，请解锁钥匙串、允许访问或重新填写认证信息。")
        }
        return secret
    }
    func remove(_ key: UUID) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw Notice("设置已更新，旧的代理认证未能从钥匙串移除，请在钥匙串访问中检查。")
        }
    }
}

struct Draft: Decodable {
    var id: UUID?
    var tagColor: Int?
    var name: String
    var group: String
    var kind: Route
    var host: String
    var port: Int
    var auth: String // none, replace, keep
    var username: String?
    var password: String?
    var node: String? = nil
    var strictProxy: Bool?
    var options: ProfileOptions?

    func resolved(previous: Environment?) throws -> (Environment, Credentials?) {
        let normalizedHost = kind == .clash ? "127.0.0.1" : host.trimmed.lowercased()
        var next = Environment(id: previous?.id ?? UUID(), serialNumber: previous?.serialNumber,
                               tagColor: tagColor == -1 ? nil : (tagColor ?? previous?.tagColor), name: name.trimmed,
                               group: group.trimmed, kind: kind, host: normalizedHost,
                               port: port, credentialID: nil, node: node,
                               fingerprint: previous?.fingerprint ?? .generate(),
                               strictProxy: strictProxy ?? previous?.strictProxy,
                               record: previous?.record ?? .make(legacy: previous != nil),
                               preset: previous?.preset, blocked: previous?.blocked,
                               engine:previous?.engine,lastEngine:previous?.lastEngine)
        if let options = options { try next.apply(options) }
        if let old = previous, old.kind == kind, old.host == normalizedHost, old.port == port,
           old.node == node, auth == "keep" || (auth == "none" && old.credentialID == nil) {
            next.region = old.region
        }
        guard node == nil || auth == "none" else { throw Notice("节点模式不能使用普通代理凭据。") }
        try next.validate()
        switch auth {
        case "none": return (next, nil)
        case "keep":
            guard let old = previous, let key = old.credentialID,
                  old.kind == kind, old.host == next.host, old.port == port else {
                throw Notice("更改代理地址、协议或端口后，请重新输入认证信息或选择无认证。")
            }
            next.credentialID = key
            return (next, nil)
        case "replace":
            let secret = Credentials(username: username ?? "", password: password ?? "")
            try secret.validate(for: kind)
            next.credentialID = UUID()
            return (next, secret)
        default: throw Notice("认证方式无效。")
        }
    }
}

final class Catalog {
    let directory: URL
    let vault: Vault
    private(set) var items = [Environment]()
    private(set) var templates = [ProfileTemplate]()
    private var templateFile: URL { directory.appendingPathComponent("templates.json") }
    private var sequenceFile: URL { directory.appendingPathComponent("profile-sequence.json") }
    private var highestNumber = 0
    private let file: URL
    private let lock: FileHandle

    init(directory: URL, vault: Vault) throws {
        self.directory = directory
        self.vault = vault
        file = directory.appendingPathComponent("environments.json")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Notice("无法访问本地数据目录。") }
        lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Notice("MultiBrowser 已在运行。") }
        if fm.fileExists(atPath:sequenceFile.path) {
            highestNumber = try JSONDecoder().decode(Int.self,from:Data(contentsOf:sequenceFile))
            guard (0...999_999_999).contains(highestNumber) else { throw Notice("环境序号记录无效。") }
        }
        if fm.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            items = try JSONDecoder().decode([Environment].self, from: data)
            for item in items { try item.validate() }
            let refs = items.compactMap(\.credentialID)
            let fingerprints = items.compactMap { $0.fingerprint?.id }
            guard Set(items.map(\.id)).count == items.count, Set(refs).count == refs.count,
                  Set(fingerprints).count == fingerprints.count else {
                throw Notice("环境数据重复，请检查本地配置。")
            }
            let numbers = items.compactMap(\.serialNumber)
            guard Set(numbers).count == numbers.count else { throw Notice("环境序号重复，请检查配置。") }
            if fingerprints.count != items.count || items.contains(where: { $0.record == nil || $0.serialNumber == nil }) ||
                (numbers.max() ?? 0) > highestNumber {
                for i in items.indices {
                    if items[i].fingerprint == nil { items[i].fingerprint = .generate() }
                    if items[i].record == nil { items[i].record = .make(legacy:true) }
                }
                try write(items)
            }
        }
        if fm.fileExists(atPath:templateFile.path) {
            templates = try JSONDecoder().decode([ProfileTemplate].self, from:Data(contentsOf:templateFile))
            for template in templates { try template.validate() }
        }
    }

    func profile(_ id: UUID) -> URL {
        directory.appendingPathComponent("Profiles", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }
    func find(_ id: UUID?) throws -> Environment {
        guard let item = items.first(where: { $0.id == id }) else { throw Notice("该环境已不存在。") }
        return item
    }
    private func write(_ rows: [Environment]) throws {
        var updated = rows
        var high = max(highestNumber, updated.compactMap(\.serialNumber).max() ?? 0)
        for i in updated.indices where updated[i].serialNumber == nil {
            guard high < 999_999_999 else { throw Notice("环境编号已用完。") }
            high += 1
            updated[i].serialNumber = high
        }
        // Reserve first. A failed catalog write can leave gaps but never reuses
        // the number of a deleted or previously published environment.
        if high != highestNumber {
            try ProfileFile.save(high,to:sequenceFile)
            highestNumber = high
        }
        try ProfileFile.save(updated, to:file)
        items = updated
    }

    // Validate the full batch before touching the keychain or the on-disk catalog.
    func save(_ drafts: [Draft]) throws {
        guard (1...500).contains(drafts.count), drafts.count == 1 || drafts.allSatisfy({ $0.id == nil })
        else { throw Notice("每次可新建 1 到 500 个环境。") }
        var updated = items
        var additions: [(UUID, Credentials)] = []
        var obsolete: [UUID] = []
        var names = Set(items.map { $0.name.lowercased() })
        for (index, draft) in drafts.enumerated() {
            do {
                let old = try draft.id.map { try find($0) }
                var (item, secret) = try draft.resolved(previous: old)
                if let old = old { item.recordChanges(from:old) }
                if let old = old { names.remove(old.name.lowercased()) }
                guard names.insert(item.name.lowercased()).inserted else { throw Notice("环境名称重复。") }
                if let key = item.credentialID, let secret = secret { additions.append((key, secret)) }
                if let key = old?.credentialID, item.credentialID != key { obsolete.append(key) }
                if let idx = updated.firstIndex(where: { $0.id == item.id }) {
                    updated[idx] = item
                } else { updated.append(item) }
            } catch let e as Notice where drafts.count > 1 {
                throw Notice("第 \(index + 1) 条记录：\(e.message)")
            }
        }
        var inserted: [UUID] = []
        do {
            for (key, secret) in additions {
                try vault.save(secret, as: key)
                inserted.append(key)
            }
            try write(updated)
        } catch {
            for key in inserted { try? vault.remove(key) }
            throw error
        }
        for key in obsolete { try vault.remove(key) }
    }

    func storeRegion(_ region: ProxyRegion, for row: Environment) throws {
        guard let i = items.firstIndex(where: { $0.id == row.id }), items[i] == row else {
            throw Notice("环境已修改，请重新匹配代理地区。")
        }
        try region.validate()
        if items[i].region == region { return }
        var updated = items
        if let old = row.region, !old.agrees(with: region) {
            updated[i].record?.add("代理地区 \(old.country) · \(old.timeZone) → \(region.country) · \(region.timeZone)", revised:true)
        } else if row.region == nil {
            updated[i].record?.add("匹配代理地区 \(region.country) · \(region.timeZone)")
        }
        updated[i].region = region
        try write(updated)
    }

    func template(id: UUID?, name: String?, options: ProfileOptions?) throws {
        var next = templates
        if let id = id {
            guard let index = next.firstIndex(where: { $0.id == id }) else { throw Notice("模板已不存在。") }
            next.remove(at:index)
        }
        if let options = options {
            let value = ProfileTemplate(id:id ?? UUID(), name:name?.trimmed ?? "", options:options)
            try value.validate()
            guard next.count < 200, !next.contains(where: { $0.name.lowercased() == value.name.lowercased() }) else {
                throw Notice("模板名称重复或已达到 200 个模板上限。")
            }
            next.append(value)
        } else if id == nil { throw Notice("请选择模板。") }
        try ProfileFile.save(next, to:templateFile)
        templates = next
    }

    func configure(ids: [UUID], options: ProfileOptions, group: String?) throws {
        let selected = Set(ids)
        guard !selected.isEmpty, selected.isSubset(of:Set(items.map(\.id))) else { throw Notice("请重新选择环境。") }
        var next = items
        for i in items.indices where selected.contains(items[i].id) {
            try next[i].apply(options)
            if let group = group { next[i].group = group.trimmed }
            next[i].recordChanges(from:items[i])
            try next[i].validate()
        }
        try write(next)
    }

    @discardableResult
    func auditRecord(_ id: UUID, device: FingerprintRecord.Device?, review: Bool) throws -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), var record = items[i].record else { throw Notice("指纹档案不可用。") }
        var changed = false
        if let device = device {
            if let old = record.device {
                let differences = device.changes(from:old)
                if !differences.isEmpty {
                    changed = true
                    record.add(differences.joined(separator:"，"))
                }
            } else { record.add("建立首次实测基准") }
            record.device = device
        }
        if record.lastReview != review && (review || record.lastReview != nil) {
            record.add(review ? "体检出现待复查项" : "体检差异已消除")
        }
        record.lastReview = review
        record.lastChecked = Date().timeIntervalSince1970
        var next = items
        next[i].record = record
        try write(next)
        return changed
    }

    func noteEngine(_ id: UUID, key: String) throws {
        guard let index = items.firstIndex(where: { $0.id == id }), let (_,version) = EnginePolicy.parse(key) else {
            throw Notice("无法记录环境内核。")
        }
        let row = items[index]
        try EnginePolicy.check(version, floor:EnginePolicy.storedFloor(row))
        if row.lastEngine == key { return }
        var next = items
        next[index].lastEngine = key
        if let old = row.lastEngine {
            next[index].record?.add("启动内核 \(EnginePolicy.title(old)) → \(EnginePolicy.title(key))")
        } else { next[index].record?.add("记录启动内核 \(EnginePolicy.title(key))") }
        try write(next)
    }

    func appendRestored(_ rows: [Environment]) throws {
        var assigned = Set(items.compactMap(\.serialNumber))
        let next = items + rows.map { original -> Environment in
            var row = original
            if let n = row.serialNumber, !assigned.insert(n).inserted { row.serialNumber = nil }
            return row
        }
        guard Set(next.map(\.id)).count == next.count,
              Set(next.map { $0.name.lowercased() }).count == next.count,
              Set(next.compactMap { $0.fingerprint?.id }).count == next.count else {
            throw Notice("恢复的环境与现有环境发生冲突。")
        }
        for row in rows { try row.validate() }
        try write(next)
    }

    func delete(_ id: UUID) throws {
        let item = try find(id)
        let folder = profile(id)
        var moved: NSURL?
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.trashItem(at: folder, resultingItemURL: &moved)
        }
        do { try write(items.filter { $0.id != id }) }
        catch {
            if let url = moved { try? FileManager.default.moveItem(at: url as URL, to: folder) }
            throw error
        }
        if let key = item.credentialID { try vault.remove(key) }
    }
}
