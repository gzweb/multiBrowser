import Foundation

enum SiteRestriction: String, CaseIterable, Codable {
    case camera, microphone, notifications, geolocation
    var title: String {
        switch self {
        case .camera: return "摄像头"
        case .microphone: return "麦克风"
        case .notifications: return "通知"
        case .geolocation: return "定位"
        }
    }
}

enum RegionPreset: String, Codable {
    case automatic, japan, usa, taiwan
    var title: String {
        switch self {
        case .automatic: return "跟随代理"
        case .japan: return "东京"
        case .usa: return "纽约"
        case .taiwan: return "台北"
        }
    }
    func resolve(_ exit: ProxyRegion) throws -> ProxyRegion {
        switch self {
        case .automatic: return exit
        case .japan: return try ProxyRegion(country:"JP", timeZone:"Asia/Tokyo", latitude:35.7, longitude:139.7)
        case .usa: return try ProxyRegion(country:"US", timeZone:"America/New_York", latitude:40.7, longitude:-74)
        case .taiwan: return try ProxyRegion(country:"TW", timeZone:"Asia/Taipei", latitude:25, longitude:121.6)
        }
    }
}

/// Nil fields keep the environment's own value. Templates never carry the
/// fingerprint identifier, proxy information, authentication or browsing data.
struct ProfileOptions: Codable, Equatable {
    var width, height: Int?
    var scheme: BrowserFingerprint.Scheme?
    var preset: RegionPreset?
    var blocked: Set<SiteRestriction>?
    var strictProxy: Bool?
    var engine: String?
    func validate() throws {
        if let engine = engine { try EnginePolicy.validate(engine) }
        guard (width == nil) == (height == nil), (800...4096).contains(width ?? 1200),
              (600...2160).contains(height ?? 800) else { throw Notice("窗口宽度应为 800–4096，高度应为 600–2160。") }
    }
}

struct ProfileTemplate: Codable, Equatable {
    let id: UUID
    let name: String
    let options: ProfileOptions
    func validate() throws {
        guard !name.trimmed.isEmpty, name.count <= 40,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Notice("请填写不超过 40 个字符的模板名称。")
        }
        try options.validate()
    }
}

struct FingerprintRecord: Codable, Equatable {
    struct Event: Codable, Equatable {
        let time: Double
        let text: String
    }
    // Only coarse measurements from our own local probe are retained.
    struct Device: Codable, Equatable {
        let browser, system, screen, hardware, language, zone, scheme: String
        func changes(from old: Device) -> [String] {
            let values: [(String,String,String)] = [
                ("Chrome",old.browser,browser), ("系统",old.system,system), ("屏幕",old.screen,screen),
                ("设备概况",old.hardware,hardware), ("网页语言",old.language,language),
                ("时区",old.zone,zone), ("配色",old.scheme,scheme)
            ]
            return values.compactMap { name, before, after in before == after ? nil : "\(name) \(before) → \(after)" }
        }
    }
    var createdAt: Double?
    var version = 1
    var lastChecked: Double?
    var lastReview: Bool?
    var device: Device?
    var history: [Event] = []
    static func make(legacy: Bool) -> Self {
        var record = Self(createdAt: legacy ? nil : Date().timeIntervalSince1970)
        record.add(legacy ? "旧环境首次建档" : "创建环境与独立指纹")
        return record
    }
    mutating func add(_ text: String, revised: Bool = false) {
        if revised { version += 1 }
        history.insert(Event(time: Date().timeIntervalSince1970, text: text), at: 0)
        history = Array(history.prefix(50))
    }
    func validate() throws {
        guard (1...1_000_000_000).contains(version), history.count <= 50,
              history.allSatisfy({ $0.text.utf8.count <= 4096 }) else { throw Notice("指纹档案无效。") }
    }
}

extension Environment {
    var privacy: Set<SiteRestriction> { blocked ?? [] }
    var regionMode: RegionPreset { preset ?? .automatic }
    var displayRegion: ProxyRegion? { try? region.map { try regionMode.resolve($0) } }
    var options: ProfileOptions {
        ProfileOptions(width: fingerprint?.width, height: fingerprint?.height, scheme: fingerprint?.scheme,
                       preset: regionMode, blocked: privacy, strictProxy: strictProxy == true, engine: engine)
    }
    mutating func apply(_ settings: ProfileOptions) throws {
        try settings.validate()
        guard let fp = fingerprint else { throw Notice("缺少环境指纹。") }
        fingerprint = BrowserFingerprint(id: fp.id, width: settings.width ?? fp.width, height: settings.height ?? fp.height,
                                         scheme: settings.scheme ?? fp.scheme)
        if let mode = settings.preset { preset = mode }
        if let denied = settings.blocked { blocked = denied }
        if let strict = settings.strictProxy { strictProxy = strict }
        if let engine = settings.engine { self.engine = engine == "default" ? nil : engine }
    }
    mutating func recordChanges(from old: Environment) {
        var changes: [String] = []
        if (old.engine ?? "default") != (engine ?? "default") {
            changes.append("内核策略 \(EnginePolicy.title(old.engine ?? "default")) → \(EnginePolicy.title(engine ?? "default"))")
        }
        if let a = old.fingerprint, let b = fingerprint {
            if a.width != b.width || a.height != b.height { changes.append("窗口 \(a.width)×\(a.height) → \(b.width)×\(b.height)") }
            if a.scheme != b.scheme { changes.append("配色改为" + (b.scheme == .dark ? "深色" : "浅色")) }
        }
        if old.regionMode != regionMode { changes.append("地区 \(old.regionMode.title) → \(regionMode.title)") }
        if (old.strictProxy == true) != (strictProxy == true) { changes.append(strictProxy == true ? "启用严格保护" : "改用标准保护") }
        for permission in SiteRestriction.allCases where old.privacy.contains(permission) != privacy.contains(permission) {
            changes.append(permission.title + (privacy.contains(permission) ? "已阻止" : "交由 Chrome 管理"))
        }
        if old.kind != kind || old.host != host || old.port != port || old.node != node || old.credentialID != credentialID {
            changes.append("代理或认证设置变更")
        }
        if !changes.isEmpty { record?.add(changes.joined(separator:"，"), revised:true) }
    }
}

enum ProfileFile {
    static func save<T: Encodable>(_ value: T, to file: URL) throws {
        let bytes = try JSONEncoder().encode(value)
        try bytes.write(to:file, options:.atomic)
        _ = chmod(file.path, 0o600)
    }
}
