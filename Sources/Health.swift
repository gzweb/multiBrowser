import Foundation

/// Session-only state. No page URL, IP, device identifier or browsing history.
struct ProxyHealth: Encodable {
    var paused = false
    var reason: String?
    var checkedAt: Double?
    var regionAt: Double?
    var previousRegion: String?
    var checking = false
    var inspecting = false

    mutating func mark(region: Bool) {
        checkedAt = Date().timeIntervalSince1970
        if region { regionAt = checkedAt }
    }
}

struct BrowserReading: Decodable {
    let os, language, locale, timeZone, scheme: String
    let sameZone: Bool
    let major: Int
    let screenWidth, screenHeight, cores, memory: Int?
    var chromeVersion = ""
    var width = 0
    var height = 0
    var headerMatches: Bool?
    var locationMatches: Bool?
    private enum CodingKeys: CodingKey { case os, language, locale, timeZone, scheme, sameZone, major, screenWidth, screenHeight, cores, memory }
    var summary: FingerprintRecord.Device {
        let screen = screenWidth.flatMap { w in screenHeight.map { "\(w) × \($0)" } } ?? "未获取"
        var hardware = cores.map { "\($0) 线程" } ?? "未获取"
        if let memory = memory { hardware += " · \(memory) GB（网页估算）" }
        return .init(browser:chromeVersion,system:os,screen:screen,hardware:hardware,language:language,
                     zone:timeZone,scheme:scheme == "dark" ? "深色" : "浅色")
    }
}

struct FingerprintReport: Encodable {
    struct Row: Encodable {
        let label, expected, actual, state: String
    }
    let checkedAt = Date().timeIntervalSince1970
    let rows: [Row]
    let needsReview: Bool

    init(fingerprint: BrowserFingerprint, region: ProxyRegion, reading: BrowserReading?,
         isolation: IsolationRow, webRTCPolicy: Bool) {
        var checks: [Row] = []
        func compare(_ label: String, _ expected: String, _ actual: String?, matches: Bool? = nil) {
            let ok = matches ?? (expected == actual)
            checks.append(Row(label: label, expected: expected, actual: actual ?? "未获取",
                              state: actual == nil ? "missing" : ok ? "pass" : "mismatch"))
        }
        let version = reading?.chromeVersion
        let major = version?.split(separator: ".").first.flatMap { Int($0) }
        compare("浏览器版本", "与网页主版本一致", version.map { "Chrome " + $0 },
                matches: major != nil && major == reading?.major)
        compare("操作系统", "macOS", reading?.os)
        compare("窗口尺寸", "\(fingerprint.width) × \(fingerprint.height)", reading.map { "\($0.width) × \($0.height)" })
        compare("网页配色", fingerprint.scheme == .dark ? "深色" : "浅色", reading.map { $0.scheme == "dark" ? "深色" : "浅色" })
        compare("时区", region.timeZone, reading?.timeZone, matches: reading?.sameZone)
        compare("网页语言", region.language, reading?.language)
        compare("日期与数字格式", region.language, reading?.locale)
        if let matches = reading?.headerMatches {
            compare("请求首选语言", region.language, matches ? region.language : "不一致")
        } else {
            checks.append(Row(label: "请求首选语言", expected: region.language, actual: "待复检", state: "info"))
        }
        if let matches = reading?.locationMatches {
            compare("网页定位", "匹配代理坐标", matches ? "匹配代理坐标" : "坐标不一致")
        } else {
            checks.append(Row(label: "网页定位", expected: "匹配代理坐标", actual: "未授权核验", state: "info"))
        }
        compare("进程与目录", "独立", isolation.state == "live" ? "独立" : "待核对")
        compare("WebRTC 启动参数", "限制非代理 UDP", webRTCPolicy ? "限制非代理 UDP" : "未设置")
        rows = checks
        needsReview = checks.contains { $0.state == "mismatch" || $0.state == "missing" }
    }
}
